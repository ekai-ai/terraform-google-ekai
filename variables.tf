# bootstrap + cluster + platform. ./cicd/variables.tf redeclares the ones the
# cicd apply needs: both read the same env/<env>.tfvars, and Terraform ignores
# keys a config doesn't declare. Values one module produces for another
# (vpc_name, subnet_name, cluster_name, ...) aren't variables: main.tf wires
# them module to module.

# ═══════════════════════════════════════════════════════════════════════════
# Shared with the cicd config
# ═══════════════════════════════════════════════════════════════════════════

variable "project_id" {
  description = "GCP project ID that owns all resources."
  type        = string
}

variable "region" {
  description = "GCP region (e.g. us-central1). Must match the state bucket location."
  type        = string
}

variable "env" {
  description = "Environment name (e.g. client1, dev, prod). Used in resource naming and state prefixes."
  type        = string
}

variable "secrets_name" {
  description = "Name of the Secret Manager secret containing DB credentials JSON. Ignored when cicd_provider = \"none\" (self-service generates its own DB credentials instead)."
  type        = string
  default     = ""
}

# ── CI/CD provider ─────────────────────────────────────────────────────────────
variable "cicd_provider" {
  description = <<-EOT
    CI/CD provider for building and pushing container images.
      cloud_build    — GCP Cloud Build triggers with GitHub webhooks.
      github_actions — GitHub Actions workflows with Workload Identity Federation.
      none           — self-service client mode: no CI at all. ArgoCD deploys the
                       ekai-saas Helm chart Ekai maintains instead of a git-based
                       manifest patch. This is the mode env/customer.tfvars uses.
  EOT
  type        = string
  default     = "none"
  validation {
    condition     = contains(["cloud_build", "github_actions", "none"], var.cicd_provider)
    error_message = "cicd_provider must be one of: cloud_build, github_actions, none."
  }
}

# ═══════════════════════════════════════════════════════════════════════════
# bootstrap submodule (Cloud DNS zone + VPC)
# ═══════════════════════════════════════════════════════════════════════════

variable "vpc_name" {
  description = "Base name for the VPC (prefixed with env)."
  type        = string
  default     = "vpc"
}

variable "subnet_cidr" {
  description = "Primary CIDR for the private subnet. Required unless network.network is set."
  type        = string
  default     = null
}

variable "pods_cidr" {
  description = "Secondary CIDR for GKE pods. Required unless network.network is set."
  type        = string
  default     = null
}

variable "services_cidr" {
  description = "Secondary CIDR for GKE services. Required unless network.network is set."
  type        = string
  default     = null
}

variable "dns_zone" {
  description = "DNS zone domain name (e.g. dev.example.com). Created by the bootstrap submodule when manage_dns_zone = true."
  type        = string
}

variable "manage_dns_zone" {
  description = "When true, create the Cloud DNS managed zone; when false, look up an existing zone."
  type        = bool
  default     = true
}

variable "network" {
  description = <<-EOT
    Your own VPC for the cluster, Cloud SQL and Filestore, instead of one
    created from subnet_cidr/pods_cidr/services_cidr. Empty (the default):
    the VPC, subnet, Cloud NAT and Cloud SQL's private services access are
    created here, as on every install so far.
      network, subnetwork -- the VPC and a subnet of it in `region`.
      project_id -- the project the VPC is in. Defaults to project_id; a
        different project makes it a Shared VPC, with that as the host
        project.
      pods_range_name, services_range_name -- the subnet's secondary ranges
        for pods and services. Each node takes a /24 of the pods range.
      psa_range_name -- optional: the allocated range of the VPC's existing
        private services access connection to put Cloud SQL and Filestore
        in. Unset: any of the connection's ranges.
    The VPC needs a private services access connection and, for the nodes'
    outbound traffic, Cloud NAT in `region`; none of it is created or
    changed here. master_ipv4_cidr_block has to be free in the VPC. See
    "Network" in README.md, including what a Shared VPC needs. These are for
    a new install: changing them on an existing one recreates the cluster.
  EOT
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

  validation {
    condition = (var.network.network == null
      ? alltrue([for v in values(var.network) : v == null])
      : alltrue([for v in [var.network.subnetwork, var.network.pods_range_name, var.network.services_range_name] : v != null])
    )
    error_message = "With network.network, set network.subnetwork, network.pods_range_name and network.services_range_name too. Without it, leave all of network unset."
  }

  validation {
    condition = alltrue([
      for k in ["network", "subnetwork", "pods_range_name", "services_range_name", "psa_range_name"] :
      var.network[k] == null || can(regex("^[a-z]([-a-z0-9]{0,61}[a-z0-9])?$", var.network[k]))
    ])
    error_message = "network.network, subnetwork and the range names are names, not URLs or CIDRs: lowercase letters, digits and hyphens, starting with a letter, up to 63 characters."
  }

  validation {
    condition     = var.network.project_id == null || can(regex("^[a-z][-a-z0-9]{4,28}[a-z0-9]$", var.network.project_id))
    error_message = "network.project_id must be a project ID (like my-host-project), not a project number or name."
  }

  validation {
    condition     = var.network.network == null || var.network.pods_range_name != var.network.services_range_name
    error_message = "network.pods_range_name and network.services_range_name must be two different ranges."
  }

  validation {
    condition = (var.network.network == null
      ? alltrue([for v in [var.subnet_cidr, var.pods_cidr, var.services_cidr] : v != null])
      : alltrue([for v in [var.subnet_cidr, var.pods_cidr, var.services_cidr] : v == null])
    )
    error_message = "subnet_cidr, pods_cidr and services_cidr are the ranges of the VPC created here: set all three, unless network.network is set -- then leave them unset, your subnet's ranges are used."
  }
}

