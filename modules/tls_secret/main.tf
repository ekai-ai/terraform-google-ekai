# ──────────────────────────────────────────────────────────────────────────────
# tls_secret — the client's own wildcard certificate, used instead of
# cert-manager when tls.source is "secret_manager" or "file".
#
# Either way it ends up as one kubernetes.io/tls secret named var.tls_name in
# a namespace of its own per source (<var.namespace>-sm or -file), annotated
# for reflector to copy into var.target_namespaces -- the same shape
# cert-manager produces for Let's Encrypt, so the ingresses don't care which
# source is in use.
#
#   secret_manager -- ESO syncs the PEMs from GCP Secret Manager every hour,
#                     so a new secret version reaches the cluster without a
#                     redeploy.
#   file           -- Terraform writes the PEM content it was given. The
#                     private key is then in the Terraform state too.
#                     Renewing means replacing the files and applying again.
# ──────────────────────────────────────────────────────────────────────────────

locals {
  file           = var.certificate_source == "file"
  secret_manager = var.certificate_source == "secret_manager"

  # One namespace per source. Both sources write a secret named var.tls_name,
  # and ESO's is removed by garbage collection some time after its
  # ExternalSecret: in one shared namespace, switching from secret_manager to
  # file could create the new secret while the old one is still there
  # (AlreadyExists). A different namespace name replaces the namespace
  # instead, old contents first. Reflector moves its copies to the new source.
  source_namespace = "${var.namespace}-${local.file ? "file" : "sm"}"

  reflector_annotations = {
    "reflector.v1.k8s.emberstack.com/reflection-allowed"            = "true"
    "reflector.v1.k8s.emberstack.com/reflection-allowed-namespaces" = join(",", var.target_namespaces)
    "reflector.v1.k8s.emberstack.com/reflection-auto-enabled"       = "true"
    "reflector.v1.k8s.emberstack.com/reflection-auto-namespaces"    = join(",", var.target_namespaces)
  }

  # A secret in the cluster's own project is read through the existing
  # ClusterSecretStore: ESO's service account can already read every secret
  # in this project. A secret in another project gets a store of its own and
  # a grant on just that secret (and its key secret).
  secret_project = coalesce(var.secret_project, var.project_id)
  cross_project  = local.secret_manager && local.secret_project != var.project_id
  store_name     = local.cross_project ? var.cross_project_store_name : var.cluster_secret_store_name
  secret_ids     = local.secret_manager ? toset(compact([var.secret, var.key_secret])) : toset([])

  # The ESO template that picks the private key out of a PEM bundle, in any
  # of the three unencrypted PEM forms. The type is chosen with contains
  # first: ESO 0.10.3's filterPEM fails with "found junk" when no block of
  # the type it's given is there and anything follows the last block (a
  # blank line, text), instead of returning "".
  key_source = var.key_secret == null ? ".certificate" : ".key"
}

resource "kubernetes_namespace_v1" "tls" {
  metadata {
    name = local.source_namespace
  }
}

# ── file ────────────────────────────────────────────────────────────────────
resource "kubernetes_secret_v1" "file" {
  count = local.file ? 1 : 0

  metadata {
    name        = var.tls_name
    namespace   = kubernetes_namespace_v1.tls.metadata[0].name
    annotations = local.reflector_annotations
  }

  type = "kubernetes.io/tls"
  data = {
    "tls.crt" = var.certificate_pem
    "tls.key" = var.private_key_pem
  }

  lifecycle {
    # A precondition rather than a variable validation: preconditions aren't
    # checked on destroy, so a destroy still works after the files are gone.
    precondition {
      condition     = nonsensitive(try(trimspace(var.certificate_pem), "") != "" && try(trimspace(var.private_key_pem), "") != "")
      error_message = "tls.source is \"file\" but the certificate or the private key is empty. With examples/self-deploy, check that tls.cert_file and tls.key_file point at existing files (relative paths are relative to the repo root)."
    }
  }
}

# ── secret_manager ──────────────────────────────────────────────────────────
# Another project only. The deployer can only create these because
# scripts/self-deploy.sh gives it roles/secretmanager.admin on these secrets
# and nothing else there (see PERMISSIONS.md).
resource "google_secret_manager_secret_iam_member" "eso" {
  for_each = local.cross_project ? local.secret_ids : toset([])

  project   = local.secret_project
  secret_id = each.value
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${var.eso_sa_email}"
}

# Only ExternalSecrets in this module's namespace can use this store, so no
# other workload in the cluster can read the other project's secrets through
# it. clusterProjectID: ESO otherwise looks for the cluster's Workload
# Identity pool in the store's projectID, which here is the other project.
resource "kubectl_manifest" "secret_store" {
  count = local.cross_project ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "external-secrets.io/v1beta1"
    kind       = "ClusterSecretStore"
    metadata = {
      name = var.cross_project_store_name
    }
    spec = {
      conditions = [{
        namespaces = [kubernetes_namespace_v1.tls.metadata[0].name]
      }]
      provider = {
        gcpsm = {
          projectID = local.secret_project
          auth = {
            workloadIdentity = {
              clusterLocation  = var.region
              clusterName      = var.cluster_name
              clusterProjectID = var.project_id
              serviceAccountRef = {
                name      = var.eso_service_account_name
                namespace = var.eso_namespace
              }
            }
          }
        }
      }
    }
  })
}

# var.secret holds the certificate followed by its intermediates, and the
# private key unless var.key_secret is set. filterPEM (ESO's template
# function) keeps every block of a type in order, so tls.crt is the full
# chain, server certificate first, and anything else in the bundle (a key,
# text) is dropped.
resource "kubectl_manifest" "external_secret" {
  count = local.secret_manager ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "external-secrets.io/v1beta1"
    kind       = "ExternalSecret"
    metadata = {
      name      = var.tls_name
      namespace = kubernetes_namespace_v1.tls.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = local.store_name
        kind = "ClusterSecretStore"
      }
      target = {
        name           = var.tls_name
        creationPolicy = "Owner"
        template = {
          type          = "kubernetes.io/tls"
          engineVersion = "v2"
          metadata = {
            annotations = local.reflector_annotations
          }
          data = {
            "tls.crt" = "{{ .certificate | filterPEM \"CERTIFICATE\" }}"
            "tls.key" = <<-EOT
              {{- $s := ${local.key_source} -}}
              {{- $t := "PRIVATE KEY" -}}
              {{- if not (contains "-----BEGIN PRIVATE KEY-----" $s) }}{{ if contains "-----BEGIN RSA PRIVATE KEY-----" $s }}{{ $t = "RSA PRIVATE KEY" }}{{ else if contains "-----BEGIN EC PRIVATE KEY-----" $s }}{{ $t = "EC PRIVATE KEY" }}{{ end }}{{ end -}}
              {{- $s | filterPEM $t -}}
            EOT
          }
        }
      }
      data = concat(
        [{
          secretKey = "certificate"
          remoteRef = { key = var.secret }
        }],
        var.key_secret == null ? [] : [{
          secretKey = "key"
          remoteRef = { key = var.key_secret }
        }],
      )
    }
  })

  depends_on = [kubectl_manifest.secret_store, google_secret_manager_secret_iam_member.eso]

  lifecycle {
    precondition {
      condition     = try(var.secret != "", false)
      error_message = "tls.source is \"secret_manager\" but tls.secret isn't set."
    }
  }
}
