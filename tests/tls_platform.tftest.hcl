# modules/platform's TLS pieces for each certificate source: cert-manager
# for Let's Encrypt, modules/tls_secret for a client certificate, never
# both.

mock_provider "google" {}
mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "kubectl" {}
mock_provider "random" {}
mock_provider "time" {}

variables {
  project_id   = "acme-ekai"
  region       = "us-east1"
  env          = "acme"
  dns_zone     = "ekai.acme.com"
  cluster_name = "ekai-acme-gke"
  vpc_name     = "acme-vpc"
  acme_email   = "ops@acme.com"
}

run "certificate" {
  module {
    source = "./tests/setup"
  }

  variables {
    dns_names = ["*.ekai.acme.com"]
  }
}

run "letsencrypt" {
  command = plan

  module {
    source = "./modules/platform"
  }

  assert {
    condition = alltrue([
      length(helm_release.cert_manager) == 1,
      length(google_service_account.cert_manager) == 1,
      length(google_project_iam_member.cert_manager_dns_admin) == 1,
      length(kubectl_manifest.cluster_issuer) == 1,
      length(kubectl_manifest.wildcard_cert) == 1,
      length(kubernetes_cron_job_v1.wildcard_cert_selfheal) == 1,
    ])
    error_message = "Let's Encrypt should install cert-manager, its DNS-01 service account, the issuer, the wildcard Certificate and the self-heal CronJob."
  }

  assert {
    condition     = length(module.tls_secret) == 0
    error_message = "Let's Encrypt shouldn't create a client certificate secret."
  }
}

run "secret_manager" {
  command = plan

  module {
    source = "./modules/platform"
  }

  variables {
    enable_cert_manager = false
    acme_email          = null
    tls_source          = "secret_manager"
    tls_secret_manager = {
      secret = "ekai-wildcard-tls"
    }
  }

  assert {
    condition = alltrue([
      length(helm_release.cert_manager) == 0,
      length(google_service_account.cert_manager) == 0,
      length(google_project_iam_member.cert_manager_dns_admin) == 0,
      length(google_service_account_iam_member.cert_manager_workload_identity) == 0,
      length(kubectl_manifest.cluster_issuer) == 0,
      length(kubectl_manifest.wildcard_cert) == 0,
      length(kubernetes_service_account.wildcard_cert_selfheal) == 0,
      length(kubernetes_cron_job_v1.wildcard_cert_selfheal) == 0,
    ])
    error_message = "A client certificate shouldn't install any part of cert-manager."
  }

  assert {
    condition     = module.tls_secret[0].namespace == "ekai-tls-sm" && module.tls_secret[0].secret_store_name == "gcp-secrets-manager"
    error_message = "The certificate should be synced into ekai-tls-sm, through the existing store."
  }
}

run "secret_manager_other_project" {
  command = plan

  module {
    source = "./modules/platform"
  }

  variables {
    enable_cert_manager = false
    acme_email          = null
    tls_source          = "secret_manager"
    tls_secret_manager = {
      secret         = "ekai-wildcard-tls"
      secret_project = "acme-certs"
    }
  }

  assert {
    condition     = module.tls_secret[0].secret_store_name == "gcp-secrets-manager-tls"
    error_message = "A secret in another project should be read through its own store."
  }
}

run "file" {
  command = plan

  module {
    source = "./modules/platform"
  }

  variables {
    enable_cert_manager = false
    acme_email          = null
    tls_source          = "file"
    tls_certificate = {
      certificate_pem = run.certificate.certificate_pem
      private_key_pem = run.certificate.private_key_pem
    }
  }

  assert {
    condition     = length(helm_release.cert_manager) == 0 && length(kubectl_manifest.wildcard_cert) == 0
    error_message = "A client certificate shouldn't install cert-manager."
  }

  assert {
    condition     = module.tls_secret[0].namespace == "ekai-tls-file"
    error_message = "The certificate should be written into ekai-tls-file."
  }
}

run "cert_manager_only_for_letsencrypt" {
  command = plan

  module {
    source = "./modules/platform"
  }

  variables {
    tls_source = "file"
    tls_certificate = {
      certificate_pem = run.certificate.certificate_pem
      private_key_pem = run.certificate.private_key_pem
    }
  }

  expect_failures = [var.tls_source]
}

run "acme_email_needed_with_cert_manager" {
  command = plan

  module {
    source = "./modules/platform"
  }

  variables {
    acme_email = "REPLACE_ME"
  }

  expect_failures = [var.acme_email]
}
