#!/usr/bin/env bash
# Runs the caching proxy (Squid) as one hardened container on the runner daemon. Started by
# runners-proxy.service, which loads /etc/gh-runners/runners.env into the environment.
# Installed as /usr/local/sbin/runners-proxy.sh.
#
# The proxy listens on PROXY_ADDR (an address on the runner daemon's docker0, default 172.31.0.1:3128),
# which is only reachable inside the `runners` network namespace: never from the shared WSL namespace
# or the LAN. It gets exactly four mounts and nothing else:
#   squid-cache   named volume   the cache (disposable)
#   squid-ssldb   named volume   Squid's generated leaf certificates (wiped on every CA activation)
#   the active CA generation, read-only      ca.key, ca.pem (see proxy/ca-rotate.sh)
#   that generation's hosts.txt, read-only   the hosts its CA permits, which are the hosts Squid decrypts
# No Docker socket, no host network, no capabilities.
#
# Optional: PROXY_CONTAINER_NAME, PROXY_CACHE_VOLUME, PROXY_SSLDB_VOLUME (defaults runners-proxy, squid-cache,
# squid-ssldb) and PROXY_CA_BASE. Only the rotation rehearsal sets them.
#
# Exit codes: 78 for configuration errors (the unit does not restart on those), otherwise whatever
# `docker run` returns.
set -euo pipefail

# The names below can be overridden for a throwaway second instance (the rotation rehearsal of
# scripts/accept-phase7.sh): its own container and volumes, never the live proxy's.
NAME=${PROXY_CONTAINER_NAME:-runners-proxy}
CACHE_VOLUME=${PROXY_CACHE_VOLUME:-squid-cache}
SSLDB_VOLUME=${PROXY_SSLDB_VOLUME:-squid-ssldb}
CA_BASE=${PROXY_CA_BASE:-/etc/gh-runners/proxy-ca}
# The `proxy` user and group inside the image (the Dockerfile asserts the UID at build time). The CA
# key is root:13 0640, so the group matters as much as the user.
CONTAINER_USER=${PROXY_CONTAINER_USER:-13:13}

die_config() {
  printf 'runners-proxy: error: %s\n' "$*" >&2
  exit 78
}

image=${PROXY_IMAGE:-}
addr=${PROXY_ADDR:-172.31.0.1:3128}
cache_mb=${PROXY_CACHE_MB:-40000}

[[ -n $image ]] || die_config 'PROXY_IMAGE is not set in /etc/gh-runners/runners.env'
[[ $image =~ @sha256:[0-9a-f]{64}$ ]] \
  || die_config 'PROXY_IMAGE must be pinned by digest: ghcr.io/<owner>/runner-proxy:<tag>@sha256:<digest>'
# An address on the runner daemon's docker0 (172.31.0.0/24), never all interfaces: the Squid
# configuration only admits clients from that network.
[[ $addr =~ ^172\.31\.0\.[0-9]{1,3}:[0-9]{1,5}$ ]] \
  || die_config "PROXY_ADDR must be 172.31.0.<n>:<port> on the runner daemon's docker0, got: $addr"
[[ $cache_mb =~ ^[1-9][0-9]{2,}$ ]] || die_config "PROXY_CACHE_MB must be a number of at least 100, got: $cache_mb"
for n in "$NAME" "$CACHE_VOLUME" "$SSLDB_VOLUME"; do
  [[ $n =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die_config "not a valid container or volume name: $n"
done

# One generation for both mounts, resolved once, so the key and the allowlist always belong together.
gen=$(readlink -f "$CA_BASE/active" 2>/dev/null || true)
[[ -n $gen && -d $gen ]] || die_config "no active proxy CA under $CA_BASE (sudo runners-proxy-ca.sh auto)"
for f in ca.pem ca.key hosts.txt; do
  [[ -r $gen/$f ]] || die_config "$gen/$f is missing or not readable (sudo runners-proxy-ca.sh status)"
done
# The CA key is root:13 0640. Anything that lets others read it is a mistake worth stopping for.
[[ $(stat -c %a "$gen/ca.key") =~ 0$ ]] || die_config "$gen/ca.key is accessible to others: chmod 0640"

printf 'runners-proxy: starting %s on %s (%s), CA %s\n' "$NAME" "$addr" "$image" "$(basename "$gen")"
exec docker run --rm --name "$NAME" \
  --label gh-runners.proxy=1 \
  --user "$CONTAINER_USER" --read-only --cap-drop ALL --security-opt no-new-privileges \
  --memory 1g --pids-limit 256 \
  --tmpfs "/run/squid:uid=${CONTAINER_USER%%:*}" \
  -e "PROXY_CACHE_MB=$cache_mb" \
  -v "$CACHE_VOLUME:/var/spool/squid" \
  -v "$SSLDB_VOLUME:/var/lib/squid/ssl_db" \
  -v "$gen:/etc/squid/ca:ro" \
  -v "$gen/hosts.txt:/etc/squid/allowlist/hosts.txt:ro" \
  -p "$addr:3128" \
  "$image"
