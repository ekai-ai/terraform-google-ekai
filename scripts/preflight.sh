#!/usr/bin/env bash
# preflight.sh — read-only checks before self-deploy.sh creates anything
#
# Usage:  ./scripts/preflight.sh <ENV>
#
# Changes nothing. Checks:
#   - the settings in env/<ENV>.tfvars.json or env/<ENV>.tfvars: every
#     Terraform variable validation, run now instead of mid-deploy, and no
#     REPLACE_ME placeholders left
#   - the tools self-deploy.sh needs, and Terraform >= 1.9
#   - gcloud is logged in and that account can see project_id
#   - region is a real GCP region
#   - which of the APIs Terraform needs aren't enabled yet (self-deploy.sh
#     enables them)
#   - your own TLS certificate (tls.source = "secret_manager" or "file"):
#     readable, key unencrypted and matching, not expiring, covering every
#     hostname, full chain
#   - with your own VPC (network.network): the subnet, its ranges, private
#     services access, Cloud NAT, and a Shared VPC host project's setup
#
# Prints ✓ / ⚠ / ✗ per check and exits 1 if anything is ✗. self-deploy.sh runs
# this first; run it on its own to check settings before a deploy.
#
# Adding a check: write a check_<name> function that reports through
# check_ok / check_warn / check_fail (scripts/lib/checks.sh) and add it to
# the list at the bottom.
set -euo pipefail

# Non-interactive gcloud -- see self-deploy.sh for why.
export CLOUDSDK_CORE_DISABLE_PROMPTS=1
export CLOUDSDK_COMPONENT_MANAGER_DISABLE_UPDATE_CHECK=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ $# -ne 1 ]]; then
  echo "Usage: $0 <ENV>"
  exit 1
fi
ENV="$1"

# shellcheck source=lib/config.sh
source "${SCRIPT_DIR}/lib/config.sh"
# shellcheck source=lib/checks.sh
source "${SCRIPT_DIR}/lib/checks.sh"
# shellcheck source=lib/gcp.sh
source "${SCRIPT_DIR}/lib/gcp.sh"
# shellcheck source=lib/network.sh
source "${SCRIPT_DIR}/lib/network.sh"

TF_MIN_VERSION="1.9"

# check_tls's temp dir holds your private key: removed however preflight
# exits, set -e included.
TLS_TMP=""
trap '[[ -z "${TLS_TMP}" ]] || rm -rf "${TLS_TMP}"' EXIT

echo "==> Preflight checks for ${ENV}"

# Reading the settings needs terraform and jq.
for bin in terraform jq; do
  command -v "${bin}" >/dev/null 2>&1 || { echo "  ✗ '${bin}' is required but not installed."; exit 1; }
done
if ! cfg_load "${ENV}"; then
  echo "✗ Preflight failed -- fix the settings above and run again. Nothing was created."
  exit 1
fi
check_ok "settings in ${CFG_FILE} are valid"

PROJECT_ID=$(cfg_get project_id)
REGION=$(cfg_get region)
GCLOUD_OK=false

# What Terraform can't validate: values that are still the template's
# placeholders.
check_placeholders() {
  local key found=0
  for key in project_id dns_zone acme_email; do
    # Only cert-manager (Let's Encrypt, not enable_cert_manager = false) uses acme_email.
    [[ "${key}" == acme_email && ("$(cfg_get tls.source)" != letsencrypt || "$(cfg_get enable_cert_manager)" == false) ]] && continue
    if [[ "$(cfg_get "${key}")" == "REPLACE_ME" ]]; then
      check_fail "${key} is still REPLACE_ME in ${CFG_FILE}"
      found=1
    fi
  done
  [[ ${found} -eq 1 ]] || check_ok "no REPLACE_ME placeholders left"
}

