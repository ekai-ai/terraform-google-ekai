# modules/tls_secret on its own: what the client's certificate turns into in
# the cluster, for each source.

mock_provider "google" {}
mock_provider "kubernetes" {}
mock_provider "kubectl" {}

variables {
  tls_name          = "ekai-wildcard-tls"
  target_namespaces = ["argocd", "ekai-saas", "ingress-nginx"]
  project_id        = "acme-ekai"
  region            = "us-east1"
  cluster_name      = "ekai-acme-gke"
  eso_sa_email      = "eso-acme@acme-ekai.iam.gserviceaccount.com"
}

run "certificate" {
  module {
    source = "./tests/setup"
  }

  variables {
    dns_names = ["*.ekai.acme.com"]
  }
}

run "file_writes_a_reflected_tls_secret" {
  command = plan

  module {
    source = "./modules/tls_secret"
  }

  variables {
    certificate_source = "file"
    certificate_pem    = run.certificate.certificate_pem
    private_key_pem    = run.certificate.private_key_pem
  }

  assert {
    condition     = kubernetes_secret_v1.file[0].type == "kubernetes.io/tls" && kubernetes_secret_v1.file[0].metadata[0].namespace == "ekai-tls-file"
    error_message = "The certificate should be a kubernetes.io/tls secret in ekai-tls-file."
  }

  assert {
    condition     = kubernetes_secret_v1.file[0].metadata[0].annotations["reflector.v1.k8s.emberstack.com/reflection-auto-namespaces"] == "argocd,ekai-saas,ingress-nginx"
    error_message = "Reflector should copy the secret into the same namespaces cert-manager's secret goes to."
  }

  assert {
    condition     = length(kubectl_manifest.external_secret) == 0 && length(google_secret_manager_secret_iam_member.eso) == 0
    error_message = "A file certificate needs nothing from Secret Manager."
  }
}

run "file_missing_content_fails_the_plan" {
  command = plan

  module {
    source = "./modules/tls_secret"
  }

  variables {
    certificate_source = "file"
  }

  expect_failures = [kubernetes_secret_v1.file]
}

run "secret_manager_bundle" {
  command = plan

  module {
    source = "./modules/tls_secret"
  }

  variables {
    certificate_source = "secret_manager"
    secret             = "ekai-wildcard-tls"
  }

  assert {
    condition     = yamldecode(kubectl_manifest.external_secret[0].yaml_body).metadata.namespace == "ekai-tls-sm"
    error_message = "The ExternalSecret should live in ekai-tls-sm."
  }

  assert {
    condition     = yamldecode(kubectl_manifest.external_secret[0].yaml_body).spec.target.template.type == "kubernetes.io/tls"
    error_message = "The synced secret should be a kubernetes.io/tls secret."
  }

  assert {
    condition     = yamldecode(kubectl_manifest.external_secret[0].yaml_body).spec.target.template.metadata.annotations["reflector.v1.k8s.emberstack.com/reflection-auto-namespaces"] == "argocd,ekai-saas,ingress-nginx"
    error_message = "The synced secret should carry the reflector annotations."
  }

  assert {
    condition     = [for d in yamldecode(kubectl_manifest.external_secret[0].yaml_body).spec.data : d.remoteRef.key] == ["ekai-wildcard-tls"]
    error_message = "One secret should hold the whole bundle."
  }

  assert {
    condition     = strcontains(yamldecode(kubectl_manifest.external_secret[0].yaml_body).spec.target.template.data["tls.key"], "$s := .certificate")
    error_message = "Without key_secret, the key should come out of the same bundle."
  }

  assert {
    condition     = length(kubectl_manifest.secret_store) == 0 && length(google_secret_manager_secret_iam_member.eso) == 0
    error_message = "Same project: the existing store and ESO's existing access cover it."
  }
}

run "secret_manager_other_project_with_key_secret" {
  command = plan

  module {
    source = "./modules/tls_secret"
  }

  variables {
    certificate_source = "secret_manager"
    secret             = "ekai-wildcard-chain"
    key_secret         = "ekai-wildcard-key"
    secret_project     = "acme-certs"
  }

  assert {
    condition     = [for d in yamldecode(kubectl_manifest.external_secret[0].yaml_body).spec.data : d.remoteRef.key] == ["ekai-wildcard-chain", "ekai-wildcard-key"]
    error_message = "Both secrets should be read."
  }

  assert {
    condition     = strcontains(yamldecode(kubectl_manifest.external_secret[0].yaml_body).spec.target.template.data["tls.key"], "$s := .key")
    error_message = "With key_secret, the key should come from that secret."
  }

  assert {
    condition     = google_secret_manager_secret_iam_member.eso["ekai-wildcard-key"].member == "serviceAccount:eso-acme@acme-ekai.iam.gserviceaccount.com"
    error_message = "ESO's service account should be the one granted."
  }

  assert {
    condition     = yamldecode(kubectl_manifest.secret_store[0].yaml_body).spec.provider.gcpsm.projectID == "acme-certs" && yamldecode(kubectl_manifest.secret_store[0].yaml_body).spec.provider.gcpsm.auth.workloadIdentity.clusterProjectID == "acme-ekai"
    error_message = "The store should read from the other project but authenticate as this cluster."
  }

  assert {
    condition     = yamldecode(kubectl_manifest.secret_store[0].yaml_body).spec.conditions[0].namespaces == ["ekai-tls-sm"]
    error_message = "Only ekai-tls-sm should be able to use the store for the other project."
  }

  assert {
    condition     = yamldecode(kubectl_manifest.external_secret[0].yaml_body).spec.secretStoreRef.name == "gcp-secrets-manager-tls"
    error_message = "The ExternalSecret should use the other project's store."
  }
}

run "secret_manager_project_id_given_explicitly_is_same_project" {
  command = plan

  module {
    source = "./modules/tls_secret"
  }

  variables {
    certificate_source = "secret_manager"
    secret             = "ekai-wildcard-tls"
    secret_project     = "acme-ekai"
  }

  assert {
    condition     = length(kubectl_manifest.secret_store) == 0 && yamldecode(kubectl_manifest.external_secret[0].yaml_body).spec.secretStoreRef.name == "gcp-secrets-manager"
    error_message = "secret_project equal to project_id is the same project."
  }
}

run "unknown_source_rejected" {
  command = plan

  module {
    source = "./modules/tls_secret"
  }

  variables {
    certificate_source = "letsencrypt"
  }

  expect_failures = [var.certificate_source]
}
