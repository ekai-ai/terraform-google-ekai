# The network settings (var.network): a VPC created here, the client's own
# VPC in project_id, or a Shared VPC in a host project.
#
# The first runs plan the whole root, as settings.tftest.hcl does, with the
# client's subnet replaced by what GCP would return for it. The runs after
# them plan single modules for what the root can't see: which resources get
# created, and what Cloud SQL and the Filestore StorageClass are given.
# (modules/gke can't be planned on its own here: its outputs index
# master_auth[0], which a mocked cluster leaves empty at plan time before
# Terraform 1.11. It gets bootstrap's outputs, checked in shared_vpc.)

mock_provider "google" {}
mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "kubectl" {}
mock_provider "random" {}
mock_provider "time" {}

override_module {
  target = module.cluster.module.gke
  outputs = {
    cluster_name           = "ekai-acme-gke"
    cluster_endpoint       = "203.0.113.10"
    cluster_ca_certificate = "Y2E="
    cluster_id             = "projects/acme-ekai/locations/us-east1/clusters/ekai-acme-gke"
  }
}

# The client's subnet: a /20 with a /16 for pods and a /20 for services, in
# a VPC named corp-vpc in the host project corp-host.
override_data {
  target = module.bootstrap.data.google_compute_subnetwork.client
  values = {
    self_link     = "https://www.googleapis.com/compute/v1/projects/corp-host/regions/us-east1/subnetworks/gke"
    network       = "https://www.googleapis.com/compute/v1/projects/corp-host/global/networks/corp-vpc"
    region        = "us-east1"
    ip_cidr_range = "10.40.0.0/20"
    secondary_ip_range = [
      { range_name = "gke-pods", ip_cidr_range = "10.44.0.0/16" },
      { range_name = "gke-services", ip_cidr_range = "10.45.0.0/20" },
    ]
  }
}

