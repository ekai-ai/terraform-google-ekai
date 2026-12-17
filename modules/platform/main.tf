# Everything that runs inside GKE: Helm releases and cluster-level resources.

check "argocd_password_provided_when_not_self_service" {
  assert {
    condition     = var.cicd_provider == "none" || var.argocd_admin_password_hashed != ""
    error_message = "argocd_admin_password_hashed must be set when cicd_provider != \"none\" (self-service generates it directly instead)."
  }
}

locals {
  self_service = var.cicd_provider == "none"

  # self_service generates the password. The hash comes from terraform_data
  # below: bcrypt() salts every call, so a plain local would change the hash
  # on every plan and ArgoCD's admin secret would never settle.
  argocd_admin_password_hashed = local.self_service ? terraform_data.argocd_admin_password_hashed[0].output : var.argocd_admin_password_hashed

  argocd_host = coalesce(var.argocd_ingress_host, "argocd.${var.dns_zone}")
}

resource "random_password" "argocd_admin" {
  count   = local.self_service ? 1 : 0
  length  = 24
  special = false
}

resource "terraform_data" "argocd_admin_password_hashed" {
  count = local.self_service ? 1 : 0
  input = bcrypt(random_password.argocd_admin[0].result, 10)

  lifecycle {
    ignore_changes = [input]
  }
}

# ── nginx Ingress Controller (public LoadBalancer) ────────────────────────────
resource "helm_release" "nginx_ingress" {
  name             = "ingress-nginx"
  repository       = "https://kubernetes.github.io/ingress-nginx"
  chart            = "ingress-nginx"
  version          = var.nginx_ingress_chart_version
  namespace        = "ingress-nginx"
  create_namespace = true
  timeout          = 600
  cleanup_on_fail  = true

  values = [yamlencode({
    controller = {
      service = {
        type = "LoadBalancer"
        annotations = {
          "cloud.google.com/load-balancer-type" = "External"
        }
      }
      # Puts the LB IP in each Ingress's .status.loadBalancer.ingress.
      publishService = {
        enabled = true
      }
    }
  })]
}

# ── Destroy-time guard ────────────────────────────────────────────────────────
# The Helm releases depend on this, so on destroy they go first, then this
# waits 2 minutes for the nginx load balancer to be deleted before
# cluster-level IAM is torn down.
resource "time_sleep" "wait_for_alb_cleanup" {
  create_duration  = "0s"
  destroy_duration = "2m"
  depends_on       = [helm_release.nginx_ingress]
}

# ── App namespace, for ECR pull auth and ESO ExternalSecrets ─────────────────
resource "kubernetes_namespace" "ekai_saas" {
  metadata {
    name = "ekai-saas"
    labels = {
      name = "ekai-saas"
    }
  }
  depends_on = [time_sleep.wait_for_alb_cleanup]
}

# ── Shared app ServiceAccount — used by all ekai-saas pods ──────────────────
# Exists before ArgoCD syncs the deployments. Workload Identity (GSA below)
# lets pods read the app secret without a key file.
resource "kubernetes_service_account" "ekai_app" {
  metadata {
    name      = "ekai-app-sa"
    namespace = kubernetes_namespace.ekai_saas.metadata[0].name
    labels = {
      app     = "ekai"
      managed = "terraform"
    }
    annotations = {
      "iam.gke.io/gcp-service-account" = "${var.env}-ekai-app-sa@${var.project_id}.iam.gserviceaccount.com"
    }
  }
  depends_on = [kubernetes_namespace.ekai_saas]
}

# ── Shared app GSA + Workload Identity ───────────────────────────────────────
# Scoped to the app's own secret (ekai-${env}), like
# modules/app_workload_identity.
resource "google_service_account" "ekai_app" {
  project      = var.project_id
  account_id   = "${var.env}-ekai-app-sa"
  display_name = "ekai-saas app Workload Identity SA (${var.env})"
}

resource "google_project_iam_member" "ekai_app_secret_accessor" {
  project = var.project_id
  role    = "roles/secretmanager.secretAccessor"
  member  = "serviceAccount:${google_service_account.ekai_app.email}"

  condition {
    title       = "${var.env}-ekai-app-secret-only"
    description = "Limit secret access to the ekai-${var.env} app secret."
    expression  = "resource.name.startsWith(\"projects/${var.project_id}/secrets/ekai-${var.env}\")"
  }
}

