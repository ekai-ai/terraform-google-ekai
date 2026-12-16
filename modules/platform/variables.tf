variable "project_id" {
  description = "GCP project ID that owns the cluster and Secret Manager secrets."
  type        = string
}

variable "region" {
  description = "GCP region of the GKE cluster (e.g. us-central1)."
  type        = string
}

variable "env" {
  description = "Environment name (e.g. dev, staging, prod). Used for resource naming."
  type        = string
}

# ── From module.cluster's outputs (../../main.tf) ─────────────────────────────

variable "cluster_name" {
  description = "GKE cluster name (sourced from the cluster submodule's output) — used by module.eso for its Workload Identity binding."
  type        = string
}

# ── ArgoCD ────────────────────────────────────────────────────────────────────

variable "argocd_namespace" {
  description = "Kubernetes namespace for ArgoCD."
  type        = string
  default     = "argocd"
}

variable "argocd_admin_password_hashed" {
  description = "Bcrypt-hashed ArgoCD admin password (use: htpasswd -nbBC 10 '' PASSWORD | tr -d ':' | sed 's/$2y/$2a/'). Leave empty when cicd_provider = \"none\" -- self-service generates its own."
  type        = string
  sensitive   = true
  default     = ""
}

variable "cicd_provider" {
  description = "CI/CD provider: \"cloud_build\", \"github_actions\", or \"none\" (self-service — no CI/CD, no master secret, Terraform generates DB/Redis/Neo4j/ArgoCD credentials directly)."
  type        = string
  default     = "none"
  validation {
    condition     = contains(["cloud_build", "github_actions", "none"], var.cicd_provider)
    error_message = "cicd_provider must be one of: cloud_build, github_actions, none."
  }
}

variable "dns_zone" {
  description = "Base DNS zone for this environment (e.g. dev.example.com) -- derives argocd_ingress_host when it's left unset."
  type        = string
}

variable "argocd_ingress_host" {
  description = "Hostname for the ArgoCD Ingress. Optional -- defaults to \"argocd.<dns_zone>\" when unset."
  type        = string
  default     = null
}

variable "tls_secret_name" {
  description = "Name of the K8s TLS Secret used by ArgoCD and other Ingresses (created by cert-manager or pre-provisioned)."
  type        = string
  default     = "wildcard-tls"
}

# ── Chart versions ─────────────────────────────────────────────────────────────

variable "nginx_ingress_chart_version" {
  description = "ingress-nginx Helm chart version."
  type        = string
  default     = "4.15.1"
}

variable "eso_chart_version" {
  description = "External Secrets Operator Helm chart version."
  type        = string
  default     = "0.10.3"
}

variable "argocd_chart_version" {
  description = "argo-cd Helm chart version. Pinned so every install gets the same, tested ArgoCD."
  type        = string
  default     = "10.18.0"
}

variable "keda_chart_version" {
  description = "KEDA Helm chart version."
  type        = string
  default     = "2.16.0"
}

variable "reloader_chart_version" {
  description = "Stakater Reloader Helm chart version — auto-restarts pods when K8s Secrets change."
  type        = string
  default     = "1.2.0"
}

variable "cert_manager_chart_version" {
  description = "cert-manager Helm chart version."
  type        = string
  default     = "v1.14.5"
}

variable "enable_cert_manager" {
  description = "Deploy cert-manager for GKE TLS certificate management. Set false if TLS is handled externally."
  type        = bool
  default     = true
}

variable "cert_manager_sa_id" {
  description = "Service account ID for cert-manager Workload Identity. Override per-env to avoid conflicts in shared projects."
  type        = string
  default     = ""
}

# ── ECR pull auth (optional — GKE pulling images from AWS ECR) ────────────────
# A CronJob refreshes the ECR token every 6h (tokens expire after 12h).
variable "enable_ecr_pull_auth" {
  description = "Deploy the ECR pull auth CronJob so GKE can pull images from AWS ECR. Requires ecr_credentials_secret_name, aws_account_id, aws_ecr_region."
  type        = bool
  default     = false
}

variable "ecr_credentials_secret_name" {
  description = "GCP Secret Manager secret name holding AWS IAM creds JSON: {\"AWS_ACCESS_KEY_ID\":\"AKIA...\",\"AWS_SECRET_ACCESS_KEY\":\"...\"}. Required when enable_ecr_pull_auth = true."
  type        = string
  default     = ""
}

variable "aws_account_id" {
  description = "AWS account ID owning the ECR registry (e.g. 123456789012). Used to construct ACCOUNT.dkr.ecr.REGION.amazonaws.com. Required when enable_ecr_pull_auth = true."
  type        = string
  default     = ""
}

variable "aws_ecr_region" {
  description = "AWS region of the ECR registry (e.g. us-east-1). Required when enable_ecr_pull_auth = true."
  type        = string
  default     = "us-east-1"
}

variable "ecr_namespace" {
  description = "Kubernetes namespace where the ECR pull secret and CronJob are created."
  type        = string
  default     = "ekai-saas"
}