check_tools() {
  local bin missing="" have
  for bin in gcloud kubectl jq curl dig terraform; do
    command -v "${bin}" >/dev/null 2>&1 || missing="${missing} ${bin}"
  done
  if [[ -n "${missing}" ]]; then
    check_fail "missing tools:${missing}"
  else
    check_ok "gcloud, kubectl, jq, curl, dig and terraform are installed"
  fi

  have=$(terraform version -json 2>/dev/null | jq -r '.terraform_version // empty' || true)
  if [[ -z "${have}" ]]; then
    check_warn "couldn't read the Terraform version (${TF_MIN_VERSION} or later is needed)"
  elif [[ "$(printf '%s\n%s\n' "${TF_MIN_VERSION}" "${have}" | sort -t. -k1,1n -k2,2n | head -1)" != "${TF_MIN_VERSION}" ]]; then
    check_fail "Terraform ${have} is too old -- ${TF_MIN_VERSION} or later is needed"
  else
    check_ok "Terraform ${have}"
  fi
}

check_gcloud() {
  local account state current
  if ! command -v gcloud >/dev/null 2>&1; then
    return 0 # check_tools already failed on it
  fi
  account=$(gcloud config get-value account 2>/dev/null || true)
  if [[ -z "${account}" ]]; then
    check_fail "gcloud isn't logged in -- run: gcloud auth login"
    return 0
  fi
  case "${account}" in
    ekai-terraform-*@*.iam.gserviceaccount.com)
      check_warn "gcloud is using ${account}, a deployer service account left active by an interrupted run. Switch back to your own account: gcloud config set account <your-account>"
      ;;
  esac

  if ! state=$(gcloud projects describe "${PROJECT_ID}" --format='value(lifecycleState)' 2>/dev/null); then
    check_fail "${account} can't access project ${PROJECT_ID} -- check project_id, or run gcloud auth login with an account that has access"
    return 0
  fi
  if [[ "${state}" != "ACTIVE" ]]; then
    check_fail "project ${PROJECT_ID} is ${state:-in an unknown state}, not ACTIVE"
    return 0
  fi
  check_ok "gcloud is logged in as ${account} and can access project ${PROJECT_ID}"
  GCLOUD_OK=true

  current=$(gcloud config get-value project 2>/dev/null || true)
  if [[ -n "${current}" && "${current}" != "${PROJECT_ID}" ]]; then
    check_warn "gcloud's default project is ${current}, not ${PROJECT_ID} -- fine for self-deploy.sh, which passes the project explicitly"
  fi
}

# Enabled APIs, one per line; empty when they can't be listed.
ENABLED_APIS=""

check_apis() {
  local api missing=""
  [[ "${GCLOUD_OK}" == "true" ]] || return 0
  if ! ENABLED_APIS=$(gcloud services list --enabled --project="${PROJECT_ID}" --format='value(config.name)' 2>/dev/null); then
    ENABLED_APIS=""
    check_warn "couldn't list the project's enabled APIs (needs serviceusage.services.list); self-deploy.sh enables what it needs"
    return 0
  fi
  for api in "${GCP_REQUIRED_APIS[@]}"; do
    grep -qx "${api}" <<<"${ENABLED_APIS}" || missing="${missing} ${api}"
  done
  if [[ -z "${missing}" ]]; then
    check_ok "all ${#GCP_REQUIRED_APIS[@]} required APIs are enabled"
  else
    check_ok "self-deploy.sh will enable:${missing}"
  fi
}

check_region() {
  # The shape first: works offline and on a project with no APIs enabled.
  if [[ ! "${REGION}" =~ ^[a-z]+-[a-z]+[0-9]+$ ]]; then
    check_fail "region '${REGION}' doesn't look like a GCP region (e.g. us-east1)"
    return 0
  fi
  # Asking Compute Engine needs its API enabled, which on a new project it
  # isn't until self-deploy.sh enables it.
  if [[ "${GCLOUD_OK}" != "true" ]] || ! grep -qx compute.googleapis.com <<<"${ENABLED_APIS}"; then
    check_ok "region ${REGION} (format only -- confirming it needs gcloud access and the Compute Engine API, which self-deploy.sh enables)"
    return 0
  fi
  if gcloud compute regions describe "${REGION}" --project="${PROJECT_ID}" --format='value(name)' >/dev/null 2>&1; then
    check_ok "region ${REGION} exists"
  else
    check_fail "region ${REGION} isn't a GCP region this project can use (gcloud compute regions list)"
  fi
}

