###############################################################################
# cluster submodule — Main
# Provisions the GKE cluster, Cloud SQL, Artifact Registry repositories,
# and the GKE node service account with its required IAM bindings.
# Reads VPC/subnet names from the bootstrap submodule (wired by the root
# module — see ../../main.tf — instead of a `data "terraform_remote_state"
# "bootstrap"` read against bootstrap's own state, since this is now one
# apply/one state).
###############################################################################

data "google_project" "current" {
  project_id = var.project_id
}

locals {
  # Cloud Build default SA — <project-number>@cloudbuild.gserviceaccount.com
  _cloudbuild_sa = var.cloudbuild_sa_email != "" ? var.cloudbuild_sa_email : "${data.google_project.current.number}@cloudbuild.gserviceaccount.com"

  self_service = var.cicd_provider == "none"

  # GCP caps service-account IDs at 30 chars. "${cluster_name}-node-sa" fits
  # for every env name in this repo today (cluster_name = "ekai-<env>-gke"
  # leaves 13 chars of budget for env), so the common case is untouched --
  # changing this formula unconditionally would force every existing
  # deployment's node SA (ours included) to be destroyed and recreated for
  # no reason. Only a descriptive env name long enough to blow the 30-char
  # cap falls back to a truncated-name + hash form, which stays unique
  # across different long cluster_names instead of silently colliding.
  _gke_node_sa_id_wanted = "${var.cluster_name}-node-sa"
  gke_node_sa_id         = length(local._gke_node_sa_id_wanted) <= 30 ? local._gke_node_sa_id_wanted : "${substr(var.cluster_name, 0, 20)}-${substr(md5(var.cluster_name), 0, 8)}"
}

###############################################################################
# GKE node service account
# A dedicated SA per cluster limits the blast radius if a node is compromised.
###############################################################################

resource "google_service_account" "gke_node" {
  project      = var.project_id
  account_id   = local.gke_node_sa_id
  display_name = "GKE node SA — ${var.cluster_name}"
  description  = "Attached to all nodes in the ${var.cluster_name} cluster. Managed by Terraform."
}

###############################################################################
# IAM — node SA project-level roles
###############################################################################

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

###############################################################################
# GKE cluster
###############################################################################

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

# Wait for the GKE control plane to actually become reliably reachable before
# the platform submodule's kubernetes/helm/kubectl-backed resources hammer it
# -- confirmed live: right after google_container_cluster reports ready, the
# API server can still fail the first wave of real calls (Helm's pre-install
# OpenAPI schema discovery is a heavy one) with "TLS handshake timeout" for a
# short window, even though module.gke's outputs (endpoint, ca_certificate)
# are already known. Non-deterministic -- doesn't reproduce on every apply,
# which is exactly why it needs a sleep rather than being "probably fine."
# module.platform's root-level `depends_on = [module.cluster]` (see
# ../../main.tf) already waits for every resource in this module, including
# this one, before touching anything Helm/kubectl-based.
resource "time_sleep" "wait_for_gke_api_propagation" {
  depends_on      = [module.gke]
  create_duration = "60s"
}

###############################################################################
# Cloud SQL (private PostgreSQL)
###############################################################################

module "cloud_sql" {
  source = "../cloud_sql"

  project_id                 = var.project_id
  region                     = var.region
  env                        = var.env
  vpc_name                   = var.vpc_name
  secrets_name               = var.secrets_name
  self_service               = local.self_service
  instance_tier              = var.db_instance_tier
  db_version                 = var.db_version
  enable_deletion_protection = var.enable_deletion_protection
}

###############################################################################
# Update master secret with platform-derived DB URL
# After Cloud SQL is created, write DATABASE_URL into the master secret so
# ESO can sync it to pods at runtime.
# Mirrors the Azure pattern where the platform layer writes back to Key Vault.
# Skipped entirely for self_service, which has no master secret -- the cicd
# module builds this URL directly from module.cloud_sql's own outputs instead.
###############################################################################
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
    # Only update when DB URLs actually change (new SQL IP or creds).
    ignore_changes = []
  }

  depends_on = [module.cloud_sql]
}

###############################################################################
# Artifact Registry — one repository per entry in var.pipelines
###############################################################################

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