variable "acme_email" {
  description = "Email for Let's Encrypt certificate notifications. Required when cert-manager is enabled, ignored otherwise."
  type        = string
  default     = null

  validation {
    condition     = !var.enable_cert_manager || (var.acme_email != "" && var.acme_email != "REPLACE_ME" && can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.acme_email)))
    error_message = "acme_email must be a real email address when cert-manager is enabled -- got nothing, the literal placeholder \"REPLACE_ME\", or something that doesn't look like an email."
  }
}

# ── Client certificate (tls.source = "secret_manager" or "file") ─────────────
variable "tls_source" {
  description = "Where the wildcard certificate comes from: \"letsencrypt\" (cert-manager, when enable_cert_manager is true), \"secret_manager\" or \"file\" (modules/tls_secret). The root variable tls.source."
  type        = string
  default     = "letsencrypt"

  validation {
    condition     = contains(["letsencrypt", "secret_manager", "file"], var.tls_source)
    error_message = "tls_source must be \"letsencrypt\", \"secret_manager\" or \"file\"."
  }

  validation {
    condition     = var.tls_source == "letsencrypt" || !var.enable_cert_manager
    error_message = "cert-manager only issues Let's Encrypt certificates: enable_cert_manager must be false when tls_source isn't \"letsencrypt\"."
  }
}

variable "tls_secret_manager" {
  description = "tls_source = \"secret_manager\" only: the Secret Manager secret holding the certificate chain (and the key unless key_secret is set), an optional separate key secret, and the project they're in (defaults to project_id)."
  type = object({
    secret         = optional(string)
    key_secret     = optional(string)
    secret_project = optional(string)
  })
  default  = {}
  nullable = false
}

variable "tls_certificate" {
  description = "tls_source = \"file\" only: PEM certificate (followed by its intermediates) and unencrypted private key."
  type = object({
    certificate_pem = string
    private_key_pem = string
  })
  default   = null
  sensitive = true
}

# ── Neo4j ─────────────────────────────────────────────────────────────────────
variable "enable_neo4j" {
  description = "Deploy Neo4j community edition in-cluster."
  type        = bool
  default     = false
}

# ── Redis Stack ────────────────────────────────────────────────────────────────
variable "enable_redis_stack" {
  description = "Deploy Redis Stack (Bitnami redis chart) in-cluster."
  type        = bool
  default     = false
}

variable "redis_namespace" {
  description = "Kubernetes namespace where Redis is installed."
  type        = string
  default     = "redis"
}

variable "redis_storage_size" {
  description = "PVC size for each Redis pod (master and each replica)."
  type        = string
  default     = "10Gi"
}

variable "redis_storage_class" {
  description = "StorageClass for the Redis PVCs."
  type        = string
  default     = "standard-rwo"
}

variable "neo4j_namespace" {
  description = "Kubernetes namespace where Neo4j is installed."
  type        = string
  default     = "neo4j"
}

variable "neo4j_storage_size" {
  description = "Size of the Neo4j data volume."
  type        = string
  default     = "20Gi"
}

variable "neo4j_storage_class" {
  description = "StorageClass for the Neo4j data volume. null uses GKE's default StorageClass (standard-rwo). A PVC's class can't change after it's created, so don't set this on an install that already has one."
  type        = string
  default     = null
}

variable "neo4j_memory_request" {
  description = "Memory request for the Neo4j pod."
  type        = string
  default     = "2Gi"
}

variable "neo4j_memory_limit" {
  description = "Memory limit for the Neo4j pod."
  type        = string
  default     = "4Gi"
}

# ── ERD Filestore workspace ─────────────────────────────────────────────────
variable "enable_erd_filestore" {
  description = "Create a Filestore StorageClass for ERD's shared workspace. The cicd layer reads the class name from this layer's erd_filestore_storage_class output and mounts the workspace as a ReadWriteMany PVC. When false, the workspace is a ReadWriteOnce PVC."
  type        = bool
  default     = true
}

variable "vpc_name" {
  description = "VPC that dynamically provisioned Filestore instances attach to. Must be the cluster's VPC, so the nodes can reach the instances. Wired from the bootstrap submodule's output."
  type        = string
}

variable "filestore_network_id" {
  description = "The client's own VPC (projects/<project>/global/networks/<name>): Filestore instances then use its private services access connection. null: vpc_name, with a peering per instance."
  type        = string
  default     = null
}

variable "psa_range_name" {
  description = "With filestore_network_id: the private services access range to put Filestore instances in. null: any of the connection's ranges."
  type        = string
  default     = null
}

variable "reflector_chart_version" {
  description = "emberstack reflector Helm chart version -- mirrors the wildcard TLS Secret into other namespaces."
  type        = string
  default     = "10.0.78"
}

variable "image_updater_chart_version" {
  description = "argocd-image-updater Helm chart version, passed to the argocd module."
  type        = string
  default     = "1.5.0"
}