# The wildcard certificate, when you bring your own (tls.source). Every
# hostname the ingresses serve has to be covered: ArgoCD's, the app's three
# (cicd_provider = "none") and any pipeline ingresshost. Reads Secret Manager
# secrets only (versions access, into a private temp dir) and never prints
# a key.
check_tls() {
  local source zone hosts=() h tmp sp id key_id
  source=$(cfg_get tls.source)
  zone=$(cfg_get dns_zone)
  if [[ "${source}" == "letsencrypt" ]]; then
    if [[ "$(cfg_get enable_cert_manager)" == "false" ]]; then
      check_warn "TLS: enable_cert_manager = false (deprecated) -- nothing creates the certificate. Provide a TLS secret named $(cfg_get tls_secret_name) yourself, or use tls.source = \"secret_manager\" or \"file\"."
    else
      check_ok "TLS: Let's Encrypt issues and renews the certificate for *.${zone}"
    fi
    return 0
  fi

  h=$(cfg_get argocd_ingress_host)
  hosts+=("${h:-argocd.${zone}}")
  if [[ "$(cfg_get cicd_provider)" == "none" ]]; then
    hosts+=("portal.${zone}" "backend.${zone}" "erd.${zone}")
  fi
  while IFS= read -r h; do
    [[ -n "${h}" ]] && hosts+=("${h}")
  done < <(cfg_get pipeline_hosts | jq -r '.[]')

  # shellcheck source=lib/tls.sh
  source "${SCRIPT_DIR}/lib/tls.sh"
  tmp=$(mktemp -d)
  TLS_TMP="${tmp}"
  chmod 700 "${tmp}"

  if [[ "${source}" == "file" ]]; then
    local cert_file key_file
    cert_file=$(cfg_path tls.cert_file)
    key_file=$(cfg_path tls.key_file)
    echo "  TLS: your certificate files ${cert_file} and ${key_file}"
    if [[ ! -r "${cert_file}" || ! -r "${key_file}" ]]; then
      check_fail "can't read $([[ -r "${cert_file}" ]] || echo "${cert_file} ")$([[ -r "${key_file}" ]] || echo "${key_file}") -- check tls.cert_file and tls.key_file (relative paths are relative to ${REPO_ROOT})."
    else
      tls_check_pem "${cert_file}" "${key_file}" "${zone}" "${hosts[@]}"
      echo "  Terraform stores this private key in its state, in the state bucket -- keep that bucket's access tight."
    fi
    rm -rf "${tmp:?}"
    return 0
  fi

  # secret_manager
  sp=$(cfg_get tls.secret_project)
  sp="${sp:-${PROJECT_ID}}"
  id=$(cfg_get tls.secret)
  key_id=$(cfg_get tls.key_secret)
  echo "  TLS: your certificate in Secret Manager: ${id}${key_id:+ (key: ${key_id})} in project ${sp}"
  if [[ "${GCLOUD_OK}" != "true" ]]; then
    check_warn "skipping the Secret Manager certificate checks -- gcloud can't reach ${PROJECT_ID} (see above)"
    rm -rf "${tmp:?}"
    return 0
  fi
  for h in "${id}" ${key_id:+"${key_id}"}; do
    if ! gcloud secrets describe "${h}" --project="${sp}" --format='value(name)' >/dev/null 2>"${tmp}/err"; then
      check_fail "can't find secret ${h} in project ${sp} ($(head -1 "${tmp}/err")) -- check tls.secret, tls.key_secret and tls.secret_project, and that your account can see it."
      rm -rf "${tmp:?}"
      return 0
    fi
    if ! gcloud secrets versions access latest --secret="${h}" --project="${sp}" --out-file="${tmp}/${h}" >/dev/null 2>"${tmp}/err"; then
      check_warn "can't read the latest version of ${h} in ${sp} ($(head -1 "${tmp}/err")). Skipping the certificate checks; self-deploy.sh checks the certificate after ESO syncs it."
      rm -rf "${tmp:?}"
      return 0
    fi
  done
  if [[ -n "${key_id}" ]]; then
    check_ok "secrets ${id} and ${key_id} exist and your account can read them"
  else
    check_ok "secret ${id} exists and your account can read it"
  fi
  tls_split_bundle "${tmp}/${id}" "${tmp}/${key_id:-${id}}" "${tmp}/tls.crt" "${tmp}/tls.key"
  TLS_CERT_LABEL="secret ${id}" TLS_KEY_LABEL="the private key in secret ${key_id:-${id}}" \
    tls_check_pem "${tmp}/tls.crt" "${tmp}/tls.key" "${zone}" "${hosts[@]}"
  if [[ "${sp}" != "${PROJECT_ID}" ]]; then
    echo "  self-deploy.sh gives the deployer roles/secretmanager.admin on ${id}${key_id:+ and ${key_id}} in ${sp}, so Terraform can let ESO read them -- your account needs to be able to set IAM policy on them."
  fi
  rm -rf "${tmp:?}"
}