# ═══════════════════════════════════════════════════════════════════════════
# cluster submodule (GKE, Cloud SQL, Artifact Registry, node service account)
# ═══════════════════════════════════════════════════════════════════════════

variable "cluster_name" {
  description = "Name of the GKE cluster. Defaults to \"ekai-<env>-gke\" when unset."
  type        = string
  default     = null
}

variable "node_machine_type" {
  description = "Compute Engine machine type for cluster nodes (e.g. e2-standard-8)."
  type        = string
  default     = "e2-standard-8"
}

variable "min_nodes" {
  description = "Minimum number of nodes per zone in the node pool."
  type        = number
  default     = 1
}

variable "max_nodes" {
  description = "Maximum number of nodes per zone in the node pool."
  type        = number
  default     = 5
}

variable "k8s_version" {
  description = "Kubernetes version prefix for the cluster (e.g. 1.35). Leave empty to let GKE pick the latest stable version."
  type        = string
  default     = ""
}

variable "db_instance_tier" {
  description = "Cloud SQL machine type (e.g. db-custom-2-7680)."
  type        = string
  default     = "db-custom-2-7680"
}

variable "db_version" {
  description = "PostgreSQL major version used in the instance name and database_version (e.g. 15)."
  type        = string
  default     = "15"
}

variable "enable_deletion_protection" {
  description = "Protect the GKE cluster and Cloud SQL instance from accidental `terraform destroy`. Set true once an environment is stable; set back to false before intentionally destroying it."
  type        = bool
  default     = false
}

variable "enable_erd_filestore" {
  description = "Back ERD's shared workspace with Filestore, a ReadWriteMany NFS volume. Enables GKE's Filestore CSI driver and creates a StorageClass. Each install gets one Basic HDD instance of 1 TiB, the tier minimum. Needs the Filestore API (file.googleapis.com) and an ekai-saas chart that has erd.workspace.accessMode. When false, the workspace is a ReadWriteOnce PVC (erd_storage_class in the cicd layer), and the four ERD pods prefer one node."
  type        = bool
  default     = true
}

variable "pipelines" {
  description = <<-EOT
    Map of logical service names to pipeline metadata.
    Keys are used as Artifact Registry repository-ID suffixes (<env>-<key>).
    Values are arbitrary metadata objects (may be empty maps {}).
    Example:
      pipelines = {
        api      = {}
        worker   = {}
        frontend = {}
      }
  EOT
  type        = map(any)
  default     = {}
}

variable "cloudbuild_sa_email" {
  description = "Cloud Build SA email for Artifact Registry writer access. Leave empty to auto-compute from project number: <number>@cloudbuild.gserviceaccount.com."
  type        = string
  default     = ""
}

variable "master_ipv4_cidr_block" {
  description = "CIDR for the GKE control plane private endpoint (/28). Must not overlap any range in the VPC or networks peered with it -- with your own VPC (network.network), pick one that's free there. Default: 172.16.0.0/28."
  type        = string
  default     = "172.16.0.0/28"

  validation {
    condition     = try(endswith(var.master_ipv4_cidr_block, "/28") && cidrhost(var.master_ipv4_cidr_block, 0) == split("/", var.master_ipv4_cidr_block)[0], false)
    error_message = "master_ipv4_cidr_block must be a /28 CIDR starting on a /28 boundary, like 172.16.0.0/28 or 172.16.0.16/28."
  }
}

# ═══════════════════════════════════════════════════════════════════════════
# platform submodule (nginx ingress, ESO, ArgoCD, KEDA, reloader, cert-manager,
# ECR pull auth, Redis, Neo4j)
# ═══════════════════════════════════════════════════════════════════════════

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

variable "argocd_ingress_host" {
  description = "Hostname for the ArgoCD Ingress. Optional -- defaults to \"argocd.<dns_zone>\" when unset."
  type        = string
  default     = null
}

variable "tls_secret_name" {
  description = "Name of the K8s TLS Secret used by ArgoCD and other Ingresses (written by cert-manager or from the certificate tls.source names)."
  type        = string
  default     = "wildcard-tls"
}

