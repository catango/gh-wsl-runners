#!/usr/bin/env bash
# Idempotent deploy of the runner host into the gh-runners distro.
# Run as root from a checkout of this repository:  sudo ./install.sh
#
# Phase 1 scope: network namespace, Docker Engine, runner daemon config.
# Later phases (slots, mirror, prune timer) extend this file.
set -euo pipefail

# --- Pins -------------------------------------------------------------------
# Docker's apt repo for Ubuntu 26.04 (resolute). Releases were at least 14 days old when chosen.
# To change: edit these, run install.sh again (it unholds, installs and holds the packages).
DOCKER_CE_VERSION='5:29.10.1-1~ubuntu.26.04~resolute'
CONTAINERD_VERSION='2.4.2-4~ubuntu.26.04~resolute'
# Fingerprint of Docker's apt signing key. The downloaded key is rejected unless it matches.
DOCKER_KEY_FPR='9DC858229FC7DD38854AE2D88D81803C0EBFCD88'
DOCKER_KEY_URL='https://download.docker.com/linux/ubuntu/gpg'
DOCKER_REPO_URL='https://download.docker.com/linux/ubuntu'
DOCKER_SUITE='resolute'

# util-linux provides nsenter, which puts dockerd into the runners network namespace.
BASE_PACKAGES=(ca-certificates curl gnupg iproute2 iptables util-linux)
# The packaged dockerd command line. host/systemd/docker.service.d/netns.conf repeats it behind
# nsenter, so a package that changes it must not be picked up silently.
EXPECTED_DOCKER_EXECSTART='ExecStart=/usr/bin/dockerd -H fd:// --containerd=/run/containerd/containerd.sock'
DOCKER_PACKAGES=(docker-ce docker-ce-cli containerd.io)

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=''

log() { printf '==> %s\n' "$*"; }
die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  [[ -z $TMP ]] || rm -rf "$TMP"
}

check_host() {
  [[ $EUID -eq 0 ]] || die 'run as root: sudo ./install.sh'
  [[ -r /etc/os-release ]] || die '/etc/os-release not found'
  local id version_id pretty
  id=$(. /etc/os-release && printf '%s' "${ID:-}")
  version_id=$(. /etc/os-release && printf '%s' "${VERSION_ID:-}")
  pretty=$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-unknown}")
  [[ $id == ubuntu && $version_id == 26.04 ]] || die "expected Ubuntu 26.04, found: $pretty"
  [[ $(dpkg --print-architecture) == amd64 ]] || die 'only amd64 is supported'
  [[ -d /run/systemd/system ]] || die 'systemd is not running; see docs/windows-host-setup.md (/etc/wsl.conf)'
}

# sync_file SRC DEST MODE
# Installs SRC to DEST (root:root) when DEST is missing, differs or has another mode.
# Returns 0 when it changed something, 1 when DEST was already up to date.
sync_file() {
  local src=$1 dest=$2 mode=$3
  if [[ -f $dest ]] && cmp -s "$src" "$dest" && [[ $(stat -c %a "$dest") == "$mode" ]]; then
    return 1
  fi
  install -D -o root -g root -m "$mode" "$src" "$dest"
  log "installed $dest"
}

pkg_version() {
  dpkg-query -W -f='${Version}' "$1" 2>/dev/null || true
}

pkg_installed() {
  [[ $(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null || true) == installed ]]
}

