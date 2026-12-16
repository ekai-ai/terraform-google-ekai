# Self-service client template — "customer" stands in for a real customer
# name. Unlike an Ekai-internal environment, a self-service deployment isn't
# a tier — it's one client's own GCP project. Copy this file, rename it to
# the client's actual name, fill in the values below.
#
# The repo root and cicd/ are reusable Terraform modules (no backend block of
# their own) — this ONE tfvars file feeds the two ACTUAL state-holding root
# configs that wrap them, examples/self-deploy/root and
# examples/self-deploy/cicd (exactly like the original 4-layer design, where
# one tfvars file already served all 4 layers; each config simply ignores
# the tfvars keys it doesn't declare a variable for):
#   examples/self-deploy/root  — wraps the repo root (bootstrap + cluster +
#      platform, combined into one apply/state, down from 3 separate ones in
#      the original design)
#   examples/self-deploy/cicd  — wraps cicd/, kept as its own separate
#      apply/state, same as the original 04-cicd layer, because the ArgoCD
#      Terraform provider can only be configured from a value read from an
#      ALREADY-COMPLETED apply's state (a remote_state read), never from a
#      resource this SAME apply also creates — see cicd/main.tf's file
#      header for the full reasoning.
#
# So: 2 backend config files, 2 inits, 2 applies (in order — cicd depends on
# the root's state). Run scripts/init-state-backend.sh <name> to generate
# both, then:
#   cd examples/self-deploy/root
#   terraform init -backend-config=../../../env/backend-<name>.tfbackend
#   terraform apply -var-file=../../../env/<name>.tfvars
#   cd ../cicd
#   terraform init -backend-config=../../../env/backend-<name>-cicd.tfbackend
#   terraform apply -var-file=../../../env/<name>.tfvars
# (scripts/self-deploy.sh does all of this for you, in order — including the
# ArgoCD port-forward the cicd apply needs, see cicd/providers.tf.)

# ─── GCP Identity ─────────────────────────────────────────────────────────────
project_id = "REPLACE_ME" # a real GCP project the deployer identity has access to
region     = "us-east1"
env        = "customer"

# ─── bootstrap submodule (Cloud DNS zone + VPC) ───────────────────────────────
dns_zone        = "REPLACE_ME" # a real domain you control, e.g. "customer.com" -- see "DNS delegation" in README.md. Left as a lookalike example here before, which is easy to miss and apply fine, then hang forever on cert issuance since you don't control it.
manage_dns_zone = true

# vpc_name intentionally left unset -- defaults to "<env>-vpc", so it always
# matches env without needing to be kept in sync by hand.
subnet_cidr   = "10.20.0.0/20" # primary subnet
pods_cidr     = "10.28.0.0/16" # secondary range for GKE pods
services_cidr = "10.29.0.0/20" # secondary range for GKE services (ClusterIP)

# Using a VPC you already have (or a Shared VPC) instead? Remove the three
# CIDRs above and set network = { ... } -- see "Network" in README.md.

# state_bucket_name intentionally left unset -- scripts/init-state-backend.sh
# defaults to ekai-terraform-state-<env>-<project_id>, which is globally
# unique on its own (project_id already is) without you needing to pick a
# name yourself. Only set state_bucket_name below if you want a different one.

# ─── cluster submodule (GKE + Cloud SQL) ──────────────────────────────────────
# cluster_name intentionally left unset -- defaults to "ekai-<env>-gke", so a
# different env name doesn't require also updating this to match.

# GKE has native node-pool autoscaling (unlike EKS) -- no separate Cluster
# Autoscaler to install. min_nodes/max_nodes are PER ZONE, not total -- this
# is a regional cluster, which spreads across 3 zones by default, so actual
# node counts are 3x these values. 1/2 below means 3-6 nodes total
# (24-48 vCPU on e2-standard-8) -- sized to fit a fresh GCP project's
# default regional CPU quota (commonly 24). Raise once your quota is raised.
node_machine_type = "e2-standard-8"
min_nodes         = 1
max_nodes         = 2

