#!/usr/bin/env bash
# init-state-backend.sh — the GCS state bucket and both backend files
#
# Usage:  ./scripts/init-state-backend.sh <ENV> [PROJECT_ID]
#   PROJECT_ID — optional override; if omitted, read from the settings
#
# Creates (or verifies) the versioned state bucket, copies the settings (and a
# tls.source = "file" certificate) to gs://<bucket>/<env>/settings/, and
# writes env/backend-<ENV>.tfbackend (examples/self-deploy/root) and
# env/backend-<ENV>-cicd.tfbackend (examples/self-deploy/cicd). Idempotent.
set -euo pipefail

# Non-interactive gcloud: a survey prompt or update check can otherwise hang
# the first gcloud command with no output.
export CLOUDSDK_CORE_DISABLE_PROMPTS=1
export CLOUDSDK_COMPONENT_MANAGER_DISABLE_UPDATE_CHECK=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <ENV> [PROJECT_ID]"
  echo "  ENV        — environment name (dev, demo, prod, …)"
  echo "  PROJECT_ID — optional override; if omitted, read from env/<ENV>.tfvars(.json)"
  exit 1
fi
ENV="$1"
PROJECT_ID_OVERRIDE="${2:-}"

for bin in gcloud terraform jq; do
  command -v "$bin" >/dev/null 2>&1 || { echo "ERROR: '$bin' is required but not installed."; exit 1; }
done

# shellcheck source=lib/config.sh
source "${SCRIPT_DIR}/lib/config.sh"
cfg_load "${ENV}" || exit 1

if [[ -n "${PROJECT_ID_OVERRIDE}" ]]; then
  PROJECT_ID="${PROJECT_ID_OVERRIDE}"
  echo "==> project_id from argument: ${PROJECT_ID}"
else
  PROJECT_ID=$(cfg_get project_id)
  echo "==> project_id from settings: ${PROJECT_ID}"
fi

if [[ -z "${PROJECT_ID}" || "${PROJECT_ID}" == "REPLACE_ME" ]]; then
  echo "ERROR: project_id is empty or still a placeholder in ${CFG_FILE}"
  echo "       Pass the real project ID as a second argument: $0 ${ENV} <project-id>"
  exit 1
fi

REGION=$(cfg_get region)
if [[ -z "${REGION}" ]]; then
  echo "ERROR: could not extract 'region' from ${CFG_FILE}"
  exit 1
fi

# The settings' env, not the file name: cicd/main.tf's remote state lookup
# only knows var.env, and builds the bucket name and prefix from it.
ENV_PREFIX=$(cfg_get env)
if [[ -z "${ENV_PREFIX}" ]]; then
  ENV_PREFIX="${ENV}"
fi

# project_id is globally unique, so the default bucket name can't collide.
BUCKET_FROM_TFVARS=$(cfg_get state_bucket_name)
if [[ -n "${BUCKET_FROM_TFVARS}" ]]; then
  BUCKET="${BUCKET_FROM_TFVARS}"
  echo "==> State bucket from settings: ${BUCKET}"
else
  BUCKET="ekai-terraform-state-${ENV_PREFIX}-${PROJECT_ID}"
  echo "==> State bucket (default):   ${BUCKET}"
fi
echo "==> Project      : ${PROJECT_ID}"
echo "==> Region       : ${REGION}"

if gcloud storage buckets describe "gs://${BUCKET}" --project="${PROJECT_ID}" &>/dev/null; then
  echo "==> Bucket already exists — skipping creation."
else
  echo "==> Creating bucket..."
  gcloud storage buckets create "gs://${BUCKET}" \
    --project="${PROJECT_ID}" \
    --location="${REGION}" \
    --uniform-bucket-level-access \
    --public-access-prevention
fi

echo "==> Enabling versioning..."
gcloud storage buckets update "gs://${BUCKET}" \
  --versioning \
  --project="${PROJECT_ID}"

# It holds the settings copy and, with tls.source = "file", the private key.
echo "==> Enforcing uniform bucket-level access and public access prevention..."
gcloud storage buckets update "gs://${BUCKET}" \
  --uniform-bucket-level-access \
  --public-access-prevention \
  --project="${PROJECT_ID}"

# The copy is what self-deploy-destroy.sh restores env/ from if it's lost.
ENV_DIR="${REPO_ROOT}/env"
ROOT_BACKEND_FILE="${ENV_DIR}/backend-${ENV}.tfbackend"
CICD_BACKEND_FILE="${ENV_DIR}/backend-${ENV}-cicd.tfbackend"
echo "==> State prefix  : ${ENV_PREFIX}"
cfg_write_backend "${ENV}" "${BUCKET}" "${ENV_PREFIX}"
if ! cfg_backup "${BUCKET}"; then
  echo "ERROR: couldn't copy ${CFG_FILE} into gs://${BUCKET}."
  exit 1
fi
echo "==> Settings copied to gs://${BUCKET}/${ENV_PREFIX}/settings/."

echo ""
echo "Done. Backend files written to ${ROOT_BACKEND_FILE} and ${CICD_BACKEND_FILE}"
echo ""
echo "Apply, in order (the repo root and cicd/ are Terraform modules, not"
echo "applyable directly — examples/self-deploy/{root,cicd} are the actual"
echo "state-holding root configs that wrap them):"
echo "  cd examples/self-deploy/root"
echo "  terraform init -backend-config=../../../env/backend-${ENV}.tfbackend"
echo "  terraform apply -var-file=${CFG_FILE}"
echo "  cd ../cicd"
echo "  terraform init -backend-config=../../../env/backend-${ENV}-cicd.tfbackend"
echo "  terraform apply -var-file=${CFG_FILE}"
