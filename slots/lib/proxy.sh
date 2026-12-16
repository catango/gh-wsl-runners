#!/usr/bin/env bash
# Library, sourced by slot-run.sh and scripts/accept-phase7.sh: decides proxied or degraded mode for
# one runner container (Phase 7, docs/design/caching-proxy.md). Needs `log` (common.sh) and, in the
# environment, RUNNER_IMAGE and optionally PROXY_ENABLED PROXY_ADDR PROXY_NO_PROXY PROXY_CA_BASE.
#   RUNNERS_NETNS overrides the namespace path (tests only).
# Calling proxy_setup fills the array proxy_opts with the `docker run` arguments (empty: degraded or
# off). It never fails the caller.
# Phase 7 caching proxy. Proxied mode needs all of: PROXY_ENABLED=true, a runner image that handles the
# local CA (label gh-runners.proxy-trust=1), certificates in the trust directory, and a proxy that accepts
# a TCP connection. Anything else is degraded mode: a warning in the journal and a job without proxy
# settings. A broken or absent proxy must never stop a slot, so nothing here can fail the script.
# Fills proxy_opts for `docker run`. The probe runs inside the `runners` network namespace: the proxy is
# published on the runner daemon's docker0 (172.31.0.1), which this shared namespace cannot reach.
# shellcheck disable=SC2034  # proxy_opts is read by the sourcing script
PROXY_TRUST_MOUNT=/run/proxy-trust
PROXY_CA_BUNDLE_IN_CONTAINER=/etc/ssl/gh-runners-proxy-ca.pem
proxy_opts=()
proxy_degraded() {
  log "warning: caching proxy not used, this job runs uncached ($1)"
  proxy_opts=()
  return 0
}
proxy_setup() {
  local addr=${PROXY_ADDR:-172.31.0.1:3128} netns=${RUNNERS_NETNS:-/run/netns/runners}
  local trust=${PROXY_CA_BASE:-/etc/gh-runners/proxy-ca}/trust label bundle=/etc/ssl/certs/ca-certificates.crt
  [[ ${PROXY_ENABLED:-false} == true ]] || return 0
  [[ $addr =~ ^[A-Za-z0-9.-]+:[0-9]{1,5}$ ]] || { proxy_degraded 'PROXY_ADDR is not host:port'; return 0; }
  if ! label=$(docker image inspect --format '{{ index .Config.Labels "gh-runners.proxy-trust" }}' "$RUNNER_IMAGE" 2>/dev/null); then
    docker pull --quiet "$RUNNER_IMAGE" >/dev/null 2>&1 || true
    label=$(docker image inspect --format '{{ index .Config.Labels "gh-runners.proxy-trust" }}' "$RUNNER_IMAGE" 2>/dev/null) || label=''
  fi
  [[ $label == 1 ]] || { proxy_degraded 'the runner image lacks the label gh-runners.proxy-trust=1'; return 0; }
  compgen -G "$trust/*.crt" >/dev/null || { proxy_degraded "no CA certificate in $trust"; return 0; }
  # The $0 and $1 belong to the inner shell, which gets host and port as arguments.
  # shellcheck disable=SC2016
  if ! nsenter --net="$netns" -- timeout 3 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "${addr%:*}" "${addr##*:}" 2>/dev/null; then
    proxy_degraded "no proxy answers at $addr"
    return 0
  fi
  proxy_opts=(-v "$trust:$PROXY_TRUST_MOUNT:ro"
    -e "HTTP_PROXY=http://$addr" -e "HTTPS_PROXY=http://$addr"
    -e "http_proxy=http://$addr" -e "https_proxy=http://$addr"
    -e "NO_PROXY=${PROXY_NO_PROXY:-}" -e "no_proxy=${PROXY_NO_PROXY:-}"
    -e "SSL_CERT_FILE=$bundle" -e "REQUESTS_CA_BUNDLE=$bundle" -e "PIP_CERT=$bundle"
    -e "CARGO_HTTP_CAINFO=$bundle" -e "NODE_EXTRA_CA_CERTS=$PROXY_CA_BUNDLE_IN_CONTAINER")
  log "caching proxy in use at $addr"
}
