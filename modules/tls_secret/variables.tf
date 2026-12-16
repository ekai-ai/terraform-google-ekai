variable "certificate_source" {
  description = "\"secret_manager\" or \"file\" -- the root variable tls.source (Let's Encrypt uses cert-manager in modules/platform instead)."
  type        = string

  validation {
    condition     = contains(["secret_manager", "file"], var.certificate_source)
    error_message = "certificate_source must be \"secret_manager\" or \"file\"."
  }
}

variable "tls_name" {
  description = "Name of the kubernetes.io/tls secret the ingresses use."
  type        = string
}

variable "namespace" {
  description = "Prefix of the namespace the source secret (and, for secret_manager, its ExternalSecret) lives in: <namespace>-sm or <namespace>-file, one per source so a switch between them can't collide. Reflector copies the secret out of it."
  type        = string
  default     = "ekai-tls"
}

variable "target_namespaces" {
  description = "Namespaces reflector copies the secret into."
  type        = list(string)
}

# --- file ---
variable "certificate_pem" {
  description = "file only: the certificate, followed by its intermediate certificate(s)."
  type        = string
  default     = null
  sensitive   = true
}

variable "private_key_pem" {
  description = "file only: the certificate's unencrypted private key."
  type        = string
  default     = null
  sensitive   = true
}

# --- secret_manager ---
variable "project_id" {
  description = "The cluster's project. Its existing ClusterSecretStore already reads secrets here."
  type        = string
  default     = null
}

variable "secret_project" {
  description = "secret_manager only: project holding the secrets. Defaults to project_id."
  type        = string
  default     = null
}

variable "secret" {
  description = "secret_manager only: ID of the secret holding the PEM certificate and its intermediates, and the private key unless key_secret is set."
  type        = string
  default     = null
}

variable "key_secret" {
  description = "secret_manager only: ID of a separate secret holding the PEM private key. Optional."
  type        = string
  default     = null
}

variable "eso_sa_email" {
  description = "secret_manager in another project only: ESO's Google service account, granted read on the secrets."
  type        = string
  default     = null
}

variable "region" {
  description = "secret_manager in another project only: the cluster's region (ClusterSecretStore Workload Identity)."
  type        = string
  default     = null
}

variable "cluster_name" {
  description = "secret_manager in another project only: the cluster's name (ClusterSecretStore Workload Identity)."
  type        = string
  default     = null
}

variable "cluster_secret_store_name" {
  description = "The existing ClusterSecretStore for project_id (modules/eso)."
  type        = string
  default     = "gcp-secrets-manager"
}

variable "cross_project_store_name" {
  description = "Name of the ClusterSecretStore created for a secret in another project."
  type        = string
  default     = "gcp-secrets-manager-tls"
}

variable "eso_namespace" {
  description = "Namespace ESO runs in (modules/eso)."
  type        = string
  default     = "external-secrets"
}

variable "eso_service_account_name" {
  description = "ESO's Kubernetes ServiceAccount, bound to its Google service account (modules/eso)."
  type        = string
  default     = "external-secrets"
}
