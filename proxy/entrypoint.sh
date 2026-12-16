#!/usr/bin/env bash
# Entrypoint of the caching proxy image (runs as the unprivileged "proxy" user, read-only root
# filesystem; the writable places are /run/squid (tmpfs) and the two volumes).
#
#   entrypoint.sh          render the config, prepare the volumes, run Squid in the foreground
#   entrypoint.sh check    render the config and let Squid parse it, then exit (used by CI)
#
# Inputs (mounted by runners-proxy.service):
#   /etc/squid/ca/ca.pem, ca.key           active CA (read-only)
#   /etc/squid/allowlist/hosts.txt         hosts to decrypt and cache (read-only)
#   /etc/squid/http-cache-hosts.txt        package mirrors cached over plain HTTP (baked into the image)
#   /var/lib/squid/ssl_db, /var/spool/squid  volumes: generated certificates, cache
# Settings: PROXY_CACHE_MB (default 40000).
#
# Exit codes: 0 ok, 1 runtime failure, 78 configuration problem (a restart will not help).
# The path variables below can be overridden for tests (scripts/test-proxy.sh); the Squid
# template itself names the production paths.
set -euo pipefail

TEMPLATE=${PROXY_TEMPLATE:-/etc/squid/squid.conf.template}
CONF=${PROXY_CONF:-/run/squid/squid.conf}
CA_DIR=${PROXY_CA_DIR:-/etc/squid/ca}
ALLOWLIST=${PROXY_ALLOWLIST:-/etc/squid/allowlist/hosts.txt}
HTTP_HOSTS=${PROXY_HTTP_HOSTS:-/etc/squid/http-cache-hosts.txt}
SSL_DB=${PROXY_SSL_DB:-/var/lib/squid/ssl_db}
CACHE_DIR=${PROXY_CACHE_DIR:-/var/spool/squid}
SCRATCH=${PROXY_SCRATCH:-/run/squid}
SQUID=${SQUID_BIN:-/usr/sbin/squid}
CERTGEN=${CERTGEN_BIN:-/usr/lib/squid/security_file_certgen}
PROXY_CACHE_MB=${PROXY_CACHE_MB:-40000}

log() { printf 'proxy: %s\n' "$*" >&2; }
die_config() {
  log "error: $*"
  exit 78
}
die() {
  log "error: $*"
  exit 1
}

validate() {
  [[ $PROXY_CACHE_MB =~ ^[1-9][0-9]{2,}$ ]] || die_config 'PROXY_CACHE_MB must be a number of at least 100'
  [[ -r $CA_DIR/ca.pem ]] || die_config "$CA_DIR/ca.pem is missing or not readable"
  [[ -r $CA_DIR/ca.key ]] || die_config "$CA_DIR/ca.key is missing or not readable"
  [[ -s $ALLOWLIST ]] || die_config "$ALLOWLIST is missing or empty"
  # Exact hostnames only. A leading dot means "all subdomains" to Squid, and the CA is constrained
  # to exactly these names, so anything else would silently not work (or work too widely).
  local line n=0 hosts=0
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    [[ -z $line || $line == '#'* ]] && continue
    [[ $line =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] \
      || die_config "$ALLOWLIST line $n is not an exact lower-case hostname"
    hosts=$((hosts + 1))
  done <"$ALLOWLIST"
  ((hosts > 0)) || die_config "$ALLOWLIST has no hosts"
  # The same rule for the plain-HTTP mirror list: exact names only (a leading dot would cover subdomains).
  [[ -s $HTTP_HOSTS ]] || die_config "$HTTP_HOSTS is missing or empty"
  n=0 hosts=0
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    [[ -z $line || $line == '#'* ]] && continue
    [[ $line =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] \
      || die_config "$HTTP_HOSTS line $n is not an exact lower-case hostname"
    hosts=$((hosts + 1))
  done <"$HTTP_HOSTS"
  ((hosts > 0)) || die_config "$HTTP_HOSTS has no hosts"
}

# shellcheck disable=SC2016  # the single-quoted ${ is the literal placeholder marker
render() {
  [[ -r $TEMPLATE ]] || die_config "$TEMPLATE not found"
  # The value is digits only (validated), so it is safe inside sed.
  sed "s|\${PROXY_CACHE_MB}|$PROXY_CACHE_MB|g" "$TEMPLATE" >"$CONF"
  if grep -q '\${' "$CONF"; then
    die_config "unreplaced placeholder in the rendered config: $(grep -o '\${[A-Z_]*}' "$CONF" | sort -u | tr '\n' ' ')"
  fi
}

# Squid's certificate database. security_file_certgen -c insists on creating the directory itself,
# and the volume's mount point already exists, so create it in scratch space and copy it over.
init_ssl_db() {
  if [[ -n $(ls -A "$SSL_DB" 2>/dev/null) ]]; then
    return 0
  fi
  [[ -d $SSL_DB && -w $SSL_DB ]] || die "$SSL_DB is not a writable directory (volume missing?)"
  local tmp=$SCRATCH/ssl_db.init
  rm -rf "$tmp"
  log 'initialising the certificate database'
  "$CERTGEN" -c -s "$tmp" -M 16MB >&2 || die 'security_file_certgen could not create the database'
  cp -a "$tmp"/. "$SSL_DB"/
  rm -rf "$tmp"
}

init_cache_dir() {
  if [[ -n $(ls -A "$CACHE_DIR" 2>/dev/null) ]]; then
    return 0
  fi
  [[ -d $CACHE_DIR && -w $CACHE_DIR ]] || die "$CACHE_DIR is not a writable directory (volume missing?)"
  log "creating the cache directory structure (${PROXY_CACHE_MB} MB)"
  "$SQUID" -N -z -f "$CONF" >&2 || die 'squid -z failed'
}

main() {
  validate
  render
  case "${1:-}" in
    check)
      "$SQUID" -k parse -f "$CONF" >&2 || die_config 'squid cannot parse the rendered configuration'
      log 'configuration ok'
      ;;
    '')
      init_ssl_db
      init_cache_dir
      log 'starting squid'
      exec "$SQUID" -N -f "$CONF"
      ;;
    *) die_config "unknown argument: $1 (use no argument or 'check')" ;;
  esac
}

main "$@"