resource "google_project_iam_member" "ekai_app_logging_writer" {
  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.ekai_app.email}"
}

resource "google_service_account_iam_member" "ekai_app_workload_identity" {
  service_account_id = google_service_account.ekai_app.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${var.project_id}.svc.id.goog[ekai-saas/ekai-app-sa]"
}

# ── ERD workspace Filestore StorageClass ─────────────────────────────────────
# erd/erd-worker/document-worker/profile-worker share one workspace. A
# ReadWriteOnce PVC attaches to one node at a time, so any rollout that
# spreads those pods across nodes deadlocks with Multi-Attach errors. The
# cicd layer instead requests a ReadWriteMany PVC of
# this class, and GKE's Filestore CSI driver (enabled by the cluster
# submodule) creates a Filestore instance for it. Filestore is NFS, so every
# node mounts it at the same time, and file locking and renames behave like
# a local disk.
#
# GKE's built-in "standard-rwx" class attaches instances to the "default"
# VPC, but this cluster runs in its own VPC, so this class names it.
# StorageClass parameters can't be changed once created.
#
# "standard" is the Basic HDD tier: 1 TiB minimum, the cheapest tier.
#
# Retain: the Filestore instance stays when its PVC is deleted, the same way
# ArgoCD never prunes the PVC (Prune=false in the chart). The instance is not
# in Terraform state, so `terraform destroy` does not delete it either.
# Delete it by hand in the Filestore console after a teardown.
resource "kubernetes_storage_class_v1" "erd_filestore" {
  count = var.enable_erd_filestore ? 1 : 0

  metadata {
    name = "ekai-erd-filestore-rwx"
    labels = {
      managed = "terraform"
    }
  }

  storage_provisioner    = "filestore.csi.storage.gke.io"
  reclaim_policy         = "Retain"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true

  # In the client's own VPC, including a Shared VPC, instances go in its
  # private services access range instead of a peering of their own, and
  # the network is named in full: in a Shared VPC it's in the host project.
  parameters = var.filestore_network_id == null ? {
    tier    = "standard"
    network = var.vpc_name
    } : merge({
      tier           = "standard"
      network        = var.filestore_network_id
      "connect-mode" = "PRIVATE_SERVICE_ACCESS"
  }, var.psa_range_name == null ? {} : { "reserved-ip-range" = var.psa_range_name })
}

# ── External Secrets Operator (Workload Identity + Helm + ClusterSecretStore) ─
module "eso" {
  source        = "../eso"
  project_id    = var.project_id
  region        = var.region
  env           = var.env
  cluster_name  = var.cluster_name
  chart_version = var.eso_chart_version

  depends_on = [time_sleep.wait_for_alb_cleanup]
}

# ── ArgoCD (Helm + nginx Ingress) ─────────────────────────────────────────────
# Insecure mode: nginx terminates TLS with the wildcard certificate.
module "argocd" {
  source = "../argocd"

  argocd_namespace             = var.argocd_namespace
  chart_version                = var.argocd_chart_version
  image_updater_chart_version  = var.image_updater_chart_version
  argocd_admin_password_hashed = local.argocd_admin_password_hashed
  argocd_ingress_host          = local.argocd_host
  tls_secret_name              = var.tls_secret_name

  depends_on = [time_sleep.wait_for_alb_cleanup, module.eso]
}

# ── KEDA (event-driven autoscaler) ────────────────────────────────────────────
# Always deployed: ScaledObjects stay inactive until their scaler target is
# available.
resource "kubernetes_namespace" "keda" {
  metadata {
    name = "keda"
  }
  depends_on = [time_sleep.wait_for_alb_cleanup]
}

resource "helm_release" "keda" {
  name             = "keda"
  repository       = "https://kedacore.github.io/charts"
  chart            = "keda"
  version          = var.keda_chart_version
  namespace        = kubernetes_namespace.keda.metadata[0].name
  create_namespace = false
  timeout          = 600
  cleanup_on_fail  = true

  depends_on = [kubernetes_namespace.keda]
}

