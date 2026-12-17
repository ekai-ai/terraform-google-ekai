output "namespace" {
  description = "Namespace holding the source TLS secret that reflector copies."
  value       = kubernetes_namespace_v1.tls.metadata[0].name
}

output "secret_store_name" {
  description = "secret_manager only: the ClusterSecretStore the ExternalSecret reads through. Null for file."
  value       = local.secret_manager ? local.store_name : null
}
