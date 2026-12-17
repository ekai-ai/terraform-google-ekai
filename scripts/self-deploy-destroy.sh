#!/usr/bin/env bash
# self-deploy-destroy.sh — tear down what self-deploy.sh created
#
# Usage:  ./scripts/self-deploy-destroy.sh <ENV>
#
# Destroys in reverse order:
#   1. examples/self-deploy/cicd first: its providers need the cluster and
#      ArgoCD still running.
#   2. examples/self-deploy/root, retried once (Cloud SQL/VPC peering
#      teardown isn't always clean first time), then the grants self-deploy.sh
#      made outside the project.
#   3. optional: the GCS state bucket and DNS records (cleanup-gcp-env.sh).
#   4. optional: the deployer Service Account and its key.
#
# Each destructive stage asks first. Safe to re-run if it fails partway.
#
# Requires: gcloud, kubectl, terraform, jq, curl.
set -euo pipefail

# Non-interactive gcloud: a survey prompt or update check can otherwise hang
# the first gcloud command with no output.
export CLOUDSDK_CORE_DISABLE_PROMPTS=1
export CLOUDSDK_COMPONENT_MANAGER_DISABLE_UPDATE_CHECK=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <ENV>"
  exit 1
fi
ENV="$1"

for bin in gcloud kubectl terraform jq curl; do
  command -v "$bin" >/dev/null 2>&1 || { echo "ERROR: '$bin' is required but not installed."; exit 1; }
done

# shellcheck source=lib/config.sh
source "${SCRIPT_DIR}/lib/config.sh"
# shellcheck source=lib/network.sh
source "${SCRIPT_DIR}/lib/network.sh"

# Restore only when there are no settings at all, in either format (exit 1;
# exit 2 means both exist, which cfg_load reports below).
CFG_RC=0
cfg_file_for "${ENV}" >/dev/null 2>&1 || CFG_RC=$?
if [[ ${CFG_RC} -eq 1 ]]; then
  echo "==> No settings for ${ENV} in env/ -- restoring the copy kept in its state bucket."
  read -rp "GCP project ID this env was deployed into: " RESTORE_PROJECT_ID </dev/tty
  if [[ -z "${RESTORE_PROJECT_ID}" ]]; then
    echo "ERROR: the project ID is needed to find the state bucket."
    exit 1
  fi
  if RESTORE_BUCKET=$(cfg_find_bucket "${ENV}" "${RESTORE_PROJECT_ID}"); then
    echo "==> State bucket: gs://${RESTORE_BUCKET}"
  else
    echo "Couldn't tell which state bucket is this env's. It's state_bucket_name if the"
    echo "settings set it, else ekai-terraform-state-<the settings' env>-${RESTORE_PROJECT_ID}."
    read -rp "State bucket: " RESTORE_BUCKET </dev/tty
    [[ -n "${RESTORE_BUCKET}" ]] || { echo "ERROR: the state bucket is needed to restore the settings."; exit 1; }
  fi
  cfg_restore "${ENV}" "${RESTORE_BUCKET}" || exit 1
  echo "✓ Restored $(basename "${CFG_FILE}") and the backend files."
  echo
fi

cfg_load "${ENV}" || exit 1
PROJECT_ID=$(cfg_get project_id)
REGION=$(cfg_get region)
[[ -z "${PROJECT_ID}" || -z "${REGION}" ]] && { echo "ERROR: could not read project_id/region from ${CFG_FILE}"; exit 1; }
net_load

echo "════════════════════════════════════════════════════════════════"
echo " Ekai GCP self-deploy DESTROY — environment: ${ENV} (project: ${PROJECT_ID})"
echo "════════════════════════════════════════════════════════════════"
echo
echo "This will permanently destroy the VPC, GKE cluster, Cloud SQL database,"
echo "ArgoCD, and DNS zone for '${ENV}'. This cannot be undone."
echo
read -rp "Type the environment name (${ENV}) to confirm: " CONFIRM_ENV </dev/tty
if [[ "${CONFIRM_ENV}" != "${ENV}" ]]; then
  echo "Did not match — aborted. Nothing was touched."
  exit 1
