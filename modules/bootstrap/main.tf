# The GCS state bucket is created by scripts/init-state-backend.sh, outside
# Terraform: Terraform needs the bucket to store its own state.

resource "google_dns_managed_zone" "env" {
  count         = var.manage_dns_zone ? 1 : 0
  project       = var.project_id
  name          = "${var.env}-zone"
  dns_name      = "${var.dns_zone}."
  description   = "Managed by Terraform — ${var.env} DNS zone"
  force_destroy = true # deletes all records before destroying the zone

  labels = {
    env     = var.env
    managed = "terraform"
  }
}

data "google_dns_managed_zone" "env" {
  count   = var.manage_dns_zone ? 0 : 1
  project = var.project_id
  name    = "${var.env}-zone"
}

# No google_compute_managed_ssl_certificate: it doesn't support wildcard
# domains. The platform submodule handles TLS.

# VPC, subnet, Cloud Router and Cloud NAT -- unless network.network names the
# client's own VPC, which is only looked up (below).
module "vpc" {
  source = "../vpc"
  count  = local.client_network ? 0 : 1

  project_id    = var.project_id
  env           = var.env
  region        = var.region
  vpc_name      = var.vpc_name
  subnet_cidr   = var.subnet_cidr
  pods_cidr     = var.pods_cidr
  services_cidr = var.services_cidr
}

# The client's own VPC (network.network set): only the subnet is read. The
# deployer gets compute.networkUser on that one subnet, which covers reading
# it but not the network, and the subnet names its network.
locals {
  client_network     = var.network.network != null
  network_project_id = coalesce(var.network.project_id, var.project_id)

  # Regional cluster: GKE puts the node pool in 3 of the region's zones, and
  # max_nodes is per zone. Each node takes a /24 of the pods range (110 pods
  # per node, GKE's default; the node pool doesn't change it), plus one
  # surge node per zone during upgrades (max_surge = 1).
  gke_zones       = 3
  pods_range_need = (var.max_nodes + 1) * local.gke_zones
}

data "google_compute_subnetwork" "client" {
  count   = local.client_network ? 1 : 0
  project = local.network_project_id
  region  = var.region
  name    = var.network.subnetwork

  lifecycle {
    postcondition {
      condition     = endswith(self.network, "/projects/${local.network_project_id}/global/networks/${var.network.network}")
      error_message = "Subnet ${var.network.subnetwork} belongs to ${self.network}, not to network ${var.network.network} in project ${local.network_project_id}."
    }
    postcondition {
      condition     = alltrue([for n in [var.network.pods_range_name, var.network.services_range_name] : contains(self.secondary_ip_range[*].range_name, n)])
      error_message = "Subnet ${var.network.subnetwork} has no secondary range named ${join(" or ", [for n in [var.network.pods_range_name, var.network.services_range_name] : n if !contains(self.secondary_ip_range[*].range_name, n)])}. Its secondary ranges: ${jsonencode(self.secondary_ip_range[*].range_name)}."
    }
    postcondition {
      condition     = try(pow(2, 24 - tonumber(split("/", one([for r in self.secondary_ip_range : r.ip_cidr_range if r.range_name == var.network.pods_range_name]))[1])) >= local.pods_range_need, true)
      error_message = "The pods range ${var.network.pods_range_name} is too small: every node takes a /24 of it, and with max_nodes = ${var.max_nodes} per zone in 3 zones plus one upgrade surge node per zone that is ${local.pods_range_need} nodes -- a /${24 - ceil(log(local.pods_range_need, 2))} or larger."
    }
    postcondition {
      condition = !anytrue([
        for c in concat([self.ip_cidr_range], self.secondary_ip_range[*].ip_cidr_range) :
        try(cidrhost("${split("/", c)[0]}/${min(tonumber(split("/", c)[1]), 28)}", 0) == cidrhost("${split("/", var.master_ipv4_cidr_block)[0]}/${min(tonumber(split("/", c)[1]), 28)}", 0), false)
      ])
      error_message = "master_ipv4_cidr_block (${var.master_ipv4_cidr_block}) overlaps a range of subnet ${var.network.subnetwork}. Pick a /28 that's free everywhere in the VPC and the networks peered with it."
    }
  }
}
