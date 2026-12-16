# The wildcard certificate's three sources (var.tls), planned against the
# repo root with every cloud/cluster provider mocked. The tls provider stays
# real: it only parses and generates certificates locally.
#
# A test can only see the root module's outputs, not resources inside
# modules: tests/tls_platform.tftest.hcl checks what modules/platform
# creates for each source, tests/tls_secret.tftest.hcl the client
# certificate's secret.

mock_provider "google" {}
mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "kubectl" {}
mock_provider "random" {}
mock_provider "time" {}

# Same as tests/settings.tftest.hcl: only the GKE cluster is replaced by its
# outputs.
override_module {
  target = module.cluster.module.gke
  outputs = {
    cluster_name           = "ekai-acme-gke"
    cluster_endpoint       = "203.0.113.10"
    cluster_ca_certificate = "Y2E="
    cluster_id             = "projects/acme-ekai/locations/us-east1/clusters/ekai-acme-gke"
  }
}

variables {
  project_id    = "acme-ekai"
  region        = "us-east1"
  env           = "acme"
  dns_zone      = "ekai.acme.com"
  subnet_cidr   = "10.20.0.0/20"
  pods_cidr     = "10.28.0.0/16"
  services_cidr = "10.29.0.0/20"
  acme_email    = "ops@acme.com"
}

run "certificate" {
  module {
    source = "./tests/setup"
  }

  variables {
    dns_names = ["*.ekai.acme.com"]
  }
}

run "expiring_certificate" {
  module {
    source = "./tests/setup"
  }

  variables {
    dns_names             = ["*.ekai.acme.com"]
    validity_period_hours = 240
  }
}

run "letsencrypt_is_the_default" {
  command = plan

  assert {
    condition     = output.tls_source == "letsencrypt" && output.tls_source_namespace == "cert-manager"
    error_message = "Without tls settings the certificate should come from Let's Encrypt, in cert-manager's namespace."
  }
}

run "secret_manager" {
  command = plan

  variables {
    acme_email = null
    tls = {
      source = "secret_manager"
      secret = "ekai-wildcard-tls"
    }
  }

  assert {
    condition     = output.tls_source == "secret_manager" && output.tls_source_namespace == "ekai-tls-sm"
    error_message = "A Secret Manager certificate should be synced into the ekai-tls-sm namespace."
  }
}

run "file" {
  command = plan

  variables {
    acme_email = null
    tls = {
      source = "file"
    }
    tls_certificate = {
      certificate_pem = run.certificate.certificate_pem
      private_key_pem = run.certificate.private_key_pem
    }
  }

  assert {
    condition     = output.tls_source == "file" && output.tls_source_namespace == "ekai-tls-file"
    error_message = "A file certificate should be written into the ekai-tls-file namespace."
  }
}

run "file_expiring_soon_warns" {
  command = plan

  variables {
    acme_email = null
    tls = {
      source = "file"
    }
    tls_certificate = {
      certificate_pem = run.expiring_certificate.certificate_pem
      private_key_pem = run.expiring_certificate.private_key_pem
    }
  }

  expect_failures = [check.tls_certificate_expiry]
}

# enable_cert_manager = false with Let's Encrypt keeps its old meaning: no
# cert-manager, and the TLS secret is provided by hand.
run "enable_cert_manager_false_still_works" {
  command = plan

  variables {
    acme_email          = null
    enable_cert_manager = false
  }

  assert {
    condition     = output.tls_source == "letsencrypt" && output.tls_source_namespace == ""
    error_message = "enable_cert_manager = false should create no TLS secret (and need no acme_email)."
  }
}

run "enable_cert_manager_true_conflicts_with_file" {
  command = plan

  variables {
    enable_cert_manager = true
    tls = {
      source = "file"
    }
    tls_certificate = {
      certificate_pem = run.certificate.certificate_pem
      private_key_pem = run.certificate.private_key_pem
    }
  }

  expect_failures = [var.enable_cert_manager]
}

# false next to another source only repeats what tls.source already says.
run "enable_cert_manager_false_with_file_is_fine" {
  command = plan

  variables {
    acme_email          = null
    enable_cert_manager = false
    tls = {
      source = "file"
    }
    tls_certificate = {
      certificate_pem = run.certificate.certificate_pem
      private_key_pem = run.certificate.private_key_pem
    }
  }

  assert {
    condition     = output.tls_source_namespace == "ekai-tls-file"
    error_message = "enable_cert_manager = false with tls.source = \"file\" should still write the file certificate."
  }
}

run "acme_email_required_for_letsencrypt" {
  command = plan

  variables {
    acme_email = null
  }

  expect_failures = [var.acme_email]
}

run "file_needs_certificate" {
  command = plan

  variables {
    acme_email = null
    tls = {
      source = "file"
    }
  }

  expect_failures = [var.tls_certificate]
}

run "secret_manager_needs_secret" {
  command = plan

  variables {
    acme_email = null
    tls = {
      source = "secret_manager"
    }
  }

  expect_failures = [var.tls]
}

run "secret_manager_takes_an_id_not_a_resource_name" {
  command = plan

  variables {
    acme_email = null
    tls = {
      source = "secret_manager"
      secret = "projects/acme-certs/secrets/ekai-wildcard"
    }
  }

  expect_failures = [var.tls]
}

run "unknown_source_rejected" {
  command = plan

  variables {
    tls = {
      source = "acm"
    }
  }

  expect_failures = [var.tls]
}
