# shellcheck shell=bash
# REPO_ROOT is set by the script that sources this:
# shellcheck disable=SC2154
# Reads env/<ENV>.tfvars.json or env/<ENV>.tfvars by having `terraform console`
# evaluate it against examples/self-deploy/root/variables.tf, so scripts see
# defaults and validations exactly as the apply will. Needs no `terraform init`.
#
# Usage, from a script that set REPO_ROOT and runs with set -euo pipefail:
#   source "${SCRIPT_DIR}/lib/config.sh"
#   cfg_load "${ENV}" || exit 1       # sets CFG_FILE and CFG_JSON
#   REGION=$(cfg_get region)          # "" when unset/null
#   if cfg_bool manage_dns_zone; then ...

# Variables the cicd config declares that the scripts read but the root
# config doesn't have. Their declarations are copied from there, so defaults
# stay the cicd apply's own.
CFG_CICD_VARS="state_bucket_name"

# What the scripts read: every non-sensitive variable, plus the hostnames in
# pipelines. One line: older Terraform versions' console doesn't take
# multi-line input. base64 because console prints strings HCL-escaped ("${"
# comes out as "$${"), which isn't JSON.
CFG_DERIVED='pipeline_hosts = [for k, v in var.pipelines : try(v.ingresshost, "") if try(v.ingresshost, "") != ""]'

# cfg_expr <variables.tf>...: the console expression for those declarations.
cfg_expr() {
  local fields
  fields=$(awk '
    /^variable "/ { n = $2; gsub(/"/, "", n); names[++c] = n; next }
    /^[ \t]*sensitive[ \t]*=[ \t]*true/ { sens[c] = 1 }
    END { for (i = 1; i <= c; i++) if (!sens[i]) { printf "%s%s = var.%s", sep, names[i], names[i]; sep = ", " } }
  ' "$@")
  echo "base64encode(jsonencode(merge({${fields}}, {${CFG_DERIVED}})))"
}

# cfg_required <variables.tf>...: the variables without a default, for the
# "missing setting" error.
cfg_required() {
  awk '
    /^variable "/ { n = $2; gsub(/"/, "", n); names[++c] = n; next }
    /^[ \t]*default[ \t]*=/ { def[c] = 1 }
    END { for (i = 1; i <= c; i++) if (!def[i]) { printf "%s%s", sep, names[i]; sep = ", " } }
  ' "$@"
}

# Prints the settings file for an env. Exit 1: there isn't one. Exit 2: there
# are two, and Terraform reads only the one it's given.
cfg_file_for() {
  local json="${REPO_ROOT}/env/$1.tfvars.json" hcl="${REPO_ROOT}/env/$1.tfvars"
  if [[ -f "${json}" && -f "${hcl}" ]]; then
    echo "ERROR: both ${hcl} and ${json} exist. Keep the one with this env's real settings and remove the other." >&2
    return 2
  fi
  if [[ -f "${json}" ]]; then
    echo "${json}"
  elif [[ -f "${hcl}" ]]; then
    echo "${hcl}"
  else
    return 1
  fi
}

