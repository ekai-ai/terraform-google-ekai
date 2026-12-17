# The applied root config for the repo root module ("infra": bootstrap +
# cluster + platform), which has no backend of its own. required_providers
# repeats ../../../providers.tf's versions: the true root is what decides what
# `terraform init` installs and locks.

terraform {
  required_version = ">= 1.9"

  # Partial config: terraform init -backend-config=../../../env/backend-<env>.tfbackend,
  # written by scripts/init-state-backend.sh, which also creates the bucket.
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

# tls.source = "file": the settings file names the certificate and key files,
# relative to the repo root (where env/ is) unless absolute -- not to this
# directory, which is where Terraform runs. A missing file becomes null here
# and fails the plan in modules/tls_secret instead of here, so a destroy still
# works after the files are gone.
locals {
  tls_files = var.tls.source == "file" ? {
    for k, p in { certificate_pem = var.tls.cert_file, private_key_pem = var.tls.key_file } :
    k => startswith(pathexpand(p), "/") ? pathexpand(p) : "${path.module}/../../../${p}"
  } : {}
}

module "infra" {
  source = "../../.."

  project_id                   = var.project_id
  region                       = var.region
  env                          = var.env
  secrets_name                 = var.secrets_name
  cicd_provider                = var.cicd_provider
  vpc_name                     = var.vpc_name
  subnet_cidr                  = var.subnet_cidr
  pods_cidr                    = var.pods_cidr
  services_cidr                = var.services_cidr
  dns_zone                     = var.dns_zone
  manage_dns_zone              = var.manage_dns_zone
  network                      = var.network
  cluster_name                 = var.cluster_name
  node_machine_type            = var.node_machine_type
  min_nodes                    = var.min_nodes
  max_nodes                    = var.max_nodes
  k8s_version                  = var.k8s_version
  db_instance_tier             = var.db_instance_tier
  db_version                   = var.db_version
  enable_image_cache           = var.enable_image_cache
  image_cache_upstream_url     = var.image_cache_upstream_url
  enable_deletion_protection   = var.enable_deletion_protection
  pipelines                    = var.pipelines
  cloudbuild_sa_email          = var.cloudbuild_sa_email
  master_ipv4_cidr_block       = var.master_ipv4_cidr_block
  argocd_namespace             = var.argocd_namespace
  argocd_admin_password_hashed = var.argocd_admin_password_hashed
  argocd_ingress_host          = var.argocd_ingress_host
  tls_secret_name              = var.tls_secret_name
  nginx_ingress_chart_version  = var.nginx_ingress_chart_version
  eso_chart_version            = var.eso_chart_version
  argocd_chart_version         = var.argocd_chart_version
  keda_chart_version           = var.keda_chart_version
  reloader_chart_version       = var.reloader_chart_version
  cert_manager_chart_version   = var.cert_manager_chart_version
  reflector_chart_version      = var.reflector_chart_version
  image_updater_chart_version  = var.image_updater_chart_version
  enable_cert_manager          = var.enable_cert_manager
  cert_manager_sa_id           = var.cert_manager_sa_id
  enable_ecr_pull_auth         = var.enable_ecr_pull_auth
  ecr_credentials_secret_name  = var.ecr_credentials_secret_name
  aws_account_id               = var.aws_account_id
  aws_ecr_region               = var.aws_ecr_region
  ecr_namespace                = var.ecr_namespace
  acme_email                   = var.acme_email
  enable_neo4j                 = var.enable_neo4j
  enable_redis_stack           = var.enable_redis_stack
  redis_namespace              = var.redis_namespace
  redis_storage_size           = var.redis_storage_size
  redis_storage_class          = var.redis_storage_class
  neo4j_namespace              = var.neo4j_namespace
  neo4j_storage_size           = var.neo4j_storage_size
  neo4j_storage_class          = var.neo4j_storage_class
  neo4j_memory_request         = var.neo4j_memory_request
  neo4j_memory_limit           = var.neo4j_memory_limit
  enable_erd_filestore         = var.enable_erd_filestore

  tls = {
    source         = var.tls.source
    secret         = var.tls.secret
    key_secret     = var.tls.key_secret
    secret_project = var.tls.secret_project
  }
  tls_certificate = var.tls.source == "file" ? {
    certificate_pem = try(file(local.tls_files.certificate_pem), null)
    private_key_pem = try(file(local.tls_files.private_key_pem), null)
  } : null
}
