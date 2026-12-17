variable "namespace" {
  description = "Kubernetes namespace where Neo4j is installed."
  type        = string
  default     = "neo4j"
}

variable "chart_version" {
  description = "neo4j Helm chart version."
  type        = string
  default     = "5.26.0"
}

variable "neo4j_password" {
  description = "Password for the neo4j user, generated when left empty."
  type        = string
  default     = ""
  sensitive   = true
}

variable "storage_size" {
  description = "Size of the Neo4j data volume."
  type        = string
  default     = "20Gi"
}

variable "storage_class" {
  description = "StorageClass for the Neo4j data volume. null uses GKE's default StorageClass (standard-rwo). A PVC's class can't change after it's created, so don't set this on an install that already has one."
  type        = string
  default     = null
}

variable "memory_request" {
  description = "Memory request for the Neo4j pod."
  type        = string
  default     = "2Gi"
}

variable "memory_limit" {
  description = "Memory limit for the Neo4j pod."
  type        = string
  default     = "4Gi"
}

variable "cpu_request" {
  description = "CPU request for the Neo4j pod."
  type        = string
  default     = "500m"
}

variable "cpu_limit" {
  description = "CPU limit for the Neo4j pod."
  type        = string
  default     = "2"
}