# cfg_load <env>: returns 1, saying why, when there are no valid settings.
cfg_load() {
  local env="$1" rc=0 tmp out b64 v bin
  for bin in terraform jq; do
    command -v "${bin}" >/dev/null 2>&1 || { echo "ERROR: '${bin}' is required to read the settings but not installed." >&2; return 1; }
  done
  CFG_FILE=$(cfg_file_for "${env}") || rc=$?
  if [[ ${rc} -eq 1 ]]; then
    echo "ERROR: no settings for '${env}' -- expected ${REPO_ROOT}/env/${env}.tfvars.json or ${REPO_ROOT}/env/${env}.tfvars." >&2
  fi
  [[ ${rc} -eq 0 ]] || return 1

  tmp=$(mktemp -d)
  cp "${REPO_ROOT}/examples/self-deploy/root/variables.tf" "${tmp}/"
  for v in ${CFG_CICD_VARS}; do
    awk -v start="variable \"${v}\" {" '$0 == start {p = 1} p {print} p && /^}/ {exit}' \
      "${REPO_ROOT}/examples/self-deploy/cicd/variables.tf" >>"${tmp}/cicd_variables.tf"
  done
  # console exits 0 and still prints the value when a validation fails, and
  # prints warnings to stdout, so the value is picked out by its shape. Both
  # streams go through the pipe: snap's terraform can't write under /tmp.
  out=$(cd "${tmp}" && TF_INPUT=0 terraform console -no-color -var-file="${CFG_FILE}" <<<"$(cfg_expr "${tmp}"/*.tf)" 2>&1) || true
  b64=$(grep -E '^"[A-Za-z0-9+/=]+"$' <<<"${out}" | tail -1 | tr -d '"' || true)
  if [[ -z "${b64}" ]] || grep -q '^Error:' <<<"${out}"; then
    echo "ERROR: couldn't read the settings in ${CFG_FILE}:" >&2
    if grep -q '^Error:' <<<"${out}"; then
      awk '/^Error:/ {p = 1} /^Warning:/ || /^"[A-Za-z0-9+\/=]+"$/ {p = 0} p' <<<"${out}" >&2
    else
      echo "  a required setting is missing. These have no default: $(cfg_required "${tmp}"/*.tf)" >&2
    fi
    rm -rf "${tmp:?}"
    return 1
  fi
  rm -rf "${tmp:?}"
  CFG_JSON=$(jq -rn --arg b "${b64}" '$b | @base64d')
}

# cfg_get <key>: the setting's value; nested keys as "a.b". Prints "" for
# null, true/false for booleans, JSON for lists and objects.
cfg_get() {
  jq -r --arg k "$1" 'getpath($k | split(".")) | if . == null then "" elif type == "string" then . else tojson end' <<<"${CFG_JSON}"
}

cfg_bool() {
  [[ "$(cfg_get "$1")" == "true" ]]
}

# cfg_cluster_name: the GKE cluster's name, the way main.tf derives it.
cfg_cluster_name() {
  local name
  name=$(cfg_get cluster_name)
  echo "${name:-ekai-$(cfg_get env)-gke}"
}