# network.network: what Terraform can't check before it starts creating
# things, or only with a less helpful error: that the VPC's pieces are there,
# and that a Shared VPC host project is set up for this project.
check_network() {
  local subnet_json net_json psa_json routers_json policy host enabled num agent
  local master pods services psa_name pods_cidr prefix need max_nodes c peering routes where
  local role roles fw_ok=false master_ok range name cluster_json own_subnet="" own_peering=""
  [[ "${GCLOUD_OK}" == "true" ]] || return 0
  net_load
  master=$(cfg_get master_ipv4_cidr_block)
  pods=$(cfg_get network.pods_range_name)
  services=$(cfg_get network.services_range_name)
  psa_name=$(cfg_get network.psa_range_name)
  max_nodes=$(cfg_get max_nodes)
  where="${NET_NAME} in project ${NET_PROJECT}"

  if [[ "${NET_SHARED}" == "true" ]]; then
    # Asking needs the Compute Engine API in this project, which on a new
    # project self-deploy.sh only enables after preflight.
    if [[ -n "${ENABLED_APIS}" ]] && ! grep -qx compute.googleapis.com <<<"${ENABLED_APIS}"; then
      check_warn "can't check that ${PROJECT_ID} is a Shared VPC service project of ${NET_PROJECT} until the Compute Engine API is enabled in it (self-deploy.sh enables it). If it isn't, the cluster apply fails; a Shared VPC Admin attaches it: gcloud compute shared-vpc associated-projects add ${PROJECT_ID} --host-project=${NET_PROJECT}"
    elif ! host=$(gcloud compute shared-vpc get-host-project "${PROJECT_ID}" --format='value(name)' 2>/dev/null); then
      check_warn "couldn't check that ${PROJECT_ID} is a Shared VPC service project of ${NET_PROJECT} (gcloud compute shared-vpc get-host-project ${PROJECT_ID} failed)"
    elif [[ "${host}" != "${NET_PROJECT}" ]]; then
      check_fail "project ${PROJECT_ID} isn't a Shared VPC service project of ${NET_PROJECT}${host:+ (its host is ${host})}. A Shared VPC Admin attaches it: gcloud compute shared-vpc associated-projects add ${PROJECT_ID} --host-project=${NET_PROJECT}"
    else
      check_ok "${PROJECT_ID} is a Shared VPC service project of ${NET_PROJECT}"
    fi
    if enabled=$(gcloud services list --enabled --project="${NET_PROJECT}" --format='value(config.name)' 2>/dev/null); then
      for c in compute.googleapis.com container.googleapis.com servicenetworking.googleapis.com; do
        grep -qx "${c}" <<<"${enabled}" || check_fail "${c} isn't enabled in the host project ${NET_PROJECT} (GKE and Cloud SQL in a Shared VPC need it there too): gcloud services enable ${c} --project=${NET_PROJECT}"
      done
    else
      check_warn "couldn't list the APIs enabled in ${NET_PROJECT} -- it needs compute, container and servicenetworking.googleapis.com"
    fi
  fi

  if ! subnet_json=$(gcloud compute networks subnets describe "${NET_SUBNET}" --region="${NET_REGION}" --project="${NET_PROJECT}" --format=json 2>/dev/null); then
    check_fail "subnet ${NET_SUBNET} isn't in region ${NET_REGION} of project ${NET_PROJECT}, or your account can't see it (it needs compute.subnetworks.get there)"
    return 0
  fi
  if [[ "$(jq -r '.network' <<<"${subnet_json}")" != */projects/"${NET_PROJECT}"/global/networks/"${NET_NAME}" ]]; then
    check_fail "subnet ${NET_SUBNET} is in $(jq -r '.network | split("/") | .[-1]' <<<"${subnet_json}"), not ${NET_NAME}"
    return 0
  fi
  check_ok "subnet ${NET_SUBNET} ($(jq -r '.ipCidrRange' <<<"${subnet_json}")) of ${where}, in ${NET_REGION}"

  # Each node takes a /24 of the pods range; 3 zones, plus a surge node each.
  need=$(((max_nodes + 1) * 3))
  for c in "${pods}" "${services}"; do
    if ! jq -e --arg n "${c}" 'any(.secondaryIpRanges[]?; .rangeName == $n)' <<<"${subnet_json}" >/dev/null; then
      check_fail "subnet ${NET_SUBNET} has no secondary range named ${c} (it has: $(jq -r '[.secondaryIpRanges[]?.rangeName] | join(", ")' <<<"${subnet_json}"))"
    fi
  done
  pods_cidr=$(jq -r --arg n "${pods}" '.secondaryIpRanges[]? | select(.rangeName == $n) | .ipCidrRange' <<<"${subnet_json}")
  if [[ -n "${pods_cidr}" ]]; then
    prefix=${pods_cidr#*/}
    if [[ ${prefix} -gt 24 || $((1 << (24 - prefix))) -lt ${need} ]]; then
      check_fail "pods range ${pods} (${pods_cidr}) is too small: each node takes a /24, and max_nodes = ${max_nodes} per zone is up to ${need} nodes with upgrade surge"
    else
      check_ok "pods range ${pods} (${pods_cidr}) has room for $((1 << (24 - prefix))) nodes (up to ${need} needed)"
    fi
  fi

  # The control plane range has to be free in the whole VPC, every region,
  # and in what's peered with it. Once this env's cluster exists, its own
  # control plane holds the range: through a gke-<cluster>-<hash>-pe-subnet
  # subnet (Private Service Connect, today's clusters) or a gke-*-peer
  # peering (older ones). Those are skipped, so a redeploy doesn't trip on
  # them. No cluster can exist before the Kubernetes Engine API is enabled,
  # so describe failing then is fine.
  if cluster_json=$(gcloud container clusters describe "$(cfg_cluster_name)" --region="${REGION}" --project="${PROJECT_ID}" --format=json 2>/dev/null); then
    own_subnet=$(jq -r '.controlPlaneEndpointsConfig.ipEndpointsConfig.privateEndpointSubnetwork // .privateClusterConfig.privateEndpointSubnetwork // empty' <<<"${cluster_json}")
    own_peering=$(jq -r '.privateClusterConfig.peeringName // empty' <<<"${cluster_json}")
  fi
  c=""
  master_ok=true
  if net_json=$(gcloud compute networks subnets list --network="${NET_NAME}" --project="${NET_PROJECT}" --format=json 2>/dev/null); then
    c=$(jq -r --arg own "${own_subnet}" '.[] | select($own == "" or (.selfLink | endswith("/" + $own) | not))
      | .name as $n | ([.ipCidrRange] + [.secondaryIpRanges[]?.ipCidrRange])[] | "\(.) \($n)"' <<<"${net_json}" \
      | while read -r range name; do if net_cidrs_overlap "${range}" "${master}"; then echo "${name} (${range})"; fi; done | head -1 || true)
    if [[ -n "${c}" ]]; then
      check_fail "master_ipv4_cidr_block ${master} overlaps subnet ${c} -- set a /28 that's free in ${NET_NAME}"
      master_ok=false
    fi
  else
    check_warn "couldn't list ${NET_NAME}'s subnets to check master_ipv4_cidr_block ${master} is free in it"
    master_ok=false
  fi
  if [[ "${master_ok}" == "true" ]]; then
    c=$(gcloud compute addresses list --global --project="${NET_PROJECT}" --filter="purpose=VPC_PEERING AND network~/networks/${NET_NAME}\$" --format='value[separator="/"](address,prefixLength)' 2>/dev/null \
      | while read -r range; do if net_cidrs_overlap "${range}" "${master}"; then echo "${range}"; fi; done | head -1 || true)
    if [[ -n "${c}" ]]; then
      check_fail "master_ipv4_cidr_block ${master} overlaps ${c}, a private services access range of ${NET_NAME} -- set a /28 that's free there"
      master_ok=false
    fi
  fi
  if [[ "${master_ok}" == "true" ]] && peering=$(gcloud compute networks describe "${NET_NAME}" --project="${NET_PROJECT}" --format='value(peerings[].name)' 2>/dev/null); then
    for peering in ${peering//;/ }; do
      [[ "${peering}" != "${own_peering}" ]] || continue
      routes=$(gcloud compute networks peerings list-routes "${peering}" --network="${NET_NAME}" --region="${NET_REGION}" --direction=INCOMING --project="${NET_PROJECT}" --format='value(destRange,type)' 2>/dev/null \
        | net_peering_route_conflicts "${master}" || true)
      c=$(sed -n 's/^fail //p' <<<"${routes}" | head -1)
      if [[ -n "${c}" ]]; then
        check_fail "master_ipv4_cidr_block ${master} overlaps ${c}, a subnet of a network peered through ${peering} -- set a /28 that's free there"
        master_ok=false
        break
      fi
      c=$(sed -n 's/^warn //p' <<<"${routes}" | head -1)
      if [[ -n "${c}" ]]; then
        check_warn "master_ipv4_cidr_block ${master} overlaps ${c}, a route from peering ${peering} at least as specific as the /28 -- GKE's control plane route may lose to it"
      fi
    done
  fi
  [[ "${master_ok}" != "true" ]] || check_ok "master_ipv4_cidr_block ${master} is free in ${NET_NAME} and the networks peered with it"

  # Cloud SQL (and Filestore) use the VPC's private services access
  # connection; it isn't created here.
  if ! psa_json=$(gcloud services vpc-peerings list --network="${NET_NAME}" --service=servicenetworking.googleapis.com --project="${NET_PROJECT}" --format=json 2>/dev/null); then
    check_warn "couldn't list ${NET_NAME}'s private services access connection (needs servicenetworking.services.get in ${NET_PROJECT})"
  elif [[ "$(jq 'length' <<<"${psa_json}")" -eq 0 ]]; then
    check_fail "${NET_NAME} has no private services access connection, which Cloud SQL needs. See \"Network\" in README.md for how to create one."
  elif [[ -n "${psa_name}" ]] && ! jq -e --arg n "${psa_name}" 'any(.[].reservedPeeringRanges[]?; . == $n)' <<<"${psa_json}" >/dev/null; then
    check_fail "network.psa_range_name ${psa_name} isn't one of ${NET_NAME}'s private services access ranges ($(jq -r '[.[].reservedPeeringRanges[]?] | join(", ")' <<<"${psa_json}"))"
  else
    prefix=""
    if [[ -n "${psa_name}" ]]; then
      prefix=$(gcloud compute addresses describe "${psa_name}" --global --project="${NET_PROJECT}" --format='value(prefixLength)' 2>/dev/null || true)
    fi
    if [[ -n "${prefix}" && ${prefix} -gt 24 ]]; then
      check_warn "private services access range ${psa_name} is a /${prefix}: Cloud SQL takes a /24 of it per region, so it may not fit"
    else
      check_ok "${NET_NAME} has a private services access connection ($(jq -r '[.[].reservedPeeringRanges[]?] | join(", ")' <<<"${psa_json}"))"
    fi
  fi

  # The nodes have no public addresses: without Cloud NAT (or another route
  # out) they can't pull images.
  if routers_json=$(gcloud compute routers list --project="${NET_PROJECT}" --regions="${NET_REGION}" --format=json 2>/dev/null); then
    c=$(jq -r --arg net "/projects/${NET_PROJECT}/global/networks/${NET_NAME}" --arg sub "/subnetworks/${NET_SUBNET}" '
      [.[] | select(.network | endswith($net)) | .nats[]?
       | select(.sourceSubnetworkIpRangesToNat != "LIST_OF_SUBNETWORKS" or any(.subnetworks[]?; .name | endswith($sub)))
       | .name] | join(", ")' <<<"${routers_json}")
    if [[ -n "${c}" ]]; then
      check_ok "Cloud NAT ${c} covers ${NET_SUBNET}"
    else
      check_warn "no Cloud NAT for ${NET_SUBNET} in ${NET_REGION}: the nodes have no public addresses, so they need another way out to pull images"
    fi
  else
    check_warn "couldn't list the Cloud Routers in ${NET_PROJECT} to check for Cloud NAT"
  fi

  # Shared VPC: GKE creates firewall rules for load balancers in the host
  # project, nginx ingress's included, only if its service agent may.
  if [[ "${NET_SHARED}" == "true" ]]; then
    num=$(gcloud projects describe "${PROJECT_ID}" --format='value(projectNumber)' 2>/dev/null || true)
    agent="serviceAccount:$(net_gke_agent "${num}")"
    if [[ -n "${num}" ]] && policy=$(gcloud projects get-iam-policy "${NET_PROJECT}" --format=json 2>/dev/null); then
      roles=$(jq -r --arg m "${agent}" '.bindings[]? | select(any(.members[]; . == $m)) | .role' <<<"${policy}")
      for role in ${roles}; do
        case "${role}" in
          roles/compute.securityAdmin) fw_ok=true ;;
          projects/*/roles/*)
            gcloud iam roles describe "${role##*/}" --project="${NET_PROJECT}" --format='value(includedPermissions)' 2>/dev/null \
              | tr ';' '\n' | grep -qx compute.firewalls.create && fw_ok=true
            ;;
        esac
      done
      if [[ "${fw_ok}" == "true" ]]; then
        check_ok "GKE's service agent can create the load balancers' firewall rules in ${NET_PROJECT}"
      else
        check_warn "GKE's service agent can't create firewall rules in ${NET_PROJECT}, so traffic won't reach the ingress load balancer until a Shared VPC Admin creates the rules GKE asks for (kubectl get events -A | grep -i firewall). To let GKE do it, as Google's GKE Shared VPC guide suggests:"
        echo "      gcloud iam roles create ekaiGkeFirewall --project=${NET_PROJECT} --title='GKE firewall rules' --permissions=compute.firewalls.create,compute.firewalls.delete,compute.firewalls.get,compute.firewalls.list,compute.firewalls.update,compute.networks.updatePolicy"
        echo "      gcloud projects add-iam-policy-binding ${NET_PROJECT} --member=${agent} --role=projects/${NET_PROJECT}/roles/ekaiGkeFirewall --condition=None"
      fi
    else
      check_warn "couldn't read ${NET_PROJECT}'s IAM policy to check GKE's service agent can create firewall rules there -- see \"Shared VPC\" in README.md"
    fi
  fi
}

# The order matters: check_apis fills ENABLED_APIS for check_region, and
# check_gcloud sets GCLOUD_OK for check_tls.
check_placeholders
check_tools
check_gcloud
check_apis
check_region
check_tls
[[ -z "$(cfg_get network.network)" ]] || check_network

if [[ ${CHECK_FAILURES} -gt 0 ]]; then
  echo "✗ Preflight failed -- fix the ✗ above and run again. Nothing was created."
  exit 1
fi
echo "✓ Preflight passed."