fi

# Reuse self-deploy.sh's key if present, else mint one. GKE grants kubectl
# access to any principal with roles/container.admin, so any key of the
# deployer SA works.
SA_NAME="ekai-terraform-${ENV}"
SA_EMAIL="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
OUT_DIR="${REPO_ROOT}/.self-deploy"
KEY_FILE="${OUT_DIR}/${ENV}-deployer-key.json"

# IAM is eventually consistent: right after self-deploy.sh created the SA,
# describe can still say "not found".
SA_FOUND=false
for _ in $(seq 1 20); do
  if gcloud iam service-accounts describe "${SA_EMAIL}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
    SA_FOUND=true
    break
  fi
  sleep 3
done

if [[ "${SA_FOUND}" != "true" ]]; then
  echo "ERROR: deployer service account ${SA_EMAIL} not found — was self-deploy.sh run for this env?"
  exit 1
fi

if [[ ! -f "${KEY_FILE}" ]]; then
  echo "==> No local key file at ${KEY_FILE} — creating a fresh one."
  mkdir -p "${OUT_DIR}"
  gcloud iam service-accounts keys create "${KEY_FILE}" --iam-account="${SA_EMAIL}"
  chmod 600 "${KEY_FILE}"
fi

ORIGINAL_ACCOUNT=$(gcloud config get-value account 2>/dev/null)

# Armed before the identity switch: activate-service-account persists across
# gcloud invocations, so a failure in between would leave gcloud stuck on the
# deployer SA for every later command.
PF_PID=""
cleanup_all() {
  [[ -n "${PF_PID}" ]] && kill "${PF_PID}" >/dev/null 2>&1
  if [[ -n "${ORIGINAL_ACCOUNT}" ]]; then
    gcloud config set account "${ORIGINAL_ACCOUNT}" >/dev/null 2>&1
  fi
  true
}
trap cleanup_all EXIT

export GOOGLE_APPLICATION_CREDENTIALS="${KEY_FILE}"
echo "==> Activating deployer identity..."
gcloud auth activate-service-account "${SA_EMAIL}" --key-file="${KEY_FILE}"
gcloud config set project "${PROJECT_ID}" >/dev/null

echo
echo "════════ terraform destroy (cicd) ════════"
echo "==> Fetching cluster credentials for port-forward..."
# From the root state: cluster_name is optional in the settings. A re-run
# after the root destroy has no outputs left, so fall back to how main.tf
# names it. -json, not -raw: on an empty state Terraform 1.9's -raw prints a
# warning to stdout and exits 0, and on a state without this output it exits 1.
terraform -chdir="${REPO_ROOT}/examples/self-deploy/root" init -input=false -reconfigure -backend-config="../../../env/backend-${ENV}.tfbackend" 1>/dev/null
CLUSTER_NAME=$(terraform -chdir="${REPO_ROOT}/examples/self-deploy/root" output -json 2>/dev/null | jq -r '.cluster_name.value // empty' 2>/dev/null || true)
if [[ -z "${CLUSTER_NAME}" ]]; then
  CLUSTER_NAME=$(cfg_get cluster_name)
  CLUSTER_NAME="${CLUSTER_NAME:-ekai-$(cfg_get env)-gke}"
fi
if gcloud container clusters get-credentials "${CLUSTER_NAME}" --region "${REGION}" --project "${PROJECT_ID}" 2>/dev/null; then
  kubectl port-forward svc/argocd-server -n argocd 8080:80 >/dev/null 2>&1 &
  PF_PID=$!

  echo "==> Waiting for ArgoCD port-forward to be ready..."
  for _ in $(seq 1 20); do
    curl -sf http://localhost:8080/healthz >/dev/null 2>&1 && { echo "✓ ArgoCD reachable."; break; }
    sleep 3
  done