# The same subnet, for the runs that plan ./modules/bootstrap on its own.
override_data {
  target = data.google_compute_subnetwork.client
  values = {
    self_link     = "https://www.googleapis.com/compute/v1/projects/corp-host/regions/us-east1/subnetworks/gke"
    network       = "https://www.googleapis.com/compute/v1/projects/corp-host/global/networks/corp-vpc"
    region        = "us-east1"
    ip_cidr_range = "10.40.0.0/20"
    secondary_ip_range = [
      { range_name = "gke-pods", ip_cidr_range = "10.44.0.0/16" },
      { range_name = "gke-services", ip_cidr_range = "10.45.0.0/20" },
    ]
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

# ── The whole root ───────────────────────────────────────────────────────────

run "default_network" {
  command = plan

  assert {
    condition     = !module.bootstrap.client_network && module.bootstrap.network_self_link == null
    error_message = "Without network.network the VPC should be created here."
  }
}

run "shared_vpc" {
  command = plan

  variables {
    subnet_cidr   = null
    pods_cidr     = null
    services_cidr = null
    network = {
      project_id          = "corp-host"
      network             = "corp-vpc"
      subnetwork          = "gke"
      pods_range_name     = "gke-pods"
      services_range_name = "gke-services"
      psa_range_name      = "corp-psa"
    }
  }

  assert {
    condition     = output.vpc_name == "corp-vpc" && output.vpc_id == "projects/corp-host/global/networks/corp-vpc"
    error_message = "The cluster's VPC should be the host project's corp-vpc."
  }

  assert {
    condition = (module.bootstrap.client_network
      && module.bootstrap.network_project_id == "corp-host"
      && module.bootstrap.subnet_self_link == "https://www.googleapis.com/compute/v1/projects/corp-host/regions/us-east1/subnetworks/gke"
      && module.bootstrap.pods_range_name == "gke-pods"
      && module.bootstrap.services_range_name == "gke-services"
    && module.bootstrap.psa_range_name == "corp-psa")
    error_message = "The client's subnet and range names should be passed on."
  }
}

# ── Validations ──────────────────────────────────────────────────────────────

run "network_without_subnet" {
  command = plan
  variables {
    subnet_cidr   = null
    pods_cidr     = null
    services_cidr = null
    network = {
      network = "corp-vpc"
    }
  }
  expect_failures = [var.network]
}

run "network_fields_without_network" {
  command = plan
  variables {
    network = {
      psa_range_name = "corp-psa"
    }
  }
  expect_failures = [var.network]
}

run "network_with_cidrs" {
  command = plan
  variables {
    network = {
      network             = "corp-vpc"
      subnetwork          = "gke"
      pods_range_name     = "gke-pods"
      services_range_name = "gke-services"
    }
  }
  expect_failures = [var.network]
}

run "no_network_no_cidrs" {
  command = plan
  variables {
    pods_cidr = null
  }
  expect_failures = [var.network]
}

run "network_as_url" {
  command = plan
  variables {
    subnet_cidr   = null
    pods_cidr     = null
    services_cidr = null
    network = {
      network             = "projects/corp-host/global/networks/corp-vpc"
      subnetwork          = "gke"
      pods_range_name     = "gke-pods"
      services_range_name = "gke-services"
    }
  }
  expect_failures = [var.network]
}

run "network_project_number" {
  command = plan
  variables {
    subnet_cidr   = null
    pods_cidr     = null
    services_cidr = null
    network = {
      project_id          = "123456789012"
      network             = "corp-vpc"
      subnetwork          = "gke"
      pods_range_name     = "gke-pods"
      services_range_name = "gke-services"
    }
  }
  expect_failures = [var.network]
}

run "same_range_twice" {
  command = plan
  variables {
    subnet_cidr   = null
    pods_cidr     = null
    services_cidr = null
    network = {
      network             = "corp-vpc"
      subnetwork          = "gke"
      pods_range_name     = "gke-pods"
      services_range_name = "gke-pods"
    }
  }
  expect_failures = [var.network]
}

run "master_cidr_not_28" {
  command = plan
  variables {
    master_ipv4_cidr_block = "172.16.0.0/24"
  }
  expect_failures = [var.master_ipv4_cidr_block]
}

run "master_cidr_misaligned" {
  command = plan
  variables {
    master_ipv4_cidr_block = "172.16.0.8/28"
  }
  expect_failures = [var.master_ipv4_cidr_block]
}

run "master_cidr_not_a_cidr" {
  command = plan
  variables {
    master_ipv4_cidr_block = "172.16.0.0"
  }
  expect_failures = [var.master_ipv4_cidr_block]
}

# ── Checks against the client's subnet ──────────────────────────────────────
# Planned on ./modules/bootstrap: a test can't expect a failure from a data
# source inside a module.

run "subnet_in_another_network" {
  command = plan
  module {
    source = "./modules/bootstrap"
  }
  variables {
    subnet_cidr   = null
    pods_cidr     = null
    services_cidr = null
    network = {
      project_id          = "corp-host"
      network             = "other-vpc"
      subnetwork          = "gke"
      pods_range_name     = "gke-pods"
      services_range_name = "gke-services"
    }
  }
  expect_failures = [data.google_compute_subnetwork.client]
}

run "missing_secondary_range" {
  command = plan
  module {
    source = "./modules/bootstrap"
  }
  variables {
    subnet_cidr   = null
    pods_cidr     = null
    services_cidr = null
    network = {
      project_id          = "corp-host"
      network             = "corp-vpc"
      subnetwork          = "gke"
      pods_range_name     = "pods"
      services_range_name = "gke-services"
    }
  }
  expect_failures = [data.google_compute_subnetwork.client]
}

# The /16 has room for 256 nodes. max_nodes = 100 per zone is (100 + 1) * 3
# = 303 with upgrade surge.
run "pods_range_too_small" {
  command = plan
  module {
    source = "./modules/bootstrap"
  }
  variables {
    subnet_cidr   = null
    pods_cidr     = null
    services_cidr = null
    max_nodes     = 100
    network = {
      project_id          = "corp-host"
      network             = "corp-vpc"
      subnetwork          = "gke"
      pods_range_name     = "gke-pods"
      services_range_name = "gke-services"
    }
  }
  expect_failures = [data.google_compute_subnetwork.client]
}

run "master_cidr_overlaps_subnet" {
  command = plan
  module {
    source = "./modules/bootstrap"
  }
  variables {
    subnet_cidr            = null
    pods_cidr              = null
    services_cidr          = null
    master_ipv4_cidr_block = "10.45.15.240/28"
    network = {
      project_id          = "corp-host"
      network             = "corp-vpc"
      subnetwork          = "gke"
      pods_range_name     = "gke-pods"
      services_range_name = "gke-services"
    }
  }
  expect_failures = [data.google_compute_subnetwork.client]
}

# ── Single modules ───────────────────────────────────────────────────────────

run "bootstrap_creates_vpc" {
  command = plan
  module {
    source = "./modules/bootstrap"
  }
  assert {
    condition     = length(module.vpc) == 1 && length(data.google_compute_subnetwork.client) == 0
    error_message = "Without network.network the VPC module should be used, and no subnet looked up."
  }
}

run "bootstrap_client_vpc" {
  command = plan
  module {
    source = "./modules/bootstrap"
  }
  variables {
    subnet_cidr   = null
    pods_cidr     = null
    services_cidr = null
    network = {
      network             = "corp-vpc"
      subnetwork          = "gke"
      pods_range_name     = "gke-pods"
      services_range_name = "gke-services"
    }
  }
  override_data {
    target = data.google_compute_subnetwork.client
    values = {
      network       = "https://www.googleapis.com/compute/v1/projects/acme-ekai/global/networks/corp-vpc"
      ip_cidr_range = "10.40.0.0/20"
      secondary_ip_range = [
        { range_name = "gke-pods", ip_cidr_range = "10.44.0.0/16" },
        { range_name = "gke-services", ip_cidr_range = "10.45.0.0/20" },
      ]
    }
  }
  assert {
    condition     = length(module.vpc) == 0 && data.google_compute_subnetwork.client[0].project == "acme-ekai"
    error_message = "With the client's VPC in project_id, no VPC, NAT or router should be created, and the subnet looked up in project_id."
  }
  assert {
    condition     = output.vpc_id == "projects/acme-ekai/global/networks/corp-vpc"
    error_message = "vpc_id should name the client's VPC in project_id."
  }
}

run "cloud_sql_creates_psa" {
  command = plan
  module {
    source = "./modules/cloud_sql"
  }
  variables {
    vpc_name     = "acme-vpc"
    self_service = true
  }
  override_data {
    target = data.google_compute_network.vpc
    values = {
      id = "projects/acme-ekai/global/networks/acme-vpc"
    }
  }
  assert {
    condition = (length(google_compute_global_address.private_service_range) == 1
      && length(google_service_networking_connection.private_vpc_connection) == 1
      && google_sql_database_instance.postgres.settings[0].ip_configuration[0].private_network == "projects/acme-ekai/global/networks/acme-vpc"
    && google_sql_database_instance.postgres.settings[0].ip_configuration[0].allocated_ip_range == null)
    error_message = "Without the client's VPC, the private services access range and connection should be created here, and Cloud SQL put in the looked-up VPC as before."
  }
}

run "cloud_sql_client_psa" {
  command = plan
  module {
    source = "./modules/cloud_sql"
  }
  variables {
    vpc_name       = "corp-vpc"
    self_service   = true
    network_id     = "projects/corp-host/global/networks/corp-vpc"
    psa_range_name = "corp-psa"
  }
  assert {
    condition = (length(google_compute_global_address.private_service_range) == 0
      && length(google_service_networking_connection.private_vpc_connection) == 0
    && length(data.google_compute_network.vpc) == 0)
    error_message = "In the client's VPC nothing private-services-access should be created, and the network not looked up."
  }
  assert {
    condition = (google_sql_database_instance.postgres.settings[0].ip_configuration[0].private_network == "projects/corp-host/global/networks/corp-vpc"
    && google_sql_database_instance.postgres.settings[0].ip_configuration[0].allocated_ip_range == "corp-psa")
    error_message = "Cloud SQL should go in the client's VPC and psa_range_name."
  }
}

run "filestore_default" {
  command = plan
  module {
    source = "./modules/platform"
  }
  variables {
    cluster_name = "ekai-acme-gke"
    vpc_name     = "acme-vpc"
  }
  assert {
    condition     = kubernetes_storage_class_v1.erd_filestore[0].parameters == tomap({ tier = "standard", network = "acme-vpc" })
    error_message = "The default Filestore class should stay exactly as before: the VPC's bare name, no connect mode."
  }
}

run "filestore_shared_vpc" {
  command = plan
  module {
    source = "./modules/platform"
  }
  variables {
    cluster_name         = "ekai-acme-gke"
    vpc_name             = "corp-vpc"
    filestore_network_id = "projects/corp-host/global/networks/corp-vpc"
    psa_range_name       = "corp-psa"
  }
  assert {
    condition = kubernetes_storage_class_v1.erd_filestore[0].parameters == tomap({
      tier                = "standard"
      network             = "projects/corp-host/global/networks/corp-vpc"
      "connect-mode"      = "PRIVATE_SERVICE_ACCESS"
      "reserved-ip-range" = "corp-psa"
    })
    error_message = "In the client's VPC, Filestore should use its full network path and private services access range."
  }
}