# ── Reloader — auto-restart pods when K8s Secrets change ─────────────────────
# Restarts pods annotated reloader.stakater.com/auto: "true" when their
# Secrets/ConfigMaps change, so ESO-synced updates reach running pods.
resource "helm_release" "reloader" {
  name             = "reloader"
  repository       = "https://stakater.github.io/stakater-charts"
  chart            = "reloader"
  version          = var.reloader_chart_version
  namespace        = "kube-system"
  create_namespace = false
  timeout          = 300
  cleanup_on_fail  = true

  values = [yamlencode({ reloader = { watchGlobally = true } })]

  depends_on = [time_sleep.wait_for_alb_cleanup]
}

# ── Reflector — copy TLS secrets across namespaces ───────────────────────────
resource "helm_release" "reflector" {
  name             = "reflector"
  repository       = "https://emberstack.github.io/helm-charts"
  chart            = "reflector"
  version          = var.reflector_chart_version
  namespace        = "kube-system"
  create_namespace = false
  timeout          = 300
  cleanup_on_fail  = true

  depends_on = [time_sleep.wait_for_alb_cleanup]
}

# ── cert-manager (optional — GKE TLS certificate management) ─────────────────
# Issues and renews the Let's Encrypt wildcard certificate (DNS-01 on Cloud
# DNS). Off when the client brings their own certificate (tls.source =
# "secret_manager" or "file", module.tls_secret below), or with the
# deprecated enable_cert_manager = false, where a TLS secret is provided by
# hand.
resource "helm_release" "cert_manager" {
  count = var.enable_cert_manager ? 1 : 0

  name             = "cert-manager"
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  version          = var.cert_manager_chart_version
  namespace        = "cert-manager"
  create_namespace = true
  timeout          = 600
  cleanup_on_fail  = true

  values = [yamlencode({
    installCRDs = true

    # Workload Identity, for DNS-01 on Cloud DNS without a key file.
    serviceAccount = {
      annotations = {
        "iam.gke.io/gcp-service-account" = "${local.cert_manager_sa_id}@${var.project_id}.iam.gserviceaccount.com"
      }
    }
  })]

  depends_on = [time_sleep.wait_for_alb_cleanup]
}

# ── cert-manager GSA + Workload Identity ─────────────────────────────────────
locals {
  cert_manager_sa_id = var.cert_manager_sa_id != "" ? var.cert_manager_sa_id : "cert-manager-${var.env}"
}

resource "google_service_account" "cert_manager" {
  count        = var.enable_cert_manager ? 1 : 0
  project      = var.project_id
  account_id   = local.cert_manager_sa_id
  display_name = "cert-manager Workload Identity SA (${var.env})"
}

resource "google_project_iam_member" "cert_manager_dns_admin" {
  count   = var.enable_cert_manager ? 1 : 0
  project = var.project_id
  role    = "roles/dns.admin"
  member  = "serviceAccount:${google_service_account.cert_manager[0].email}"
}

resource "google_service_account_iam_member" "cert_manager_workload_identity" {
  count              = var.enable_cert_manager ? 1 : 0
  service_account_id = google_service_account.cert_manager[0].name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${var.project_id}.svc.id.goog[cert-manager/cert-manager]"
}

# ── ClusterIssuer (Let's Encrypt DNS-01 via Cloud DNS) ───────────────────────
resource "kubectl_manifest" "cluster_issuer" {
  count = var.enable_cert_manager ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "ClusterIssuer"
    metadata = {
      name = "letsencrypt-prod"
    }
    spec = {
      acme = {
        server = "https://acme-v02.api.letsencrypt.org/directory"
        email  = var.acme_email
        privateKeySecretRef = {
          name = "letsencrypt-prod-key"
        }
        solvers = [{
          dns01 = {
            cloudDNS = {
              project = var.project_id
              # Without it cert-manager looks for the parent domain's zone,
              # which isn't in this project, and DNS-01 fails.
              hostedZoneName = "${var.env}-zone"
            }
          }
        }]
      }
    }
  })

  depends_on = [helm_release.cert_manager]
}

