data "google_project" "current" {
  project_id = var.project_id
}

locals {
  _cloudbuild_sa = var.cloudbuild_sa_email != "" ? var.cloudbuild_sa_email : "${data.google_project.current.number}@cloudbuild.gserviceaccount.com"

  self_service = var.cicd_provider == "none"

  # GCP caps service-account IDs at 30 chars. Only a name past that falls
  # back to a truncated name + hash, so existing node SAs keep their IDs
  # instead of being recreated.
  _gke_node_sa_id_wanted = "${var.cluster_name}-node-sa"
  gke_node_sa_id         = length(local._gke_node_sa_id_wanted) <= 30 ? local._gke_node_sa_id_wanted : "${substr(var.cluster_name, 0, 20)}-${substr(md5(var.cluster_name), 0, 8)}"
}

# A dedicated node SA per cluster limits the blast radius if a node is
# compromised.

resource "google_service_account" "gke_node" {
  project      = var.project_id
  account_id   = local.gke_node_sa_id
  display_name = "GKE node SA — ${var.cluster_name}"
  description  = "Attached to all nodes in the ${var.cluster_name} cluster. Managed by Terraform."
}

resource "google_project_iam_member" "node_artifact_registry_reader" {
  project = var.project_id
  role    = "roles/artifactregistry.reader"
  member  = "serviceAccount:${google_service_account.gke_node.email}"
}

resource "google_project_iam_member" "node_logging_writer" {
  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.gke_node.email}"
}

resource "google_project_iam_member" "node_monitoring_metric_writer" {
  project = var.project_id
  role    = "roles/monitoring.metricWriter"
  member  = "serviceAccount:${google_service_account.gke_node.email}"
}

module "gke" {
  source = "../gke"

  project_id                  = var.project_id
  region                      = var.region
  env                         = var.env
  cluster_name                = var.cluster_name
  vpc_name                    = var.vpc_name
  subnet_name                 = var.subnet_name
  pods_range_name             = var.pods_range_name
  services_range_name         = var.services_range_name
  network_project_id          = var.network_project_id
  network_self_link           = var.network_self_link
  node_machine_type           = var.node_machine_type
  min_nodes                   = var.min_nodes
  max_nodes                   = var.max_nodes
  k8s_version                 = var.k8s_version
  node_service_account        = google_service_account.gke_node.email
  master_ipv4_cidr_block      = var.master_ipv4_cidr_block
  enable_deletion_protection  = var.enable_deletion_protection
  enable_filestore_csi_driver = var.enable_erd_filestore

  depends_on = [
    google_project_iam_member.node_artifact_registry_reader,
    google_project_iam_member.node_logging_writer,
    google_project_iam_member.node_monitoring_metric_writer,
  ]
}

# Right after google_container_cluster reports ready, the API server can
# still fail the first calls (Helm's OpenAPI discovery) with "TLS handshake
# timeout" for a short while, not on every apply. module.platform depends on
# this whole module (../../main.tf), so it waits for this too.
resource "time_sleep" "wait_for_gke_api_propagation" {
  depends_on      = [module.gke]
  create_duration = "60s"
}

module "cloud_sql" {
  source = "../cloud_sql"

  project_id                 = var.project_id
  region                     = var.region
  env                        = var.env
  vpc_name                   = var.vpc_name
  network_id                 = var.network_id
  psa_range_name             = var.psa_range_name
  secrets_name               = var.secrets_name
  self_service               = local.self_service
  instance_tier              = var.db_instance_tier
  db_version                 = var.db_version
  enable_deletion_protection = var.enable_deletion_protection
}

# Writes DATABASE_URL into the master secret for ESO to sync to the pods.
# self_service has no master secret: the cicd module builds the URL from
# module.cloud_sql's outputs instead.
data "google_secret_manager_secret_version" "master" {
  count      = local.self_service ? 0 : 1
  project    = var.project_id
  secret     = var.secrets_name
  depends_on = [module.cloud_sql]
}

locals {
  _master       = local.self_service ? {} : jsondecode(data.google_secret_manager_secret_version.master[0].secret_data)
  _sql_ip       = module.cloud_sql.private_ip_address
  _backend_user = local.self_service ? "" : local._master["backend_db_username"]
  _backend_pass = local.self_service ? "" : local._master["backend_db_password"]
  _backend_db   = local.self_service ? "" : local._master["backend_db_name"]

  _updated_master = local.self_service ? {} : merge(local._master, {
    DATABASE_URL = "postgresql://${local._backend_user}:${local._backend_pass}@${local._sql_ip}:5432/${local._backend_db}"
  })
}

resource "google_secret_manager_secret_version" "master_with_db_urls" {
  count       = local.self_service ? 0 : 1
  secret      = "projects/${var.project_id}/secrets/${var.secrets_name}"
  secret_data = jsonencode(local._updated_master)

  lifecycle {
    ignore_changes = []
  }

  depends_on = [module.cloud_sql]
}

# Artifact Registry: one repository per entry in var.pipelines.

module "artifact_registry" {
  source = "../artifact_registry"

  project_id          = var.project_id
  region              = var.region
  env                 = var.env
  services            = var.pipelines
  gke_node_sa_email   = google_service_account.gke_node.email
  cloudbuild_sa_email = local._cloudbuild_sa

  depends_on = [google_service_account.gke_node]
}

###############################################################################
# Image cache — Artifact Registry remote repository in front of ECR Public
###############################################################################
# Self-service clusters pull Ekai's public images through this pull-through
# cache instead of from ECR Public directly. ECR Public limits anonymous
# requests per source IP, and every node, ArgoCD and Image Updater share the
# cluster's one Cloud NAT IP, so image pulls hit 429s (seen live on a dev
# env). Here ECR is fetched once per image digest, and every later pull comes
# from Google's network, authenticated as the node service account.
#
# Nodes already hold roles/artifactregistry.reader on the whole project
# (google_project_iam_member.node_artifact_registry_reader), so no extra IAM.
resource "google_artifact_registry_repository" "image_cache" {
  count = local.self_service && var.enable_image_cache ? 1 : 0

  project       = var.project_id
  location      = var.region
  repository_id = "ekai-${var.env}-image-cache"
  description   = "Pull-through cache of ${var.image_cache_upstream_url} for ${var.env}"
  format        = "DOCKER"
  mode          = "REMOTE_REPOSITORY"

  remote_repository_config {
    description = "ECR Public, anonymous"
    docker_repository {
      custom_repository {
        uri = var.image_cache_upstream_url
      }
    }
  }

  # Cached copies are only a cache: a deleted one is fetched again from the
  # upstream on the next pull. These keep storage (about 2 GB per release of
  # all five images) from growing with every dev push.
  cleanup_policy_dry_run = false
  cleanup_policies {
    id     = "keep-recent"
    action = "KEEP"
    most_recent_versions {
      keep_count = 5
    }
  }
  cleanup_policies {
    id     = "delete-older-than-30-days"
    action = "DELETE"
    condition {
      older_than = "2592000s"
    }
  }

  labels = {
    env     = var.env
    managed = "terraform"
  }
}
