#!/usr/bin/env bash
# Container entrypoint: start the inner dockerd, wait for it, then run the Actions runner.
#
#   entrypoint.sh            run the runner with the JIT config from $JITCONFIG
#   entrypoint.sh CMD ARGS   start dockerd, then run CMD as the runner user (manual tests)
#
# Requirements, checked below with a clear message each:
#   - started as root, with --privileged
#   - /var/lib/docker on a real filesystem (an anonymous volume), not on the container's overlayfs
set -euo pipefail

RUNNER_HOME=/home/runner
RUNNER_DIR=$RUNNER_HOME/actions-runner
DOCKER_INIT=/usr/libexec/docker/docker-init
DOCKERD_LOG=/var/log/dockerd.log
DOCKERD_TIMEOUT=${DOCKERD_TIMEOUT:-60}

log() { printf 'entrypoint: %s\n' "$*" >&2; }
die() {
  log "error: $*"
  exit 1
}

# cgroup v2: dockerd creates child cgroups under the container's own cgroup. The kernel forbids
# that while processes sit in the cgroup itself ("no internal processes"), so move everything into
# a child first, then delegate the controllers. Same approach as the upstream docker:dind image.
setup_cgroup_v2() {
  local root=/sys/fs/cgroup pid pids controller err
  [[ -f $root/cgroup.controllers ]] || return 0
  mkdir -p "$root/init" 2>/dev/null \
    || die "$root is read-only: start the container with --privileged"
  # Read the whole list before moving anything: streaming cgroup.procs while processes leave it
  # makes the reader skip entries, and any process left behind makes delegation fail with EBUSY.
  pids=$(<"$root/cgroup.procs")
  for pid in $pids; do
    echo "$pid" >"$root/init/cgroup.procs" 2>/dev/null || true
  done
  for controller in $(<"$root/cgroup.controllers"); do
    err=$({ echo "+$controller" >"$root/cgroup.subtree_control"; } 2>&1) \
      || log "warning: could not delegate cgroup controller $controller: ${err##*: }"
  done
}

# Docker's overlay storage drivers cannot sit on top of overlayfs, and silently falling back to a slower
# driver would hide the mistake.
check_docker_root() {
  local fstype
  mkdir -p /var/lib/docker
  fstype=$(stat -f -c %T /var/lib/docker || true)
  [[ -n $fstype ]] || die 'cannot determine the filesystem of /var/lib/docker'
  [[ $fstype != overlayfs ]] \
    || die '/var/lib/docker is on overlayfs: start the container with an anonymous volume (-v /var/lib/docker)'
}

# Phase 7: the host mounts the local proxy CA certificates read-only into PROXY_TRUST_DIR and sets the
# proxy variables (slot-run.sh, "proxied mode"). Trust them before anything makes a TLS connection.
# NODE_EXTRA_CA_CERTS points at the bundle written here. Any failure turns the proxy off for this
# container (degraded mode: the job runs uncached) instead of failing the slot: the proxy is an
# optimisation, never a dependency.
PROXY_TRUST_DIR=${PROXY_TRUST_DIR:-/run/proxy-trust}
PROXY_CA_BUNDLE=${PROXY_CA_BUNDLE:-/etc/ssl/gh-runners-proxy-ca.pem}
CA_STORE_DIR=${CA_STORE_DIR:-/usr/local/share/ca-certificates}
# Variables set by the host for proxied mode, and the ones dockerd must never inherit: it would
# otherwise send its registry pulls through the proxy, which does not serve the mirror's traffic.
PROXY_VARS=(HTTP_PROXY HTTPS_PROXY http_proxy https_proxy NO_PROXY no_proxy
  SSL_CERT_FILE REQUESTS_CA_BUNDLE PIP_CERT CARGO_HTTP_CAINFO NODE_EXTRA_CA_CERTS)

install_proxy_trust() {
  local crt n=0 name
  : >"$PROXY_CA_BUNDLE" || return 1
  for crt in "$PROXY_TRUST_DIR"/*.crt; do
    [[ -f $crt ]] || continue
    # Only a parseable certificate, never an arbitrary file, enters the trust store.
    openssl x509 -in "$crt" -noout 2>/dev/null || return 1
    name=$(basename "$crt" .crt)
    [[ $name =~ ^[A-Za-z0-9._-]+$ ]] || return 1
    openssl x509 -in "$crt" >"$CA_STORE_DIR/gh-runners-proxy-$name.crt" || return 1
    openssl x509 -in "$crt" >>"$PROXY_CA_BUNDLE" || return 1
    n=$((n + 1))
  done
  ((n > 0)) || return 1
  update-ca-certificates >/dev/null 2>&1 || return 1
  log "proxy: trusting $n local CA certificate(s) from $PROXY_TRUST_DIR"
}

setup_proxy() {
  local var
  [[ -d $PROXY_TRUST_DIR ]] || return 0
  if install_proxy_trust; then
    return 0
  fi
  log "warning: cannot install the proxy CA certificates from $PROXY_TRUST_DIR; running without the proxy (uncached)"
  for var in "${PROXY_VARS[@]}"; do unset "$var"; done
}

start_dockerd() {
  local pid i v unset_vars=()
  for v in "${PROXY_VARS[@]}"; do unset_vars+=(-u "$v"); done
  # JITCONFIG must not leak into dockerd's environment, and neither must the proxy variables.
  env -u JITCONFIG "${unset_vars[@]}" dockerd >"$DOCKERD_LOG" 2>&1 &
  pid=$!
  for ((i = 0; i < DOCKERD_TIMEOUT * 2; i++)); do
    if ! kill -0 "$pid" 2>/dev/null; then
      tail -n 40 "$DOCKERD_LOG" >&2 || true
      die 'dockerd exited during startup'
    fi
    if docker info >/dev/null 2>&1; then
      log "dockerd is up (pid $pid)"
      return 0
    fi
    sleep 0.5
  done
  tail -n 40 "$DOCKERD_LOG" >&2 || true
  die "dockerd did not become ready within ${DOCKERD_TIMEOUT}s"
}

# scripts/test-image-entrypoint.sh sources this file to test the functions above: stop here then.
if [[ ${BASH_SOURCE[0]} != "$0" ]]; then
  return 0
fi

# As PID 1 the runner would not reap orphaned processes (job steps leave zombies behind).
# Re-execute behind docker-init (tini, shipped with docker-ce) unless the container runs with --init.
if [[ $$ -eq 1 && -x $DOCKER_INIT ]]; then
  exec "$DOCKER_INIT" -- "$0" "$@"
fi

[[ $EUID -eq 0 ]] || die 'must start as root: it starts dockerd, then drops to the runner user'
if (($# == 0)); then
  [[ -n ${JITCONFIG:-} ]] || die 'JITCONFIG is not set (pass it with --env-file)'
fi

setup_cgroup_v2
check_docker_root
setup_proxy
start_dockerd

cd "$RUNNER_DIR"
# setpriv drops to the runner user with its supplementary groups (docker). env fixes the variables
# that still describe root, and removes the JIT config from the environment the runner inherits.
as_runner=(setpriv --reuid=runner --regid=runner --init-groups
  env -u JITCONFIG HOME="$RUNNER_HOME" USER=runner LOGNAME=runner)

if (($# > 0)); then
  exec "${as_runner[@]}" "$@"
fi
exec "${as_runner[@]}" ./run.sh --jitconfig "$JITCONFIG"