else
  echo "==> Cluster not reachable (already gone?) — proceeding without port-forward."
fi

cd "${REPO_ROOT}/examples/self-deploy/cicd"
terraform init -upgrade -reconfigure -backend-config="../../../env/backend-${ENV}-cicd.tfbackend" 1>/dev/null
# Older state names gavinbunney/kubectl. Skipped on empty state: state
# subcommands exit 1 there, which set -e would turn into an exit.
if [[ -n "$(terraform state list 2>/dev/null)" ]]; then
  terraform state replace-provider -auto-approve \
    registry.terraform.io/gavinbunney/kubectl registry.terraform.io/alekc/kubectl >/dev/null
fi
terraform destroy -auto-approve -compact-warnings -var-file="${CFG_FILE}"

if [[ -n "${PF_PID}" ]]; then
  kill "${PF_PID}" >/dev/null 2>&1 || true
  PF_PID=""
fi

echo
echo "✓ cicd destroyed for env=${ENV}."

echo
echo "════════ terraform destroy (bootstrap + cluster + platform) ════════"
cd "${REPO_ROOT}/examples/self-deploy/root"
terraform init -upgrade -reconfigure -backend-config="../../../env/backend-${ENV}.tfbackend" 1>/dev/null
if [[ -n "$(terraform state list 2>/dev/null)" ]]; then
  terraform state replace-provider -auto-approve \
    registry.terraform.io/gavinbunney/kubectl registry.terraform.io/alekc/kubectl >/dev/null
fi
if ! terraform destroy -auto-approve -compact-warnings -var-file="${CFG_FILE}"; then
  echo "First destroy attempt failed — waiting 60s then retrying once..."
  sleep 60
  terraform refresh -compact-warnings -var-file="${CFG_FILE}" 2>/dev/null || true
  terraform destroy -auto-approve -compact-warnings -var-file="${CFG_FILE}"
fi

echo
echo "✓ Terraform infrastructure destroyed for env=${ENV}."

# tls.source = "secret_manager" in another project: the destroy above removed
# ESO's read access to the certificate's secret(s). self-deploy.sh also gave
# the deployer secretmanager.admin on them, so it can remove that itself.
if [[ "$(cfg_get tls.source)" == "secret_manager" ]]; then
  TLS_SECRET_PROJECT=$(cfg_get tls.secret_project)
  if [[ -n "${TLS_SECRET_PROJECT}" && "${TLS_SECRET_PROJECT}" != "${PROJECT_ID}" ]]; then
    for TLS_SECRET_ID in "$(cfg_get tls.secret)" "$(cfg_get tls.key_secret)"; do
      [[ -n "${TLS_SECRET_ID}" ]] || continue
      if gcloud secrets remove-iam-policy-binding "${TLS_SECRET_ID}" --project="${TLS_SECRET_PROJECT}" \
        --member="serviceAccount:${SA_EMAIL}" --role=roles/secretmanager.admin --condition=None --quiet >/dev/null 2>&1; then
        echo "  Removed ${SA_EMAIL}'s access to secret ${TLS_SECRET_ID} in ${TLS_SECRET_PROJECT}."
      else
        echo "⚠ Couldn't remove ${SA_EMAIL}'s access to secret ${TLS_SECRET_ID} in ${TLS_SECRET_PROJECT} (already gone?). To check:"
        echo "    gcloud secrets get-iam-policy ${TLS_SECRET_ID} --project=${TLS_SECRET_PROJECT}"
      fi
    done
  fi
fi

