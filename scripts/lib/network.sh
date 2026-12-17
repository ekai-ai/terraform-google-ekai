# shellcheck shell=bash
# The client's own VPC (the `network` setting). Needs cfg_load to have run.
#
# net_load sets:
#   NET_NAME      network.network; "" when the VPC is created by Terraform
#   NET_SUBNET    network.subnetwork
#   NET_PROJECT   the VPC's project: network.project_id, else project_id
#   NET_SHARED    true when NET_PROJECT isn't project_id (a Shared VPC)
#   NET_REGION    region

net_load() {
  NET_NAME=$(cfg_get network.network)
  NET_SUBNET=$(cfg_get network.subnetwork)
  NET_REGION=$(cfg_get region)
  NET_PROJECT=$(cfg_get network.project_id)
  [[ -n "${NET_PROJECT}" ]] || NET_PROJECT=$(cfg_get project_id)
  NET_SHARED=false
  if [[ -n "${NET_NAME}" && "${NET_PROJECT}" != "$(cfg_get project_id)" ]]; then
    NET_SHARED=true
  fi
}

# A project's GKE and Google APIs service agents, by project number.
net_gke_agent() { echo "service-$1@container-engine-robot.iam.gserviceaccount.com"; }
net_apis_agent() { echo "$1@cloudservices.gserviceaccount.com"; }

# net_grants <deployer SA email> <project number>: the grants on the client's
# network self-deploy.sh makes, one per line: "subnet <member> <role>" or
# "project <member> <role>" (project = NET_PROJECT). The deployer needs
# nothing on the network itself: the network is read from the subnet. The
# Shared VPC grants are the ones Google's GKE Shared VPC guide lists.
net_grants() {
  echo "subnet serviceAccount:$1 roles/compute.networkUser"
  if [[ "${NET_SHARED}" == "true" ]]; then
    echo "subnet serviceAccount:$(net_gke_agent "$2") roles/compute.networkUser"
    echo "subnet serviceAccount:$(net_apis_agent "$2") roles/compute.networkUser"
    echo "project serviceAccount:$(net_gke_agent "$2") roles/container.hostServiceAgentUser"
  fi
}

# net_grant_cmd <add|remove> <scope> <member> <role>
net_grant_cmd() {
  if [[ "$2" == "subnet" ]]; then
    echo "gcloud compute networks subnets $1-iam-policy-binding ${NET_SUBNET} --region=${NET_REGION} --project=${NET_PROJECT} --member=$3 --role=$4"
  else
    echo "gcloud projects $1-iam-policy-binding ${NET_PROJECT} --member=$3 --role=$4 --condition=None"
  fi
}

# net_agent_grants_report <project_id> <cluster to ignore>: reads grant lines
# ("<scope> <member> <role>") on stdin and prints what to do with the service
# agents' ones. Never revokes them: they belong to the project's shared
# service agents, so every cluster in the project on this network needs them.
net_agent_grants_report() {
  local project="$1" ignore="$2" clusters name net others="" scope member role cmds=""
  while read -r scope member role; do
    [[ -n "${member}" ]] || continue
    cmds="${cmds}    $(net_grant_cmd remove "${scope}" "${member}" "${role}")"$'\n'
  done
  [[ -n "${cmds}" ]] || return 0
  if ! clusters=$(gcloud container clusters list --project="${project}" --format='value(name,network,subnetwork)' 2>/dev/null); then
    echo "⚠ Couldn't list the clusters in ${project}, so the Shared VPC grants for its service agents are kept."
    echo "  If no cluster in ${project} uses ${NET_NAME} any more, a network admin can remove them:"
    printf '%s' "${cmds}"
    return 0
  fi
  while read -r name net _; do
    [[ -n "${name}" && "${name}" != "${ignore}" && "${net##*/}" == "${NET_NAME}" ]] && others="${others} ${name}"
  done <<<"${clusters}"
  if [[ -n "${others}" ]]; then
    echo "==> Kept the Shared VPC grants for ${project}'s service agents: these clusters still use ${NET_NAME}:${others}."
  else
    echo "==> No other cluster in ${project} uses ${NET_NAME}. The grants for its service agents aren't removed"
    echo "    automatically (they're the project's, not this env's); a network admin can remove them:"
    printf '%s' "${cmds}"
  fi
}

# net_has_grant <scope> <member> <role>: whether the binding is already there.
# Exit 2 when the policy can't be read.
net_has_grant() {
  local policy
  if [[ "$1" == "subnet" ]]; then
    policy=$(gcloud compute networks subnets get-iam-policy "${NET_SUBNET}" --region="${NET_REGION}" --project="${NET_PROJECT}" --format=json 2>/dev/null) || return 2
  else
    policy=$(gcloud projects get-iam-policy "${NET_PROJECT}" --format=json 2>/dev/null) || return 2
  fi
  jq -e --arg m "$2" --arg r "$3" 'any(.bindings[]?; .role == $r and (.condition == null) and any(.members[]; . == $m))' <<<"${policy}" >/dev/null
}

# IPv4 CIDR helpers. Bash arithmetic is 64-bit, so a 32-bit address fits.
net_ip_int() {
  local a b c d
  IFS=. read -r a b c d <<<"$1"
  echo $(((a << 24) + (b << 16) + (c << 8) + d))
}

# net_cidrs_overlap <a/n> <b/m>: whether the two ranges share an address.
# IPv6 ranges (dual-stack subnets, peered routes) never overlap an IPv4 one.
net_cidrs_overlap() {
  local a=${1%/*} an=${1#*/} b=${2%/*} bn=${2#*/} n mask
  [[ "$1" != *:* && "$2" != *:* ]] || return 1
  n=$((an < bn ? an : bn))
  mask=$(((0xFFFFFFFF << (32 - n)) & 0xFFFFFFFF))
  [[ $(($(net_ip_int "${a}") & mask)) -eq $(($(net_ip_int "${b}") & mask)) ]]
}

# net_peering_route_conflicts <master /28>: reads "<destRange> <type>" lines
# (peerings list-routes --direction=INCOMING) and prints "fail <range>" for
# another VPC's subnet range that overlaps the master range, and "warn
# <range>" for a static or dynamic route of /28 or narrower that overlaps it.
# Wider custom routes (0.0.0.0/0, a summary from a hub) don't conflict: GKE's
# own /28 peering route is more specific and wins.
net_peering_route_conflicts() {
  local range type
  while read -r range type; do
    [[ "${range}" == */* ]] || continue
    net_cidrs_overlap "${range}" "$1" || continue
    if [[ "${type}" == SUBNET_PEERING_ROUTE ]]; then
      echo "fail ${range}"
    elif [[ ${range#*/} -ge 28 ]]; then
      echo "warn ${range}"
    fi
  done
}
