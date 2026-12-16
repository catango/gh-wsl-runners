#!/usr/bin/env bash
# Squid certificate helper (sslcrtd_program): mints the leaf certificate for a TLS-bumped host.
# Installed in the proxy image as /usr/local/lib/squid/sslcrtd-leaf and started by Squid (a few
# children, each speaking the protocol below on stdin/stdout). Design: docs/design/caching-proxy.md,
# amendment 12.
#
# Why it exists: the leaf certificates of Squid's own helper (security_file_certgen) carry only a
# subject alternative name. No Authority Key Identifier, no key usage, no basic constraints. OpenSSL's
# strict mode, which Python 3.13+ turns on by default (urllib, requests, httpx, aiohttp), rejects such a
# certificate with "Missing Authority Key Identifier". These leaves carry the full set.
#
# Protocol (as sent by Squid 7, observed on the wire; the first line has a space-separated header):
#   request: "new_certificate <len> host=<name>\n" "Sign=signTrusted\n" "SignHash=SHA256\n"
#            <CA certificate PEM> <CA private key PEM> "\n"        (<len> counts from "host=" to the
#            end of the key PEM; the final newline is the message terminator)
#   reply:   "OK <len> <leaf certificate PEM><leaf private key PEM>" + "\001"
#            "ERR <len> <message>" + "\001"
#
# Safety rules, each one cheap and each tested in scripts/test-proxy.sh:
#   - only a host that is exactly one of the allowlist lines (the same file Squid bumps by) and a plain
#     lower-case DNS name gets a certificate; nothing else is ever put into a subject or an extension
#   - the freshly minted leaf must pass `openssl verify -x509_strict` against the CA it was signed by,
#     so a name outside the CA's name constraints, or a CA without a key identifier, is an ERR and not a
#     certificate
#   - the CA key arrives from Squid on stdin and is only ever held in shell variables and anonymous pipes
#     (process substitution): no file is written, nothing of the request is logged, and an ERR message
#     never contains request or key material
#   - a request that cannot be framed (bad header, oversized, truncated) ends the helper (exit 1) and
#     Squid starts a new one; a request that parses but cannot be served gets an ERR and the loop goes on
# The leaf key is EC P-256 (fast, accepted by every TLS client in scope); the leaf is valid from the CA's
# notBefore to the CA's notAfter, so it can never outlive the CA that signed it.
set -euo pipefail
export LC_ALL=C

ALLOWLIST=${SSLCRTD_ALLOWLIST:-/etc/squid/allowlist/hosts.txt}
MAX_BODY=${SSLCRTD_MAX_BODY:-65536}
OPENSSL=${SSLCRTD_OPENSSL:-openssl}
export TMPDIR=${TMPDIR:-/run/squid}

log() { printf 'sslcrtd-leaf: %s\n' "$*" >&2; }

# Replies are one write each: Squid reads up to the \001 terminator.
reply_ok() { printf 'OK %d %s\001' "${#1}" "$1"; }
reply_err() { printf 'ERR %d %s\001' "${#1}" "$1"; }

# pem_block BEGIN_REGEX END_REGEX TEXT: the first block, markers included
pem_block() {
  awk -v b="$1" -v e="$2" '$0 ~ b { p = 1 } p { print } p && $0 ~ e { exit }' <<<"$3"
}

# openssl_date FIELD PEM: "notBefore" or "notAfter" of a certificate as YYYYMMDDHHMMSSZ
openssl_date() {
  local raw
  raw=$("$OPENSSL" x509 -noout -dates <<<"$2" | sed -n "s/^$1=//p")
  [[ -n $raw ]] || return 1
  date -u -d "$raw" +%Y%m%d%H%M%SZ
}

