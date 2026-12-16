# Plans of the repo root with every provider mocked -- no GCP project or
# cluster needed, nothing is created. Run from the repo root:
#
#   terraform init -backend=false && terraform test
#
# Run `terraform init` first even though nothing is downloaded for real
# runs: without it, terraform test fails with a misleading "Provider type
# mismatch" as soon as a test file uses `module { source = ... }`.

mock_provider "google" {}
mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "kubectl" {}
mock_provider "random" {}
mock_provider "time" {}

# Only the GKE cluster itself is replaced by its outputs: its outputs index
# master_auth[0], which a mocked google_container_cluster leaves empty at
# plan time, and Terraform before 1.11 can't override computed values at
# plan time. Everything else in the cluster module still plans.
override_module {
  target = module.cluster.module.gke
  outputs = {
    cluster_name           = "ekai-acme-gke"
    cluster_endpoint       = "203.0.113.10"
    cluster_ca_certificate = "Y2E="
    cluster_id             = "projects/acme-ekai/locations/us-east1/clusters/ekai-acme-gke"
  }
}

# The settings env/customer.tfvars ships, with its REPLACE_ME placeholders
# filled in.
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

# Every other setting at its default plans.
run "defaults_plan" {
  command = plan
}

# acme_email has no default, and what's set has to be an address. (A run
# can't leave out a variable the file sets, and a missing required variable
# errors the run rather than failing a validation, so "unset" is covered by
# null here and by scripts/lib/config.sh's own error.)
run "acme_email_null" {
  command = plan
  variables {
    acme_email = null
  }
  expect_failures = [var.acme_email]
}

run "acme_email_empty" {
  command = plan
  variables {
    acme_email = ""
  }
  expect_failures = [var.acme_email]
}

run "acme_email_placeholder" {
  command = plan
  variables {
    acme_email = "REPLACE_ME"
  }
  expect_failures = [var.acme_email]
}

run "acme_email_not_an_address" {
  command = plan
  variables {
    acme_email = "ops at acme.com"
  }
  expect_failures = [var.acme_email]
}