# ── Wildcard Certificate for *.<dns_zone> ────────────────────────────────────
resource "kubectl_manifest" "wildcard_cert" {
  count = var.enable_cert_manager ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "${var.env}-wildcard-tls"
      namespace = "cert-manager"
      annotations = {
        "reflector.v1.k8s.emberstack.com/reflection-allowed"            = "true"
        "reflector.v1.k8s.emberstack.com/reflection-allowed-namespaces" = "argocd,ekai-saas,ingress-nginx"
        "reflector.v1.k8s.emberstack.com/reflection-auto-enabled"       = "true"
        "reflector.v1.k8s.emberstack.com/reflection-auto-namespaces"    = "argocd,ekai-saas,ingress-nginx"
      }
    }
    spec = {
      secretName = var.tls_secret_name
      # Reflector reads the annotations on the Secret, not the Certificate. A
      # separate kubernetes_annotations resource would fail before the Secret
      # exists.
      secretTemplate = {
        annotations = {
          "reflector.v1.k8s.emberstack.com/reflection-allowed"            = "true"
          "reflector.v1.k8s.emberstack.com/reflection-allowed-namespaces" = "argocd,ekai-saas,ingress-nginx"
          "reflector.v1.k8s.emberstack.com/reflection-auto-enabled"       = "true"
          "reflector.v1.k8s.emberstack.com/reflection-auto-namespaces"    = "argocd,ekai-saas,ingress-nginx"
        }
      }
      issuerRef = {
        name = "letsencrypt-prod"
        kind = "ClusterIssuer"
      }
      dnsNames = [
        "*.${var.dns_zone}",
        var.dns_zone,
      ]
    }
  })

  depends_on = [kubectl_manifest.cluster_issuer, helm_release.reflector]
}

# ── Wildcard cert self-heal ───────────────────────────────────────────────────
# DNS delegation is a manual step that can land long after install.
# self-deploy.sh's fix for cert-manager's DNS-01 stale-cache bug (delete stuck
# Orders, restart the controller) gives up after ~5 minutes, and a later
# delegation leaves the Certificate stuck. This CronJob runs the same fix in
# the cluster on a loop; once the certificate is Ready it's one read call.
resource "kubernetes_service_account" "wildcard_cert_selfheal" {
  count = var.enable_cert_manager ? 1 : 0
  metadata {
    name = "wildcard-cert-selfheal"
    # From the release, which creates the namespace, so Terraform waits for
    # it ("namespaces \"cert-manager\" not found" otherwise).
    namespace = helm_release.cert_manager[0].namespace
  }
}

