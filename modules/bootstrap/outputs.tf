output "vpc_name" {
  description = "Name of the VPC network"
  value       = local.client_network ? var.network.network : module.vpc[0].vpc_name
}

output "vpc_id" {
  description = "ID of the VPC network (projects/<project>/global/networks/<name>)"
  value       = local.client_network ? "projects/${local.network_project_id}/global/networks/${var.network.network}" : module.vpc[0].vpc_id
}

output "subnet_name" {
  description = "Name of the private subnet"
  value       = local.client_network ? var.network.subnetwork : module.vpc[0].subnet_name
}

output "subnet_self_link" {
  description = "Self-link of the private subnet"
  value       = local.client_network ? data.google_compute_subnetwork.client[0].self_link : module.vpc[0].subnet_self_link
}

output "pods_range_name" {
  description = "Secondary IP range name for GKE pods"
  value       = local.client_network ? var.network.pods_range_name : module.vpc[0].pods_range_name
}

output "services_range_name" {
  description = "Secondary IP range name for GKE services"
  value       = local.client_network ? var.network.services_range_name : module.vpc[0].services_range_name
}

output "client_network" {
  description = "true when the cluster goes in the client's own VPC (network.network) instead of one created here"
  value       = local.client_network
}

output "network_project_id" {
  description = "Project the VPC is in: project_id, or a Shared VPC host project"
  value       = local.network_project_id
}

output "network_self_link" {
  description = "Self-link of the client's VPC, read from its subnet. null when the VPC is created here."
  value       = local.client_network ? data.google_compute_subnetwork.client[0].network : null
}

output "psa_range_name" {
  description = "The client's private services access range for Cloud SQL and Filestore (network.psa_range_name). null when unset."
  value       = var.network.psa_range_name
}

output "dns_zone_name" {
  description = "Cloud DNS managed zone resource name"
  value = (
    var.manage_dns_zone
    ? google_dns_managed_zone.env[0].name
    : data.google_dns_managed_zone.env[0].name
  )
}

output "dns_zone_dns_name" {
  description = "DNS name of the managed zone (e.g. dev.example.com.)"
  value = (
    var.manage_dns_zone
    ? google_dns_managed_zone.env[0].dns_name
    : data.google_dns_managed_zone.env[0].dns_name
  )
}

output "name_servers" {
  description = "Cloud DNS nameservers for this zone -- delegate dns_zone to these at your domain registrar (matches AWS's route53_name_servers output)."
  value = (
    var.manage_dns_zone
    ? google_dns_managed_zone.env[0].name_servers
    : data.google_dns_managed_zone.env[0].name_servers
  )
}
