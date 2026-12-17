# End-state values for whoever applies this, plus the values ./cicd/ reads
# through terraform_remote_state "combined". portal_url and the other app
# outputs are in ./cicd/outputs.tf: the app is deployed by that apply.

output "argocd_url" {
  description = "ArgoCD's public URL."
  value       = "https://${module.platform.argocd_ingress_host}"
}

output "argocd_admin_username" {
  description = "ArgoCD admin username — always literally \"admin\"."
  value       = "admin"
}

output "tls_secret_name" {
  description = "Name of the wildcard TLS Secret the reflector mirrors into argocd/ekai-saas/minio/ingress-nginx. scripts/self-deploy.sh uses this to confirm the reflected copy actually landed and that the ArgoCD Ingress's TLS secretName wasn't drifted away from it."
  value       = var.tls_secret_name
}

output "tls_source" {
  description = "Where the wildcard certificate comes from: letsencrypt, secret_manager or file (the tls.source setting)."
  value       = var.tls.source
}

output "tls_source_namespace" {
  description = "Namespace of the TLS secret reflector copies into argocd, ekai-saas and ingress-nginx (cert-manager's, ekai-tls-sm or ekai-tls-file). Empty with enable_cert_manager = false and Let's Encrypt, where the secret is provided by hand."
  value       = module.platform.tls_source_namespace
}

output "argocd_namespace" {
  description = "Namespace ArgoCD is installed into."
  value       = var.argocd_namespace
}

output "argocd_admin_password" {
  description = "ArgoCD admin plaintext password (cicd_provider = \"none\" only — self-service generates this directly; non-self-service envs get it from their master Secret Manager secret instead, not exposed here)."
  value       = module.platform.argocd_admin_password_plaintext
  sensitive   = true
}

output "dns_zone_name" {
  description = "Cloud DNS managed zone resource name actually in use (whichever the bootstrap submodule created or was pointed at)."
  value       = module.bootstrap.dns_zone_name
}

output "dns_zone_dns_name" {
  description = "DNS name of the managed zone (e.g. dev.example.com.)."
  value       = module.bootstrap.dns_zone_dns_name
}

output "name_servers" {
  description = "Cloud DNS nameservers for this zone -- delegate dns_zone to these at your domain registrar."
  value       = module.bootstrap.name_servers
}

output "vpc_name" {
  description = "Name of the VPC network."
  value       = module.bootstrap.vpc_name
}

output "vpc_id" {
  description = "Self-link of the VPC network."
  value       = module.bootstrap.vpc_id
}

output "cluster_name" {
  description = "Name of the GKE cluster — use with: gcloud container clusters get-credentials <this> --region <region> --project <project_id>"
  value       = module.cluster.cluster_name
}

output "nginx_ingress_ip" {
  description = "External IP of the nginx ingress LoadBalancer. Delegate DNS for dns_zone to this zone's name servers, and point any externally-managed records (e.g. a parent-zone NS delegation) at it before relying on cert-manager's DNS-01 challenge to succeed."
  value       = module.platform.nginx_ingress_ip
}

output "region" {
  description = "GCP region this was deployed into."
  value       = var.region
}

output "artifact_registry_url" {
  description = "Artifact Registry base URL: REGION-docker.pkg.dev/PROJECT. Read by ./cicd/'s Cloud Build/GitHub Actions module inputs and its Artifact Registry image map output."
  value       = module.cluster.artifact_registry_url
}

output "image_cache_registry_url" {
  description = "Image cache base URL (REGION-docker.pkg.dev/PROJECT/REPO), or \"\" when off. Read by ./cicd/ to point the chart's imageRegistry at the cache."
  value       = module.cluster.image_cache_registry_url
}

output "backend_db_username" {
  description = "Backend Cloud SQL DB username (cicd_provider = \"none\" only). Read by ./cicd/ to build DATABASE_URL."
  value       = module.cluster.backend_db_username
  sensitive   = true
}

output "backend_db_password" {
  description = "Backend Cloud SQL DB password (cicd_provider = \"none\" only). Read by ./cicd/ to build DATABASE_URL."
  value       = module.cluster.backend_db_password
  sensitive   = true
}

output "backend_db_name" {
  description = "Backend Cloud SQL DB name (cicd_provider = \"none\" only). Read by ./cicd/ to build DATABASE_URL."
  value       = module.cluster.backend_db_name
}

output "cloud_sql_ip" {
  description = "Private IP address of the Cloud SQL instance. Read by ./cicd/ to build DATABASE_URL."
  value       = module.cluster.cloud_sql_ip
  sensitive   = true
}

output "argocd_admin_password_plaintext" {
  description = "Plaintext ArgoCD admin password (self-service only). Read by ./cicd/main.tf (app secret's ARGOCD_PASSWORD key) AND by ./cicd/providers.tf's argocd provider config — this is the value that made a same-apply provider \"argocd\" configuration unsafe, which is exactly why cicd is a separate apply reading it via remote_state instead."
  value       = module.platform.argocd_admin_password_plaintext
  sensitive   = true
}

output "redis_credentials" {
  description = "Redis connection details (empty map when enable_redis_stack = false). Read by ./cicd/ to merge REDIS_* into the app secret."
  value       = module.platform.redis_credentials
  sensitive   = true
}

output "neo4j_credentials" {
  description = "Neo4j connection details (empty map when enable_neo4j = false). Read by ./cicd/ to merge NEO4J_* into the app secret."
  value       = module.platform.neo4j_credentials
  sensitive   = true
}

output "cluster_secret_store_name" {
  description = "ClusterSecretStore name. Read by ./cicd/'s ExternalSecret resource."
  value       = module.platform.cluster_secret_store_name
}


output "erd_filestore_storage_class" {
  description = "Filestore StorageClass for ERD's workspace (empty when enable_erd_filestore = false). Read by ./cicd/."
  value       = module.platform.erd_filestore_storage_class
}