variable "tls" {
  description = <<-EOT
    Where the wildcard certificate for *.<dns_zone> comes from.
      source = "letsencrypt" (default) -- cert-manager issues and renews it
               through a DNS-01 challenge on the Cloud DNS zone. Needs
               acme_email.
      source = "secret_manager" -- the client's certificate in GCP Secret
               Manager. secret: ID of a secret holding the PEM certificate,
               its intermediates and the unencrypted private key (or set
               key_secret to a second secret holding the key).
               secret_project: the project they're in, when it isn't
               project_id. ESO re-reads them every hour, so a new secret
               version reaches the cluster without a redeploy.
      source = "file" -- PEM content passed in tls_certificate
               (examples/self-deploy/root reads it from files). The private
               key is then stored in the Terraform state. Renewing means
               replacing the files and applying again.
    "secret_manager" and "file" don't install cert-manager. The certificate
    must cover *.<dns_zone>, or every hostname this serves (portal, backend,
    erd, argocd).
  EOT
  type = object({
    source         = optional(string, "letsencrypt")
    secret         = optional(string)
    key_secret     = optional(string)
    secret_project = optional(string)
  })
  default  = {}
  nullable = false

  validation {
    condition     = contains(["letsencrypt", "secret_manager", "file"], var.tls.source)
    error_message = "tls.source must be \"letsencrypt\", \"secret_manager\" or \"file\"."
  }

  validation {
    condition = var.tls.source != "secret_manager" || (
      can(regex("^[A-Za-z0-9_-]{1,255}$", var.tls.secret))
      && (var.tls.key_secret == null || can(regex("^[A-Za-z0-9_-]{1,255}$", var.tls.key_secret)))
      && (var.tls.secret_project == null || can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.tls.secret_project)))
    )
    error_message = "tls.source = \"secret_manager\" needs tls.secret: the ID of the Secret Manager secret (not its full resource name) holding the PEM certificate and intermediates. tls.key_secret, if set, is a secret ID too, and tls.secret_project a project ID."
  }
}

variable "tls_certificate" {
  description = "PEM content for tls.source = \"file\": the certificate followed by its intermediate certificate(s), and its unencrypted private key. Ignored for other sources."
  type = object({
    certificate_pem = string
    private_key_pem = string
  })
  default   = null
  sensitive = true

  validation {
    condition     = var.tls.source != "file" || var.tls_certificate != null
    error_message = "tls.source is \"file\" but tls_certificate isn't set."
  }
}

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

variable "reflector_chart_version" {
  description = "emberstack reflector Helm chart version. Mirrors the wildcard TLS Secret into other namespaces. Pinned so every install gets the same, tested reflector."
  type        = string
  default     = "10.0.78"
}

variable "image_updater_chart_version" {
  description = "argocd-image-updater Helm chart version. Pinned so every install gets the same, tested Image Updater."
  type        = string
  default     = "1.5.0"
}

variable "enable_cert_manager" {
  description = "Deprecated -- use tls.source. Left unset, cert-manager runs exactly when tls.source = \"letsencrypt\". false with Let's Encrypt still means what it always did: no cert-manager, and a TLS secret named tls_secret_name provided by hand in argocd, ekai-saas and ingress-nginx. true with another tls.source is an error."
  type        = bool
  default     = null

  validation {
    condition     = var.enable_cert_manager != true || var.tls.source == "letsencrypt"
    error_message = "enable_cert_manager = true conflicts with tls.source = \"${var.tls.source}\": cert-manager only issues Let's Encrypt certificates. Remove enable_cert_manager (it's deprecated) and keep tls.source."
  }
}

variable "cert_manager_sa_id" {
  description = "Service account ID for cert-manager Workload Identity. Override per-env to avoid conflicts in shared projects."
  type        = string
  default     = ""
}

# ── ECR pull auth (optional — GKE pulling images from AWS ECR) ────────────────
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
  description = "AWS account ID owning the ECR registry (e.g. 123456789012). Required when enable_ecr_pull_auth = true."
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
  description = "Email for Let's Encrypt certificate notifications. Required when tls.source = \"letsencrypt\" (the default), ignored otherwise."
  type        = string
  default     = null

  # Each install registers its own ACME account, and customer.tfvars ships a
  # "REPLACE_ME" placeholder the validation rejects.
  validation {
    condition     = var.tls.source != "letsencrypt" || var.enable_cert_manager == false || (var.acme_email != "" && var.acme_email != "REPLACE_ME" && can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.acme_email)))
    error_message = "acme_email must be a real email address when tls.source is \"letsencrypt\" (the default) -- got nothing, the literal placeholder \"REPLACE_ME\", or something that doesn't look like an email."
  }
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

variable "enable_image_cache" {
  description = "Self-service only: pull app images through an Artifact Registry pull-through cache of image_cache_upstream_url, instead of from ECR Public directly. Avoids ECR Public's anonymous per-IP rate limit (429s)."
  type        = bool
  default     = true
}

variable "image_cache_upstream_url" {
  description = "Upstream registry the image cache fetches from, as an https URL with no path. existing_image_registry_base_url must be on this host for the cache to be used."
  type        = string
  default     = "https://public.ecr.aws"
}