install_base_packages() {
  local missing=() pkg
  for pkg in "${BASE_PACKAGES[@]}"; do
    pkg_installed "$pkg" || missing+=("$pkg")
  done
  if ((${#missing[@]} > 0)); then
    log "installing base packages: ${missing[*]}"
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}"
  fi
}

# Host files: netns script and unit, the dockerd drop-in, and the runner daemon config.
# Sets NETNS_SCRIPT_CHANGED, UNITS_CHANGED and DAEMON_CONFIG_CHANGED (0/1).
install_host_files() {
  NETNS_SCRIPT_CHANGED=0
  UNITS_CHANGED=0
  DAEMON_CONFIG_CHANGED=0

  if sync_file "$REPO_DIR/host/runners-netns.sh" /usr/local/sbin/runners-netns.sh 755; then
    NETNS_SCRIPT_CHANGED=1
  fi
  if sync_file "$REPO_DIR/host/systemd/runners-netns.service" \
    /etc/systemd/system/runners-netns.service 644; then
    UNITS_CHANGED=1
  fi
  if sync_file "$REPO_DIR/host/systemd/docker.service.d/netns.conf" \
    /etc/systemd/system/docker.service.d/netns.conf 644; then
    UNITS_CHANGED=1
  fi
  if sync_file "$REPO_DIR/host/docker/daemon.json" /etc/docker/daemon.json 644; then
    DAEMON_CONFIG_CHANGED=1
  fi
}

start_netns() {
  ((UNITS_CHANGED == 0)) || systemctl daemon-reload
  systemctl enable runners-netns.service >/dev/null
  if systemctl is-active --quiet runners-netns.service; then
    # Already up. Re-apply a changed script directly: restarting the unit would restart dockerd.
    if ((NETNS_SCRIPT_CHANGED)); then
      log 're-applying network namespace setup'
      /usr/local/sbin/runners-netns.sh
    fi
  else
    log 'starting runners-netns.service'
    systemctl start runners-netns.service
  fi
}

setup_docker_repo() {
  local primary_fpr
  mkdir -m 0700 "$TMP/gnupg"
  curl -fsSL --proto '=https' --tlsv1.2 -o "$TMP/docker.asc" "$DOCKER_KEY_URL"
  # Accept only a key file holding exactly one primary key, with the pinned fingerprint.
  primary_fpr=$(GNUPGHOME="$TMP/gnupg" gpg --batch --show-keys --with-colons "$TMP/docker.asc" \
    | awk -F: '$1 == "pub" { want = 1; next } $1 == "fpr" && want { print $10; want = 0 }')
  [[ $primary_fpr == "$DOCKER_KEY_FPR" ]] \
    || die "Docker apt key fingerprint mismatch (got: ${primary_fpr:-none})"

  sync_file "$TMP/docker.asc" /etc/apt/keyrings/docker.asc 644 || true
  cat >"$TMP/docker.sources" <<EOF
Types: deb
URIs: $DOCKER_REPO_URL
Suites: $DOCKER_SUITE
Components: stable
Architectures: amd64
Signed-By: /etc/apt/keyrings/docker.asc
EOF
  sync_file "$TMP/docker.sources" /etc/apt/sources.list.d/docker.sources 644 || true
}

install_docker() {
  if [[ $(pkg_version docker-ce) == "$DOCKER_CE_VERSION" \
    && $(pkg_version docker-ce-cli) == "$DOCKER_CE_VERSION" \
    && $(pkg_version containerd.io) == "$CONTAINERD_VERSION" ]]; then
    log "Docker Engine already at pinned version ${DOCKER_CE_VERSION}"
    return
  fi
  setup_docker_repo
  log "installing Docker Engine ${DOCKER_CE_VERSION}, containerd ${CONTAINERD_VERSION}"
  apt-get update -qq
  apt-mark unhold "${DOCKER_PACKAGES[@]}" >/dev/null 2>&1 || true
  # The package starts dockerd right away, inside the namespace thanks to the drop-in.
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --allow-downgrades \
    "docker-ce=${DOCKER_CE_VERSION}" \
    "docker-ce-cli=${DOCKER_CE_VERSION}" \
    "containerd.io=${CONTAINERD_VERSION}"
  # No silent upgrades: Docker only changes when the pins above change.
  apt-mark hold "${DOCKER_PACKAGES[@]}" >/dev/null
}

check_docker_unit() {
  local fragment
  fragment=$(systemctl show docker.service -p FragmentPath --value)
  [[ -n $fragment && -r $fragment ]] || die 'cannot find the packaged docker.service'
  grep -qxF "$EXPECTED_DOCKER_EXECSTART" "$fragment" \
    || die "$fragment no longer has: $EXPECTED_DOCKER_EXECSTART
       Update host/systemd/docker.service.d/netns.conf and EXPECTED_DOCKER_EXECSTART together."
}

start_docker() {
  local was_active=$1
  systemctl enable docker.service docker.socket >/dev/null 2>&1
  if ! systemctl is-active --quiet docker.service; then
    log 'starting docker.service'
    systemctl start docker.service
  elif ((was_active && (UNITS_CHANGED || DAEMON_CONFIG_CHANGED))); then
    # This stops every running container on the runner daemon.
    log 'restarting docker.service to apply changed configuration'
    systemctl restart docker.service
  fi
}

main() {
  check_host
  TMP=$(mktemp -d)
  trap cleanup EXIT

  install_base_packages
  install_host_files
  start_netns

  # Remember whether dockerd was already running before the package install could start it.
  local was_active=0
  if systemctl is-active --quiet docker.service; then was_active=1; fi

  install_docker
  check_docker_unit
  start_docker "$was_active"

  log 'Phase 1 install complete'
  printf '    dockerd network namespace: %s\n' \
    "$(ip netns identify "$(systemctl show docker.service -p MainPID --value)" 2>/dev/null || echo 'unknown')"
  printf '    docker %s\n' "$(docker version --format '{{.Server.Version}}' 2>/dev/null || echo 'unreachable')"
  printf '    next: sudo scripts/check-phase1.sh\n'
}

main "$@"
