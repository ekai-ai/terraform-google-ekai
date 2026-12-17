variable "project_id" {
  description = "GCP project ID"
  type        = string
}

variable "region" {
  description = "GCP region (e.g. us-central1)"
  type        = string
}

variable "env" {
  description = "Environment name (e.g. dev, staging, prod)"
  type        = string
}

variable "vpc_name" {
  description = "Base name for the VPC (prefixed with env)"
  type        = string
  default     = "vpc"
}

variable "subnet_cidr" {
  description = "Primary CIDR for the private subnet"
  type        = string
  default     = null
}

variable "pods_cidr" {
  description = "Secondary CIDR for GKE pods"
  type        = string
  default     = null
}

variable "services_cidr" {
  description = "Secondary CIDR for GKE services"
  type        = string
  default     = null
}

variable "dns_zone" {
  description = "DNS zone domain name (e.g. dev.example.com)"
  type        = string
}

variable "manage_dns_zone" {
  description = "When true, create the Cloud DNS managed zone; when false, look up an existing zone"
  type        = bool
  default     = true
}

variable "network" {
  description = "The client's own VPC instead of one created here -- see the root module's variable of the same name. Empty: create the VPC."
  type = object({
    project_id          = optional(string)
    network             = optional(string)
    subnetwork          = optional(string)
    pods_range_name     = optional(string)
    services_range_name = optional(string)
    psa_range_name      = optional(string)
  })
  default  = {}
  nullable = false
}

variable "max_nodes" {
  description = "Node pool maximum per zone -- for checking the client's pods range is big enough."
  type        = number
  default     = 5
}

variable "master_ipv4_cidr_block" {
  description = "GKE control plane range -- for checking it doesn't overlap the client's subnet."
  type        = string
  default     = "172.16.0.0/28"
}