# enable_deletion_protection intentionally left unset -- defaults to false,
# so `terraform destroy` always works. Set true only once this environment
# is stable and long-lived, and set it back to false before intentionally
# destroying it -- GKE and Cloud SQL both refuse to be destroyed while true.
# enable_deletion_protection = true

# secrets_name intentionally omitted -- cicd_provider = "none" generates
# backend DB credentials directly instead of requiring a pre-existing
# Secret Manager secret.

# ─── In-cluster Redis + Neo4j -- the ekai-saas chart's ERD/KEDA needs both ─────
# No file storage backend is provisioned for self-service (MinIO removed, no
# native GCS storage code path in the app) -- file uploads won't work until
# one is wired up. Pointing the app at a real AWS S3 bucket is only half
# supported so far: EKAI_BUCKET/AWS_REGION can be set via
# secret_value_overrides, but AWS_REGION is otherwise hardcoded to us-east-1
# and there is no EKAI_BUCKET placeholder.
enable_redis_stack = true
enable_neo4j       = true

# ─── platform submodule ────────────────────────────────────────────────────────
argocd_namespace = "argocd"
# argocd_ingress_host intentionally left unset -- defaults to "argocd.<dns_zone>"
# argocd_admin_password_hashed intentionally omitted -- cicd_provider = "none"
# generates its own ArgoCD admin password + hash directly (platform submodule).
acme_email      = "REPLACE_ME" # required for Let's Encrypt (the default) -- a real address; Let's Encrypt sends certificate expiry notices here
tls_secret_name = "ekai-wildcard-tls"

# Your own certificate instead of Let's Encrypt -- see "TLS certificate" in
# README.md. It must cover *.<dns_zone> (or every hostname: portal, backend,
# erd, argocd). acme_email isn't needed then.
#   From GCP Secret Manager (one secret: certificate, intermediates, key):
# tls = {
#   source = "secret_manager"
#   secret = "ekai-wildcard-tls"
#   # key_secret     = "ekai-wildcard-tls-key" # key in a secret of its own
#   # secret_project = "my-certs-project"      # secrets in another project
# }
#   From PEM files (paths relative to the repo root):
# tls = {
#   source    = "file"
#   cert_file = "env/customer.crt" # certificate, then intermediate(s)
#   key_file  = "env/customer.key" # unencrypted private key
# }

# ─── cicd/ (separate apply) — self-service mode ────────────────────────────────
# cicd_provider = "none" is the entire point of this file: no Cloud Build, no
# GitHub Actions -- ArgoCD pulls the ekai-saas Helm chart directly. None of
# pipelines/cd_branch/github_org apply here.
cicd_provider = "none"

ekai_namespace = "ekai-saas"

# Real, public, no-login images -- a real client would point this at
# wherever Ekai publishes release images.
existing_image_registry_base_url = "public.ecr.aws/s7m9t1b0"
image_tag                        = "latest"

# Chart Terraform installs via ArgoCD -- "*" tracks latest automatically.
# OCI registry, not the deployment-files repo's GitHub Pages: that repo is
# private, unreachable by ArgoCD running with no GitHub credentials in a
# customer's own cluster.
helm_chart_repo_url = "public.ecr.aws/s7m9t1b0/ekai-helm"
helm_chart_version  = "*"

# enable_erd_filestore intentionally left unset -- defaults to true. ERD's
# workspace is shared by 4 pods (erd/erd-worker/documentWorker/
# profileWorker), so it is a ReadWriteMany Filestore volume. Each install
# pays for one 1 TiB Basic HDD instance. The instance outlives
# `terraform destroy`: delete it by hand afterwards.
#
# Set enable_erd_filestore = false only to use a ReadWriteOnce PVC
# (erd_storage_class) instead. That PVC attaches to one node at a time, so
# a rollout that spreads the 4 pods across nodes can deadlock with
# Multi-Attach errors.

# dns_zone_name intentionally left unset -- defaults to "<env>-zone" (created
# by the bootstrap submodule), so a different env name doesn't require also
# updating this to match.
