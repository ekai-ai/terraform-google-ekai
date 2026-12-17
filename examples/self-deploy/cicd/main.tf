# The applied root config for the cicd module, run after
# examples/self-deploy/root: ../../../cicd reads that apply's outputs through
# its own terraform_remote_state, so only settings are passed here.
# required_providers repeats ../../../cicd/providers.tf's versions, as in
# ../root/main.tf.

terraform {
  required_version = ">= 1.9"

  # Partial config: terraform init -backend-config=../../../env/backend-<env>-cicd.tfbackend,
  # written by scripts/init-state-backend.sh.
  backend "gcs" {}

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

module "cicd" {
  source = "../../../cicd"

  project_id                       = var.project_id
  region                           = var.region
  env                              = var.env
  state_bucket_name                = var.state_bucket_name
  secrets_name                     = var.secrets_name
  dns_zone                         = var.dns_zone
  existing_image_registry_base_url = var.existing_image_registry_base_url
  helm_chart_repo_url              = var.helm_chart_repo_url
  helm_chart_version               = var.helm_chart_version
  image_tag                        = var.image_tag
  erd_storage_class                = var.erd_storage_class
  ingress_class_name               = var.ingress_class_name
  tls_secret_name                  = var.tls_secret_name
  secret_value_overrides           = var.secret_value_overrides
  pipelines                        = var.pipelines
  cd_branch                        = var.cd_branch
  manifest_folder                  = var.manifest_folder
  github_org                       = var.github_org
  ekai_namespace                   = var.ekai_namespace
  dns_zone_name                    = var.dns_zone_name
  cicd_provider                    = var.cicd_provider
}