# mint HOST CA_CERT CA_KEY: prints the leaf certificate and its key (PEM), or fails
mint() {
  local host=$1 ca_cert=$2 ca_key=$3 key csr cert nb na serial ext
  nb=$(openssl_date notBefore "$ca_cert") || return 1
  na=$(openssl_date notAfter "$ca_cert") || return 1
  serial=$("$OPENSSL" rand -hex 16) || return 1
  key=$("$OPENSSL" genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256) || return 1
  csr=$("$OPENSSL" req -new -key <(printf '%s\n' "$key") -subj "/CN=$host") || return 1
  ext=$(
    printf '%s\n' \
      'basicConstraints=critical,CA:FALSE' \
      'keyUsage=critical,digitalSignature' \
      'extendedKeyUsage=serverAuth' \
      'subjectKeyIdentifier=hash' \
      'authorityKeyIdentifier=keyid:always' \
      "subjectAltName=DNS:$host"
  )
  cert=$("$OPENSSL" x509 -req -in <(printf '%s\n' "$csr") \
    -CA <(printf '%s\n' "$ca_cert") -CAkey <(printf '%s\n' "$ca_key") \
    -set_serial "0x$serial" -not_before "$nb" -not_after "$na" -sha256 \
    -extfile <(printf '%s\n' "$ext")) || return 1
  # The check that makes a bad CA or a host outside the name constraints an error here instead of a
  # TLS failure in a job. -x509_strict is what Python 3.13+ applies.
  "$OPENSSL" verify -x509_strict -purpose sslserver -verify_hostname "$host" \
    -CAfile <(printf '%s\n' "$ca_cert") <(printf '%s\n' "$cert") >/dev/null 2>&1 || return 1
  printf '%s\n%s\n' "$cert" "$key"
}

in_allowlist() { # in_allowlist HOST: an exact, non-comment line of the allowlist
  [[ -r $ALLOWLIST ]] && grep -qxF -- "$1" "$ALLOWLIST"
}

serve() { # serve HEADER_REST BODY_REST: one parsed request
  local first=$1 body=$2 host sign ca_cert ca_key out
  host=${first#host=}
  [[ $first == host=* ]] || {
    reply_err 'the request does not start with host='
    return 0
  }
  host=${host,,}
  if [[ ${#host} -gt 64 || ! $host =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
    reply_err 'the host name is not a plain DNS name'
    return 0
  fi
  if ! in_allowlist "$host"; then
    reply_err 'the host is not on the allowlist'
    return 0
  fi
  sign=$(sed -n 's/^Sign=//p' <<<"$body" | head -n 1)
  if [[ $sign != signTrusted ]]; then
    reply_err 'only Sign=signTrusted is supported'
    return 0
  fi
  ca_cert=$(pem_block '^-----BEGIN CERTIFICATE-----$' '^-----END CERTIFICATE-----$' "$body")
  ca_key=$(pem_block '^-----BEGIN [A-Z ]*PRIVATE KEY-----$' '^-----END [A-Z ]*PRIVATE KEY-----$' "$body")
  if [[ -z $ca_cert || -z $ca_key ]]; then
    reply_err 'the request holds no signing certificate and key'
    return 0
  fi
  if out=$(mint "$host" "$ca_cert" "$ca_key" 2>/dev/null); then
    reply_ok "$out"
    log "issued a certificate for $host"
  else
    reply_err 'could not issue a certificate that passes strict verification'
    log "refused $host: no certificate that passes strict verification"
  fi
}

main() {
  local code len first rest remaining
  while IFS=' ' read -r code len first; do
    [[ $code == new_certificate && $len =~ ^[0-9]{1,6}$ ]] || {
      log 'unframed request: exiting'
      return 1
    }
    ((len <= MAX_BODY)) || {
      log "request of $len bytes is over the limit: exiting"
      return 1
    }
    # The header line already holds the first part of the body ("host=..."), plus its newline.
    remaining=$((len - ${#first} - 1))
    ((remaining >= 0)) || {
      log 'inconsistent request length: exiting'
      return 1
    }
    rest=''
    if ((remaining > 0)); then
      IFS= read -r -N "$remaining" rest || {
        log 'truncated request: exiting'
        return 1
      }
    fi
    IFS= read -r _ || true # the newline that ends the message
    serve "$first" "$first"$'\n'"$rest"
  done
}

main
