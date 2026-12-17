# Provider configuration for bootstrap + cluster + platform. argocd and github
# are configured in ./cicd/providers.tf: only modules/cicd uses them, and cicd
# is a separate apply (see main.tf).
#
# Every module declares the same google "~> 8.11": Terraform intersects the
# constraints of every module it loads, so they must agree.
#
# >= 1.9: variable validations that reference other variables need 1.9+.

terraform {
  required_version = ">= 1.9"

  # No backend: this is a reusable module. examples/self-deploy/root/ is the
  # applied root config.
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
    time = {
      source  = "hashicorp/time"
      version = "~> 0.14"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.9"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}

# Configured from module.cluster's outputs in this same apply: Terraform
# connects only when the first kubernetes/helm/kubectl resource is planned,
# after the cluster exists, and the token comes fresh from the google
# provider's identity. The argocd provider can't do this, hence ./cicd/.
data "google_client_config" "default" {}

provider "kubernetes" {
  host                   = "https://${module.cluster.cluster_endpoint}"
  cluster_ca_certificate = base64decode(module.cluster.cluster_ca_certificate)
  token                  = data.google_client_config.default.access_token
}

provider "helm" {
  kubernetes = {
    host                   = "https://${module.cluster.cluster_endpoint}"
    cluster_ca_certificate = base64decode(module.cluster.cluster_ca_certificate)
    token                  = data.google_client_config.default.access_token
  }
}

provider "kubectl" {
  host                   = "https://${module.cluster.cluster_endpoint}"
  cluster_ca_certificate = base64decode(module.cluster.cluster_ca_certificate)
  token                  = data.google_client_config.default.access_token
  load_config_file       = false
  # The endpoint and CA come from module.cluster, which this same apply
  # creates, so they are unknown on a new env's first plan. alekc/kubectl
  # checks its connection when it is configured and fails ("kubectl
  # provider: configure failed"); lazy_load waits until a kubectl_manifest
  # needs the connection, as gavinbunney/kubectl always did.
  lazy_load = true
}
