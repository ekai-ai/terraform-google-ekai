#!/usr/bin/env bash
# cleanup-gcp-env.sh — clears the records of a Cloud DNS zone this install
# created (so the zone can be deleted), deletes the state bucket and local
# .terraform directories.
#
# Usage:  ./scripts/cleanup-gcp-env.sh <ENV> <PROJECT_ID>
#
# Run this BEFORE `terraform destroy` (for DNS) or AFTER (for bucket cleanup).
# Idempotent.
set -euo pipefail

# Non-interactive gcloud: a survey prompt or update check can otherwise hang
# the first gcloud command with no output.
export CLOUDSDK_CORE_DISABLE_PROMPTS=1
export CLOUDSDK_COMPONENT_MANAGER_DISABLE_UPDATE_CHECK=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ $# -lt 2 ]]; then
  echo "Usage: $0 <ENV> <PROJECT_ID>"
  echo "  ENV        — environment name (demo, dev, prod, …)"
  echo "  PROJECT_ID — GCP project ID (text, not numeric)"
  exit 1
fi

ENV="$1"
PROJECT_ID="$2"

# shellcheck source=lib/config.sh
source "${SCRIPT_DIR}/lib/config.sh"

# The zone and bucket are named after the settings' env, which can differ
# from the file name. Without usable settings: the ENV argument and the
# default bucket name.
ENV_PREFIX="${ENV}"
BUCKET_OVERRIDE=""
MANAGE_DNS_ZONE=""
CFG_RC=0
cfg_file_for "${ENV}" >/dev/null 2>&1 || CFG_RC=$?
if [[ ${CFG_RC} -ne 1 ]]; then
  if cfg_load "${ENV}"; then
    FOUND=$(cfg_get env)
    [[ -n "${FOUND}" ]] && ENV_PREFIX="${FOUND}"
    BUCKET_OVERRIDE=$(cfg_get state_bucket_name)
    MANAGE_DNS_ZONE=$(cfg_get manage_dns_zone)
  else
    echo "⚠ Using the ENV argument (${ENV}) and the default bucket name instead."
  fi
fi

ZONE_NAME="${ENV_PREFIX}-zone"

BUCKET="ekai-terraform-state-${ENV_PREFIX}-${PROJECT_ID}"
[[ -n "${BUCKET_OVERRIDE}" ]] && BUCKET="${BUCKET_OVERRIDE}"

echo "==> Environment : ${ENV}"
echo "==> Project     : ${PROJECT_ID}"
echo "==> DNS Zone    : ${ZONE_NAME}"
echo "==> State bucket: gs://${BUCKET}"
echo ""

echo "==> Step 1: Clearing DNS records from zone '${ZONE_NAME}'..."
# Only a zone this install created: with manage_dns_zone = false the zone is
# yours, and Terraform's destroy already removed the records it made there.
# Without settings, the zone's managed=terraform label tells.
ZONE_LABEL=""
ZONE_FOUND=false
if ZONE_LABEL=$(gcloud dns managed-zones describe "${ZONE_NAME}" \
     --project="${PROJECT_ID}" --format='value(labels.managed)' 2>/dev/null); then
  ZONE_FOUND=true
fi
if [[ "${ZONE_FOUND}" == "true" && ( "${MANAGE_DNS_ZONE}" == "false" || "${ZONE_LABEL}" != "terraform" ) ]]; then
  echo "==> Zone '${ZONE_NAME}' wasn't created by this install (manage_dns_zone = false, or no"
  echo "    managed=terraform label) -- leaving its records alone."
elif [[ "${ZONE_FOUND}" == "true" ]]; then
  # Delete all records except SOA and NS (auto-removed with the zone)
  DELETED=0
  while IFS=',' read -r name rtype _; do
    [[ -z "$name" ]] && continue
    echo "    Deleting: ${name} ${rtype}"
    gcloud dns record-sets delete "${name}" \
      --type="${rtype}" \
      --zone="${ZONE_NAME}" \
      --project="${PROJECT_ID}" \
      --quiet 2>/dev/null && DELETED=$((DELETED+1)) || true
  done < <(gcloud dns record-sets list \
              --zone="${ZONE_NAME}" \
              --project="${PROJECT_ID}" \
              --format="csv[no-heading](name,type,ttl)" \
           | grep -v ",SOA," | grep -v ",NS,")

  echo "==> Cleared ${DELETED} DNS record(s). Zone is ready to delete."
else
  echo "==> Zone '${ZONE_NAME}' not found — skipping."
fi
echo ""

echo "==> Step 2: Deleting GCS state bucket gs://${BUCKET}..."
if gcloud storage buckets describe "gs://${BUCKET}" \
     --project="${PROJECT_ID}" &>/dev/null; then
  # The bucket is versioned. `rm --recursive gs://bucket` (no wildcard)
  # deletes every version and the bucket itself; `gs://bucket/**` would leave
  # the noncurrent versions and `buckets delete` would fail.
  gcloud storage rm --recursive "gs://${BUCKET}" \
    --project="${PROJECT_ID}"
  echo "==> Bucket gs://${BUCKET} deleted."
else
  echo "==> Bucket gs://${BUCKET} not found — skipping."
fi
echo ""

echo "==> Step 3: Cleaning local .terraform directories..."
find "${REPO_ROOT}" -name ".terraform" -type d -exec rm -rf {} + 2>/dev/null || true
find "${REPO_ROOT}" -name "*.tfplan" -delete 2>/dev/null || true
echo "==> Local cleanup complete."
echo ""

echo "✅ GCP environment '${ENV}' fully cleaned."
echo "   Next apply: run init-state-backend.sh first to recreate the state bucket."
