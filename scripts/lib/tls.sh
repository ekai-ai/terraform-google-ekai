# shellcheck shell=bash
# Checks on a bring-your-own certificate and key (tls.source = "secret_manager"
# or "file"): preflight.sh before the deploy, self-deploy.sh after it on the
# secret the ingresses use. Reports through lib/checks.sh. Never prints a
# private key.
#
# Only openssl commands LibreSSL (macOS) has too, always with -inform PEM:
# OpenSSL 3 otherwise also reads DER and PKCS#12 files, which nginx can't use.

# tls_pem_blocks <type> <file>: every PEM block of exactly that type, in
# order, with LF line endings -- what ESO's filterPEM template function
# returns, CRLF files included.
tls_pem_blocks() {
  awk -v b="-----BEGIN $1-----" -v e="-----END $1-----" '{sub(/\r$/, "")} $0 == b {p = 1} p {print} $0 == e {p = 0}' "$2"
}

# tls_split_bundle <bundle> <key source> <cert out> <key out>: what
# modules/tls_secret's ExternalSecret makes of the Secret Manager secret(s):
# the certificates from the bundle, and the first unencrypted key type found
# in the key source (the bundle itself, or the separate key secret).
tls_split_bundle() {
  local type
  tls_pem_blocks CERTIFICATE "$1" >"$3"
  : >"$4"
  for type in "PRIVATE KEY" "RSA PRIVATE KEY" "EC PRIVATE KEY"; do
    tls_pem_blocks "${type}" "$2" >"$4"
    [[ -s "$4" ]] && break
  done
  return 0
}

# tls_covers <certificate name> <hostname>: exact match, or a wildcard
# covering exactly one label (*.example.com covers a.example.com, not
# a.b.example.com or example.com).
tls_covers() {
  local name host
  name=$(tr '[:upper:]' '[:lower:]' <<<"$1")
  host=$(tr '[:upper:]' '[:lower:]' <<<"$2")
  [[ "${name}" == "${host}" ]] && return 0
  [[ "${name}" == "*."* && "${host}" == *.* && "${host#*.}" == "${name#\*.}" ]]
}

# tls_check_cert <certificate PEM file> <dns zone> <hostname>...
# The first certificate in the file only: expiry and the names it covers.
tls_check_cert() {
  local cert="$1" zone="$2" names name host enddate missing=()
  shift 2

  enddate=$(openssl x509 -inform PEM -in "${cert}" -noout -enddate | cut -d= -f2)
  if ! openssl x509 -inform PEM -in "${cert}" -noout -checkend 0 >/dev/null; then
    check_fail "expired on ${enddate}"
  elif ! openssl x509 -inform PEM -in "${cert}" -noout -checkend 2592000 >/dev/null; then
    check_warn "expires on ${enddate} -- within 30 days. Nothing renews a certificate you bring; replace it before then."
  else
    check_ok "valid until ${enddate}"
  fi

  # Browsers only look at the subject alternative names, not the CN.
  names=$(openssl x509 -inform PEM -in "${cert}" -noout -text | sed -n '/Subject Alternative Name/{n;p;}' | tr ',' '\n' | sed -n 's/^ *DNS://p')
  for host in "$@"; do
    local covered=false
    while IFS= read -r name; do
      [[ -n "${name}" ]] && tls_covers "${name}" "${host}" && covered=true
    done <<<"${names}"
    [[ "${covered}" == "true" ]] || missing+=("${host}")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    check_fail "doesn't cover ${missing[*]} (it covers: $(echo "${names:-nothing}" | paste -sd' ' -)). It needs *.${zone}, or every one of these names."
  elif grep -qix "\*\.${zone//./\\.}" <<<"${names}"; then
    check_ok "covers *.${zone}"
  else
    check_warn "covers today's hostnames ($*) but not *.${zone} -- a hostname added later would need a new certificate."
  fi
}

# tls_describe <certificate PEM file>: who issued the first certificate, the
# names it covers and when it expires, for the deploy's output.
tls_describe() {
  local issuer names enddate
  issuer=$(openssl x509 -inform PEM -in "$1" -noout -issuer | sed 's/^issuer= *//')
  names=$(openssl x509 -inform PEM -in "$1" -noout -text | sed -n '/Subject Alternative Name/{n;p;}' | sed 's/^ *//')
  enddate=$(openssl x509 -inform PEM -in "$1" -noout -enddate | cut -d= -f2)
  echo "    issuer:  ${issuer}"
  echo "    names:   ${names:-none}"
  echo "    expires: ${enddate}"
}

# tls_check_pem <certificate PEM file> <private key PEM file> <dns zone> <hostname>...
# The certificate file is the server certificate followed by its
# intermediate(s), which is what nginx serves as-is. TLS_CERT_LABEL and
# TLS_KEY_LABEL, when set, name the certificate and key in messages instead
# of the file paths (for files extracted from Secret Manager or the cluster).
tls_check_pem() {
  local cert="$1" key="$2" zone="$3" tmp n cert_label key_label
  shift 3
  cert_label="${TLS_CERT_LABEL:-${cert}}"
  key_label="${TLS_KEY_LABEL:-${key}}"

  if ! grep -q -- '-----BEGIN CERTIFICATE-----' "${cert}" || ! openssl x509 -inform PEM -in "${cert}" -noout 2>/dev/null; then
    check_fail "${cert_label} isn't a PEM certificate. A .pfx/.p12 file needs converting first (see the README's TLS section)."
    return 0
  fi
  if ! grep -q -- '-----BEGIN' "${key}" || ! openssl pkey -inform PEM -in "${key}" -noout -passin pass: </dev/null 2>/dev/null; then
    check_fail "${key_label} isn't an unencrypted PEM private key. If it has a passphrase, remove it: openssl pkey -in <key file> -out <new file>"
    return 0
  fi
  if [[ "$(openssl x509 -inform PEM -in "${cert}" -noout -pubkey)" != "$(openssl pkey -inform PEM -in "${key}" -pubout)" ]]; then
    check_fail "the private key doesn't belong to the first certificate in ${cert_label} (the server certificate has to come first, then its intermediates)."
    return 0
  fi
  check_ok "the private key matches the certificate"

  tls_check_cert "${cert}" "${zone}" "$@"

  tmp=$(mktemp -d)
  awk '/BEGIN CERTIFICATE/{n++} n==1' "${cert}" >"${tmp}/leaf.pem"
  awk '/BEGIN CERTIFICATE/{n++} n>1' "${cert}" >"${tmp}/chain.pem"
  n=$(grep -c 'BEGIN CERTIFICATE' "${cert}" || true)
  if { [[ "${n}" -gt 1 ]] && openssl verify -untrusted "${tmp}/chain.pem" "${tmp}/leaf.pem" >/dev/null 2>&1; } ||
    { [[ "${n}" -eq 1 ]] && openssl verify "${tmp}/leaf.pem" >/dev/null 2>&1; }; then
    check_ok "the chain verifies against this machine's trusted CAs"
  elif [[ "${n}" -eq 1 ]]; then
    check_warn "no intermediate certificate after the server certificate, and it doesn't verify on its own. Browsers often cope; curl, API clients and some phones won't. Append your CA's intermediate certificate(s) after it."
  else
    check_warn "the chain doesn't verify against this machine's trusted CAs. Expected for a private/internal CA (clients need that CA installed); otherwise check the intermediates are complete and in order."
  fi
  rm -rf "${tmp:?}"
}
