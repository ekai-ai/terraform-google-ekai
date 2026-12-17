# Composes bootstrap, cluster and platform in one apply. cicd is a separate
# apply (./cicd/): the argocd provider needs the ArgoCD admin password that
# module.platform generates here, and its password can only come from values
# known before apply, so cicd reads it via terraform_remote_state.
#
# depends_on orders the modules explicitly: the kubernetes/helm/kubectl
# resources inside them don't reference upstream outputs, they rely on the
# provider configuration pointing at a live cluster.

locals {
  cluster_name = coalesce(var.cluster_name, "ekai-${var.env}-gke")

  # cert-manager runs for Let's Encrypt, unless the deprecated
  # enable_cert_manager = false says a TLS secret is provided by hand.
  cert_manager_enabled = var.tls.source == "letsencrypt" && var.enable_cert_manager != false
}

# tls.source = "file": warns, without failing the apply, when the
# certificate expires within 30 days -- nothing renews a file certificate.
# Here rather than in modules/tls_secret: a data source inside a module that
# depends_on others is only read during the apply, and this should show in
# the plan. Reads only the first certificate in the PEM, the server's.
data "tls_certificate" "file" {
  count   = var.tls.source == "file" && nonsensitive(try(trimspace(var.tls_certificate.certificate_pem), "") != "") ? 1 : 0
  content = var.tls_certificate.certificate_pem
}

check "tls_certificate_expiry" {
  assert {
    condition     = try(timecmp(data.tls_certificate.file[0].certificates[0].not_after, timeadd(plantimestamp(), "720h")) > 0, true)
    error_message = "The certificate in tls.cert_file expires within 30 days (not after ${try(data.tls_certificate.file[0].certificates[0].not_after, "unknown")}). Replace tls.cert_file and tls.key_file with the renewed certificate and apply again."
  }
}

module "bootstrap" {
  source = "./modules/bootstrap"

  project_id      = var.project_id
  region          = var.region
  env             = var.env
  vpc_name        = var.vpc_name
  subnet_cidr     = var.subnet_cidr
  pods_cidr       = var.pods_cidr
  services_cidr   = var.services_cidr
  dns_zone        = var.dns_zone
  manage_dns_zone = var.manage_dns_zone

  network                = var.network
  max_nodes              = var.max_nodes
  master_ipv4_cidr_block = var.master_ipv4_cidr_block
}

module "cluster" {
  source     = "./modules/cluster"
  depends_on = [module.bootstrap]

  project_id                 = var.project_id
  region                     = var.region
  env                        = var.env
  cluster_name               = local.cluster_name
  node_machine_type          = var.node_machine_type
  min_nodes                  = var.min_nodes
  max_nodes                  = var.max_nodes
  k8s_version                = var.k8s_version
  secrets_name               = var.secrets_name
  cicd_provider              = var.cicd_provider
  db_instance_tier           = var.db_instance_tier
  db_version                 = var.db_version
  enable_deletion_protection = var.enable_deletion_protection
  pipelines                  = var.pipelines
  cloudbuild_sa_email        = var.cloudbuild_sa_email
  master_ipv4_cidr_block     = var.master_ipv4_cidr_block
  enable_erd_filestore       = var.enable_erd_filestore
  enable_image_cache         = var.enable_image_cache
  image_cache_upstream_url   = var.image_cache_upstream_url

  vpc_name            = module.bootstrap.vpc_name
  subnet_name         = module.bootstrap.subnet_name
  pods_range_name     = module.bootstrap.pods_range_name
  services_range_name = module.bootstrap.services_range_name

  # The client's own VPC (network.network): null when bootstrap creates it.
  network_project_id = module.bootstrap.client_network ? module.bootstrap.network_project_id : null
  network_self_link  = module.bootstrap.network_self_link
  network_id         = module.bootstrap.client_network ? module.bootstrap.vpc_id : null
  psa_range_name     = module.bootstrap.psa_range_name
}

module "platform" {
  source     = "./modules/platform"
  depends_on = [module.cluster]

  project_id                   = var.project_id
  region                       = var.region
  env                          = var.env
  dns_zone                     = var.dns_zone
  argocd_namespace             = var.argocd_namespace
  argocd_admin_password_hashed = var.argocd_admin_password_hashed
  cicd_provider                = var.cicd_provider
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
  enable_cert_manager          = local.cert_manager_enabled
  cert_manager_sa_id           = var.cert_manager_sa_id
  enable_ecr_pull_auth         = var.enable_ecr_pull_auth
  ecr_credentials_secret_name  = var.ecr_credentials_secret_name
  aws_account_id               = var.aws_account_id
  aws_ecr_region               = var.aws_ecr_region
  ecr_namespace                = var.ecr_namespace
  acme_email                   = local.cert_manager_enabled ? var.acme_email : null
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
  vpc_name                     = module.bootstrap.vpc_name
  filestore_network_id         = module.bootstrap.client_network ? module.bootstrap.vpc_id : null
  psa_range_name               = module.bootstrap.psa_range_name

  cluster_name = module.cluster.cluster_name

  # The wildcard certificate (var.tls). Each source gets only its own
  # settings: secret IDs left in the settings after switching to another
  # source are ignored, not passed on.
  tls_source      = var.tls.source
  tls_certificate = var.tls.source == "file" ? var.tls_certificate : null
  tls_secret_manager = var.tls.source == "secret_manager" ? {
    secret         = var.tls.secret
    key_secret     = var.tls.key_secret
    secret_project = var.tls.secret_project
  } : {}
}
