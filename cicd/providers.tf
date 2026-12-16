# The argocd provider is why this is a separate apply from ../ (see
# ../main.tf): its password has to be known before this apply starts -- from
# the combined root's state (self-service) or the master Secret Manager
# secret -- never from a resource in the same apply. The argocd and github
# credentials are resolved here, duplicating modules/cicd's locals, because
# providers can only be configured in the top-level config.

terraform {
  required_version = ">= 1.9"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 8.11"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.5"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.3"
    }
    kubectl = {
      source  = "alekc/kubectl"
      version = "~> 3.0"
    }
    argocd = {
      source  = "argoproj-labs/argocd"
      version = "~> 7.18"
    }
    github = {
      source  = "integrations/github"
      version = "~> 6.13"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.14"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.9"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}

# Endpoint and CA from the GKE API rather than remote state, which could point
# at a mismatched prefix; only the cluster name comes from the combined state.
data "google_client_config" "default" {}

data "google_container_cluster" "gke" {
  project  = var.project_id
  name     = data.terraform_remote_state.combined.outputs.cluster_name
  location = var.region
}

locals {
  cluster_endpoint = data.google_container_cluster.gke.endpoint
  cluster_ca       = data.google_container_cluster.gke.master_auth[0].cluster_ca_certificate
}

provider "kubernetes" {
  host                   = "https://${local.cluster_endpoint}"
  cluster_ca_certificate = base64decode(local.cluster_ca)
  token                  = data.google_client_config.default.access_token
}

provider "helm" {
  kubernetes = {
    host                   = "https://${local.cluster_endpoint}"
    cluster_ca_certificate = base64decode(local.cluster_ca)
    token                  = data.google_client_config.default.access_token
  }
}

provider "kubectl" {
  host                   = "https://${local.cluster_endpoint}"
  cluster_ca_certificate = base64decode(local.cluster_ca)
  token                  = data.google_client_config.default.access_token
  load_config_file       = false
}

# ── ArgoCD admin password ─────────────────────────────────────────────────────
data "google_secret_manager_secret_version" "master" {
  count   = var.cicd_provider == "none" ? 0 : 1
  project = var.project_id
  secret  = var.secrets_name
}

locals {
  argocd_admin_password = (
    var.cicd_provider == "none"
    ? data.terraform_remote_state.combined.outputs.argocd_admin_password_plaintext
    : jsondecode(data.google_secret_manager_secret_version.master[0].secret_data)["argocd_admin_password_plain"]
  )
}

provider "argocd" {
  # A port-forward to svc/argocd-server, which self-deploy.sh and
  # self-deploy-destroy.sh start before running terraform here. GCP's
  # token-based auth doesn't support the provider's own port-forwarding, and
  # an ingress hostname would wait on DNS delegation and the certificate.
  server_addr = "localhost:8080"
  username    = "admin"
  password    = local.argocd_admin_password
  insecure    = true
  plain_text  = true
}

provider "github" {
  owner = var.github_org
  token = local.github_token
}

locals {
  # Self-service never uses it.
  github_token = var.cicd_provider == "none" ? "" : jsondecode(data.google_secret_manager_secret_version.master[0].secret_data)["github_token"]
}