resource "kubernetes_role" "wildcard_cert_selfheal" {
  count = var.enable_cert_manager ? 1 : 0
  metadata {
    name = "wildcard-cert-selfheal"
    # From the release, as above.
    namespace = helm_release.cert_manager[0].namespace
  }

  rule {
    api_groups = ["cert-manager.io"]
    resources  = ["certificates"]
    verbs      = ["get", "list"]
  }
  rule {
    api_groups = ["acme.cert-manager.io"]
    resources  = ["orders"]
    verbs      = ["get", "list", "delete"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["get", "list", "delete"]
  }
}

resource "kubernetes_role_binding" "wildcard_cert_selfheal" {
  count = var.enable_cert_manager ? 1 : 0
  metadata {
    name      = "wildcard-cert-selfheal"
    namespace = "cert-manager"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.wildcard_cert_selfheal[0].metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.wildcard_cert_selfheal[0].metadata[0].name
    namespace = "cert-manager"
  }
}

resource "kubernetes_cron_job_v1" "wildcard_cert_selfheal" {
  count = var.enable_cert_manager ? 1 : 0
  metadata {
    name      = "wildcard-cert-selfheal"
    namespace = "cert-manager"
  }

  spec {
    schedule                      = "*/15 * * * *"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 1

    job_template {
      metadata {
        labels = {
          app = "wildcard-cert-selfheal"
        }
      }

      spec {
        backoff_limit = 0

        template {
          metadata {}

          spec {
            service_account_name = kubernetes_service_account.wildcard_cert_selfheal[0].metadata[0].name
            restart_policy       = "Never"

            container {
              name  = "selfheal"
              image = "alpine/k8s:1.29.6@sha256:48702a139f248cd08534745058a5d82b148f54886b40ce4e2519f561dd4fa9ec"

              command = ["/bin/sh", "-c"]
              args = [<<-EOT
                set -eu
                READY=$(kubectl get certificate "$CERT_NAME" -n cert-manager \
                  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
                if [ "$READY" = "True" ]; then
                  echo "Certificate $CERT_NAME already Ready -- nothing to do."
                  exit 0
                fi
                echo "Certificate $CERT_NAME not Ready -- clearing stuck ACME orders and restarting the cert-manager controller..."
                kubectl delete order -n cert-manager --all --ignore-not-found=true
                kubectl delete pod -n cert-manager -l app.kubernetes.io/component=controller --ignore-not-found=true
              EOT
              ]

              env {
                name  = "CERT_NAME"
                value = "${var.env}-wildcard-tls"
              }

              resources {
                requests = {
                  cpu    = "25m"
                  memory = "32Mi"
                }
                limits = {
                  cpu    = "100m"
                  memory = "64Mi"
                }
              }
            }
          }
        }
      }
    }
  }

  depends_on = [
    kubernetes_role_binding.wildcard_cert_selfheal,
    kubectl_manifest.wildcard_cert,
  ]
}

# ── Client certificate (tls.source = "secret_manager" or "file") ─────────────
# The client's own certificate instead of cert-manager: the same
# kubernetes.io/tls secret name, reflected into the same namespaces as the
# Let's Encrypt one above, so nothing that uses it changes.
module "tls_secret" {
  count  = var.tls_source == "letsencrypt" ? 0 : 1
  source = "../tls_secret"

  certificate_source = var.tls_source
  tls_name           = var.tls_secret_name
  target_namespaces  = ["argocd", "ekai-saas", "ingress-nginx"]

  certificate_pem = var.tls_source == "file" ? try(var.tls_certificate.certificate_pem, null) : null
  private_key_pem = var.tls_source == "file" ? try(var.tls_certificate.private_key_pem, null) : null

  project_id     = var.project_id
  region         = var.region
  cluster_name   = var.cluster_name
  eso_sa_email   = module.eso.eso_sa_email
  secret         = var.tls_secret_manager.secret
  key_secret     = var.tls_secret_manager.key_secret
  secret_project = var.tls_secret_manager.secret_project

  # ESO's CRDs and stores for secret_manager; reflector to copy the secret.
  depends_on = [module.eso, helm_release.reflector]
}

# ── ArgoCD DNS record ─────────────────────────────────────────────────────────
# data.kubernetes_service.nginx_ingress is in outputs.tf.
resource "google_dns_record_set" "argocd" {
  project      = var.project_id
  managed_zone = "${var.env}-zone"
  name         = "${local.argocd_host}."
  type         = "A"
  ttl          = 300
  rrdatas      = [data.kubernetes_service.nginx_ingress.status[0].load_balancer[0].ingress[0].ip]
}

# ── ECR pull auth (optional — GKE pulling from AWS ECR) ──────────────────────
# A CronJob refreshes the docker-registry secret "aws-ecr-pull-secret" in
# ecr_namespace every 6h from AWS credentials in Secret Manager. Pods use it
# through imagePullSecrets.
module "ecr_pull_auth" {
  count  = var.enable_ecr_pull_auth ? 1 : 0
  source = "../ecr_pull_auth"

  project_id                  = var.project_id
  namespace                   = var.ecr_namespace
  ecr_credentials_secret_name = var.ecr_credentials_secret_name
  aws_account_id              = var.aws_account_id
  aws_region                  = var.aws_ecr_region

  depends_on = [module.eso, kubernetes_namespace.ekai_saas]
}

# ── Redis (optional — Bitnami Redis Stack, self-contained module) ────────────
# Generates its own password, so it needs no master secret.
module "redis" {
  count  = var.enable_redis_stack ? 1 : 0
  source = "../redis"

  redis_namespace  = var.redis_namespace
  persistence_size = var.redis_storage_size
  storage_class    = var.redis_storage_class

  depends_on = [time_sleep.wait_for_alb_cleanup]
}

# ── Neo4j (optional — community edition, single-node with PDB) ───────────────
module "neo4j" {
  count  = var.enable_neo4j ? 1 : 0
  source = "../neo4j"

  namespace      = var.neo4j_namespace
  storage_size   = var.neo4j_storage_size
  storage_class  = var.neo4j_storage_class
  memory_request = var.neo4j_memory_request
  memory_limit   = var.neo4j_memory_limit

  depends_on = [time_sleep.wait_for_alb_cleanup]
}
