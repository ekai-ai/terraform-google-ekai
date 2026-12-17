# shellcheck shell=bash
# The APIs Terraform needs. self-deploy.sh enables them; preflight.sh lists
# the ones that aren't enabled yet.
# shellcheck disable=SC2034  # used by the scripts that source this
GCP_REQUIRED_APIS=(
  compute.googleapis.com
  container.googleapis.com
  sqladmin.googleapis.com
  dns.googleapis.com
  secretmanager.googleapis.com
  servicenetworking.googleapis.com
  artifactregistry.googleapis.com
  iam.googleapis.com
  iamcredentials.googleapis.com
  cloudresourcemanager.googleapis.com
  # Creates the default Cloud Build SA, which modules/artifact_registry
  # always grants artifactregistry writer.
  cloudbuild.googleapis.com
  # Filestore CSI driver, for enable_erd_filestore.
  file.googleapis.com
)