# Shared VPC: the service agents' grants are never revoked here (see
# net_agent_grants_report). The deployer SA's subnet grant goes with the SA
# below.
NET_GRANTS_FILE="${OUT_DIR}/${ENV}-network-grants"
if [[ "${NET_SHARED}" == "true" ]]; then
  echo
  if [[ -s "${NET_GRANTS_FILE}" ]]; then
    NET_AGENT_GRANTS=$(sort -u "${NET_GRANTS_FILE}")
  else
    echo "==> No record of which Shared VPC grants self-deploy.sh made (${NET_GRANTS_FILE}); some may predate it."
    NET_AGENT_GRANTS=$(net_grants "${SA_EMAIL}" "$(gcloud projects describe "${PROJECT_ID}" --format='value(projectNumber)' 2>/dev/null || echo '<project_number>')")
  fi
  { grep -vF "serviceAccount:${SA_EMAIL} " <<<"${NET_AGENT_GRANTS}" || true; } | net_agent_grants_report "${PROJECT_ID}" "${CLUSTER_NAME}"
fi

echo
read -rp "Also delete the GCS state bucket and DNS records? [y/N] " CLEAN_GCP </dev/tty
if [[ "${CLEAN_GCP}" =~ ^[Yy]$ ]]; then
  "${SCRIPT_DIR}/cleanup-gcp-env.sh" "${ENV}" "${PROJECT_ID}"
else
  echo "Skipped — the env name (${ENV}) is not reusable until this is run, since the state bucket still exists."
fi

# Deleting an SA leaves its project IAM bindings behind, so they're removed
# first (the roles self-deploy.sh grants).
echo
read -rp "Also delete the deployer service account ${SA_EMAIL} and its key? [y/N] " CLEAN_SA </dev/tty
if [[ "${CLEAN_SA}" =~ ^[Yy]$ ]]; then
  PROJECT_ROLES=(
    roles/compute.networkAdmin
    roles/servicenetworking.networksAdmin
    roles/container.admin
    roles/cloudsql.admin
    roles/dns.admin
    roles/secretmanager.admin
    roles/artifactregistry.admin
    roles/iam.serviceAccountAdmin
    roles/iam.serviceAccountUser
    roles/resourcemanager.projectIamAdmin
  )
  for ROLE in "${PROJECT_ROLES[@]}"; do
    gcloud projects remove-iam-policy-binding "${PROJECT_ID}" \
      --member="serviceAccount:${SA_EMAIL}" \
      --role="${ROLE}" \
      --condition=None \
      --quiet >/dev/null 2>&1 || true
  done
  if [[ -n "${NET_NAME}" ]]; then
    read -ra REVOKE_CMD <<<"$(net_grant_cmd remove subnet "serviceAccount:${SA_EMAIL}" roles/compute.networkUser)"
    "${REVOKE_CMD[@]}" --account="${ORIGINAL_ACCOUNT}" --quiet >/dev/null 2>&1 \
      || echo "  ⚠ Couldn't remove ${SA_EMAIL}'s access to subnet ${NET_SUBNET}; a network admin can: ${REVOKE_CMD[*]}"
    rm -f "${NET_GRANTS_FILE}"
  fi
  # A deleted SA's name stays reserved for ~30 days; the unique ID lets it be
  # undeleted instead.
  SA_UNIQUE_ID="$(gcloud iam service-accounts describe "${SA_EMAIL}" --project="${PROJECT_ID}" --format='value(uniqueId)' 2>/dev/null || true)"
  gcloud iam service-accounts delete "${SA_EMAIL}" --project="${PROJECT_ID}" --quiet
  rm -f "${KEY_FILE}"
  echo "  Removed ${SA_EMAIL}'s project IAM roles, deleted the service account, and removed the local key file."
  if [[ -n "${SA_UNIQUE_ID}" ]]; then
    echo "  Note: GCP keeps this SA's name reserved for ~30 days. If you redeploy"
    echo "  this env before then, undelete it instead of waiting:"
    echo "    gcloud iam service-accounts undelete ${SA_UNIQUE_ID} --project=${PROJECT_ID}"
  fi
else
  echo "Skipped."
fi

echo
echo "✓ Done."