# cfg_path <key>: a file-path setting (tls.cert_file, tls.key_file) resolved
# the way examples/self-deploy/root resolves it -- relative to the repo root.
cfg_path() {
  local p
  p=$(cfg_get "$1")
  [[ -n "${p}" ]] || return 0
  [[ "${p}" == \~/* ]] && p="${HOME}/${p#\~/}"
  if [[ "${p}" == /* ]]; then
    echo "${p}"
  else
    echo "${REPO_ROOT}/${p}"
  fi
}

# ── A copy of the settings next to the state ─────────────────────────────────
# env/ is gitignored, so it exists only where the env was deployed from. The
# copy lets self-deploy-destroy.sh run elsewhere; the state in the same
# bucket already holds these values.

# gcloud storage cp, quiet unless it fails.
_cfg_cp() {
  local out
  out=$(gcloud storage cp "$@" 2>&1) || { echo "${out}" >&2; return 1; }
}

# cfg_write_backend <env> <bucket> <state prefix>
cfg_write_backend() {
  local state
  for state in combined cicd; do
    cat >"${REPO_ROOT}/env/backend-$1$([[ ${state} == cicd ]] && echo -cicd).tfbackend" <<EOT
bucket = "$2"
prefix = "$3/${state}.tfstate"
EOT
  done
}

# cfg_backup <bucket>, after cfg_load: the settings file, and a "file"
# certificate, under gs://<bucket>/<env>/settings/.
cfg_backup() {
  local prefix f ext=tfvars
  prefix="gs://$1/$(cfg_get env)/settings"
  [[ "${CFG_FILE}" == *.json ]] && ext=tfvars.json
  _cfg_cp "${CFG_FILE}" "${prefix}/settings.${ext}" || return 1
  if [[ "$(cfg_get tls.source)" == "file" ]]; then
    for f in cert_file key_file; do
      _cfg_cp "$(cfg_path "tls.${f}")" "${prefix}/tls/${f}" || return 1
    done
  fi
}

# cfg_find_bucket <env> <project_id>: prints the state bucket to restore
# from: the default name for this file name if that bucket exists, else the
# only ekai-terraform-state-*-<project_id> bucket holding a settings copy
# (the settings' env can differ from the file name). Returns 1 when neither.
cfg_find_bucket() {
  local default="ekai-terraform-state-$1-$2" found
  if gcloud storage buckets describe "gs://${default}" --project="$2" >/dev/null 2>&1; then
    echo "${default}"
    return 0
  fi
  found=$(gcloud storage ls --project="$2" "gs://ekai-terraform-state-*-$2/*/settings/settings.*" 2>/dev/null \
    | sed -n 's|^gs://\([^/]*\)/.*|\1|p' | sort -u)
  [[ -n "${found}" && $(wc -l <<<"${found}") -eq 1 ]] || return 1
  echo "${found}"
}

# cfg_restore <env> <bucket>: restores env/<env>.tfvars(.json), a "file"
# certificate and both backend files from the bucket. The copy is looked for
# under <env>/, then under any other prefix, since the settings' env can
# differ from the file name. The newest copy wins if the env changed format.
cfg_restore() {
  local env="$1" bucket="$2" out urls url prefixes prefix file f dest
  if ! out=$(gcloud storage ls -l "gs://${bucket}/*/settings/settings.*" 2>&1); then
    if ! grep -q 'matched no objects' <<<"${out}"; then
      echo "ERROR: couldn't list gs://${bucket}:" >&2
      echo "${out}" >&2
      return 1
    fi
    out=""
  fi
  # ls -l prints "<size>  <created>  <url>" per object, then a TOTAL line.
  urls=$(awk '$3 ~ /^gs:\/\// {print $2, $3}' <<<"${out}" | sort -r | awk '{print $2}')
  url=$(grep -m1 -F "gs://${bucket}/${env}/settings/" <<<"${urls}" || true)
  if [[ -z "${url}" ]]; then
    prefixes=$(sed -E 's|/settings/settings\.[^/]*$||' <<<"${urls}" | sort -u | sed '/^$/d')
    if [[ -z "${prefixes}" ]]; then
      echo "ERROR: no copy of the settings in gs://${bucket}/<env>/settings/. init-state-backend.sh" >&2
      echo "  (run by self-deploy.sh) puts it there; this env hasn't been deployed since that was added." >&2
      return 1
    fi
    if [[ $(wc -l <<<"${prefixes}") -gt 1 ]]; then
      echo "ERROR: gs://${bucket} has settings for several envs, none of them under ${env}/:" >&2
      sed 's/^/  /' <<<"${prefixes}" >&2
      return 1
    fi
    url=$(head -1 <<<"${urls}")
  fi
  prefix="${url%/settings.*}"
  file="${REPO_ROOT}/env/${env}.${url##*/settings.}"
  mkdir -p "${REPO_ROOT}/env"
  (umask 077 && _cfg_cp "${url}" "${file}" && chmod 600 "${file}") || return 1
  cfg_load "${env}" || return 1
  # Only applies need these: a destroy works without them.
  if [[ "$(cfg_get tls.source)" == "file" ]]; then
    for f in cert_file key_file; do
      dest=$(cfg_path "tls.${f}")
      [[ -f "${dest}" ]] && continue
      if ! (umask 077 && mkdir -p "$(dirname "${dest}")" && _cfg_cp "${prefix}/tls/${f}" "${dest}" && chmod 600 "${dest}"); then
        echo "⚠ Couldn't restore tls.${f} to ${dest}; put it back before the next apply." >&2
      fi
    done
  fi
  cfg_write_backend "${env}" "${bucket}" "$(cfg_get env)"
}
