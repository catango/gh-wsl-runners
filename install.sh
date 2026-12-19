#!/usr/bin/env bash
# Idempotent deploy of the runner host into the gh-runners distro.
# Run as root from a checkout of this repository:  sudo ./install.sh
#
# Scope so far: network namespace, Docker Engine, runner daemon config (Phase 1); slot scripts,
# the gh-runner@.service template and enabling slots 1..SLOT_COUNT (Phase 3); the registry mirror
# and the weekly prune timer (Phase 4); the proxy CA tooling, its timer and the proxy service (Phase 7).
# Phase 6 (demand-based assignment): the dispatcher unit, started when RUNNER_REPOS is set and at
# least one slot is dynamic (ASSIGNMENT=dynamic in runners.env or its slot-N.env).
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
# jq and openssl are used by the slot scripts (JWT signing, JSON handling).
BASE_PACKAGES=(ca-certificates curl gnupg iproute2 iptables jq openssl util-linux)

# Slots. Config lives outside this repository, in /etc/gh-runners (root only).
CONFIG_DIR=/etc/gh-runners
RUNNERS_ENV=$CONFIG_DIR/runners.env
SLOT_LIB_DIR=/usr/local/lib/gh-runners
# Proxy CA tooling (Phase 7).
PROXY_ALLOWLIST=$CONFIG_DIR/proxy/hosts.txt
PROXY_CA_BASE=$CONFIG_DIR/proxy-ca
PROXY_CA_SCRIPT=/usr/local/sbin/runners-proxy-ca.sh
PROXY_DEFAULT_CACHE_MB=40000
# GITHUB_REPO is not in the list: a static slot needs it (checked per slot), a dynamic one does not.
# Slots are only started when all of these are set (values are not validated beyond the image pin
# and the key file: the slot scripts do that and refuse loudly).
SLOT_REQUIRED_SETTINGS=(GITHUB_OWNER GITHUB_APP_ID GITHUB_APP_INSTALLATION_ID
  GITHUB_APP_KEY_FILE RUNNER_LABELS RUNNER_NAME_PREFIX RUNNER_IMAGE SLOT_CPUS SLOT_MEMORY)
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

# apt_retry CMD...: runs an apt-get command, and again after a pause when it fails. Ubuntu mirrors
# sometimes serve an index that is being replaced ("File has unexpected size ... Mirror sync in
# progress?"); a few minutes later the same command works. apt is idempotent, so a repeat is safe.
# Tunables (environment, mainly for tests): APT_ATTEMPTS (default 4), APT_RETRY_SLEEP (default 30 s,
# multiplied by the attempt number).
apt_retry() {
  local attempts=${APT_ATTEMPTS:-4} pause=${APT_RETRY_SLEEP:-30} n=1
  until "$@"; do
    if ((n >= attempts)); then
      printf 'error: %s failed %d times\n' "$*" "$n" >&2
      return 1
    fi
    log "apt-get failed (attempt $n of $attempts); retrying in $((pause * n)) s"
    sleep "$((pause * n))"
    n=$((n + 1))
  done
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
    apt_retry apt-get update -qq
    apt_retry env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}"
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
  apt_retry apt-get update -qq
  apt-mark unhold "${DOCKER_PACKAGES[@]}" >/dev/null 2>&1 || true
  # The package starts dockerd right away, inside the namespace thanks to the drop-in.
  apt_retry env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --allow-downgrades \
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

# env_value NAME: the last NAME=value in runners.env, with one pair of quotes removed. The file is
# in systemd EnvironmentFile syntax and is never sourced.
env_value_in() {
  sed -n "s/^$2=//p" "$1" | tail -n 1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"
}
env_value() { env_value_in "$RUNNERS_ENV" "$1"; }

# slot_value N NAME: NAME as slot N would see it: slot-N.env wins over runners.env (an empty value
# counts as unset). Empty when neither sets it.
slot_value() {
  local v=''
  if [[ -f $CONFIG_DIR/slot-$1.env ]]; then v=$(env_value_in "$CONFIG_DIR/slot-$1.env" "$2"); fi
  [[ -n $v ]] || v=$(env_value "$2")
  printf '%s' "$v"
}

# Slot scripts and the unit template. A separate flag from UNITS_CHANGED on purpose: that one makes
# install.sh restart dockerd, which would kill every running job. A new slot unit only needs a
# daemon-reload; running slots pick it up when they restart after their job.
install_slot_files() {
  SLOT_UNIT_CHANGED=0
  DISPATCHER_UNIT_CHANGED=0
  DISPATCHER_CODE_CHANGED=0
  install -d -o root -g root -m 0700 "$CONFIG_DIR"
  local script name
  for script in "$REPO_DIR"/slots/lib/*.sh; do
    name=$(basename "$script")
    if sync_file "$script" "$SLOT_LIB_DIR/$name" 755; then
      # The dispatcher runs for days and loads these once: a running one needs a restart.
      case $name in dispatcher.sh | common.sh | app-token.sh) DISPATCHER_CODE_CHANGED=1 ;; *) ;; esac
    fi
  done
  if sync_file "$REPO_DIR/slots/systemd/gh-runner@.service" /etc/systemd/system/gh-runner@.service 644; then
    SLOT_UNIT_CHANGED=1
  fi
  if sync_file "$REPO_DIR/host/systemd/runners-dispatcher.service" /etc/systemd/system/runners-dispatcher.service 644; then
    DISPATCHER_UNIT_CHANGED=1
  fi
}

# Enables and starts slots 1..SLOT_COUNT (default 3) once runners.env is complete, and disables
# slots above the count. Never restarts a running slot: it would kill its job.
configure_slots() {
  ((SLOT_UNIT_CHANGED == 0 && DISPATCHER_UNIT_CHANGED == 0)) || systemctl daemon-reload
  SLOTS_READY=0
  DYNAMIC_SLOTS=0
  if [[ ! -f $RUNNERS_ENV ]]; then
    log "no $RUNNERS_ENV yet: slots stay disabled (see docs/slots.md)"
    return
  fi
  local count name value n unit state missing=()
  count=$(env_value SLOT_COUNT)
  count=${count:-3}
  [[ $count =~ ^[0-9]+$ ]] || die "SLOT_COUNT in $RUNNERS_ENV must be a number, got: $count"
  for name in "${SLOT_REQUIRED_SETTINGS[@]}"; do
    [[ -n $(env_value "$name") ]] || missing+=("$name")
  done
  # Phase 6: every slot is static (needs its repository) or dynamic (needs RUNNER_REPOS).
  for ((n = 1; n <= count; n++)); do
    value=$(slot_value "$n" ASSIGNMENT)
    case ${value:-static} in
      static) [[ -n $(slot_value "$n" GITHUB_REPO) ]] || missing+=("GITHUB_REPO (slot $n is static: set it, or ASSIGNMENT=dynamic)") ;;
      dynamic)
        DYNAMIC_SLOTS=$((DYNAMIC_SLOTS + 1))
        [[ -n $(env_value RUNNER_REPOS) ]] || missing+=("RUNNER_REPOS (slot $n is dynamic)")
        ;;
      *) missing+=("ASSIGNMENT of slot $n must be static or dynamic, got: $value") ;;
    esac
  done
  value=$(env_value RUNNER_IMAGE)
  if [[ -n $value && ! $value =~ @sha256:[0-9a-f]{64}$ ]]; then
    missing+=('RUNNER_IMAGE (must be pinned: ...@sha256:<digest>)')
  fi
  value=$(env_value GITHUB_APP_KEY_FILE)
  if [[ -n $value && ! -f $value ]]; then
    missing+=("GITHUB_APP_KEY_FILE ($value does not exist)")
  elif [[ -n $value && ! $(stat -c %a "$value") =~ ^[0-7]00$ ]]; then
    # Same rule as app-token.sh, which refuses such a key at runtime (exit 78).
    missing+=("GITHUB_APP_KEY_FILE ($value must not be accessible to group or others: chmod 600)")
  fi
  if ((${#missing[@]} > 0)); then
    log "slots not started; fix $RUNNERS_ENV first: ${missing[*]}"
    return
  fi
  SLOTS_READY=1

  for ((n = 1; n <= count; n++)); do
    unit="gh-runner@$n.service"
    systemctl enable "$unit" >/dev/null 2>&1
    state=$(systemctl is-active "$unit" || true)
    case $state in
      active | activating) ;;
      *)
        log "starting $unit (was: $state)"
        systemctl reset-failed "$unit" 2>/dev/null || true
        systemctl start "$unit"
        ;;
    esac
  done

  # Slots above the count (the count was lowered): stop them for good. This ends their job.
  while read -r unit _; do
    n=${unit#gh-runner@}
    n=${n%.service}
    if [[ $n =~ ^[0-9]+$ ]] && ((n > count)); then
      log "disabling $unit (SLOT_COUNT=$count)"
      systemctl disable --now "$unit" >/dev/null 2>&1 || true
    fi
  done < <(systemctl list-unit-files 'gh-runner@*.service' --state=enabled --no-legend 2>/dev/null || true)
}

# Phase 6 dispatcher: enabled and started only when the slots are ready, RUNNER_REPOS lists valid
# names and at least one slot is dynamic; disabled again when no slot is dynamic any more (it would
# only poll for nobody). A restart (changed unit or code) is harmless: the snapshot disappears and
# dynamic slots wait for the next poll; running jobs are not affected.
configure_dispatcher() {
  local repos unit=runners-dispatcher.service
  repos=$(env_value RUNNER_REPOS)
  if ((SLOTS_READY == 0)); then
    log 'dispatcher: slots are not ready (see above); it stays as it is'
    return
  fi
  if ((DYNAMIC_SLOTS == 0)); then
    if systemctl is-enabled --quiet "$unit" 2>/dev/null; then
      log 'no slot is dynamic any more: disabling runners-dispatcher.service'
      systemctl disable --now "$unit" >/dev/null 2>&1 || true
    fi
    return
  fi
  if [[ ! $repos =~ ^[[:space:]]*\*[[:space:]]*$ && ! $repos =~ ^[[:space:]]*[A-Za-z0-9._-]+([[:space:]]*,[[:space:]]*[A-Za-z0-9._-]+)*[[:space:]]*$ ]]; then
    log 'RUNNER_REPOS must be * or a comma separated list of repository names; the dispatcher stays as it is'
    return
  fi
  systemctl enable "$unit" >/dev/null 2>&1
  if ! systemctl is-active --quiet "$unit"; then
    log "starting $unit"
    systemctl reset-failed "$unit" 2>/dev/null || true
    systemctl start "$unit"
    return
  fi
  if ((DISPATCHER_UNIT_CHANGED || DISPATCHER_CODE_CHANGED)); then
    log "restarting $unit (changed unit or code)"
    systemctl restart "$unit"
  fi
}

# Mirror and prune files. Own flag again (not UNITS_CHANGED): these units need a daemon-reload,
# never a dockerd restart.
install_mirror_files() {
  MIRROR_UNIT_CHANGED=0
  local pair src dest mode
  for pair in \
    'host/runners-mirror.sh /usr/local/sbin/runners-mirror.sh 755' \
    'host/runners-prune.sh /usr/local/sbin/runners-prune.sh 755' \
    'host/systemd/runners-mirror.service /etc/systemd/system/runners-mirror.service 644' \
    'host/systemd/runners-prune.service /etc/systemd/system/runners-prune.service 644' \
    'host/systemd/runners-prune.timer /etc/systemd/system/runners-prune.timer 644'; do
    read -r src dest mode <<<"$pair"
    if sync_file "$REPO_DIR/$src" "$dest" "$mode"; then MIRROR_UNIT_CHANGED=1; fi
  done
}

# Enables the weekly prune timer, and enables and starts the mirror once MIRROR_IMAGE is set and
# pinned by digest. A running mirror is restarted when its unit changed or it runs another image
# than MIRROR_IMAGE: that only interrupts the cache (the inner daemons fall back to Docker Hub).
configure_mirror() {
  ((MIRROR_UNIT_CHANGED == 0)) || systemctl daemon-reload
  systemctl enable runners-prune.timer >/dev/null 2>&1
  systemctl start runners-prune.timer
  if [[ ! -f $RUNNERS_ENV ]]; then
    log "no $RUNNERS_ENV yet: the mirror stays disabled (see docs/mirror.md)"
    return
  fi
  local image running
  image=$(env_value MIRROR_IMAGE)
  if [[ -z $image ]]; then
    log 'MIRROR_IMAGE is not set in runners.env: the mirror stays disabled (see docs/mirror.md)'
    return
  fi
  if [[ ! $image =~ @sha256:[0-9a-f]{64}$ ]]; then
    log 'MIRROR_IMAGE must be pinned: ...@sha256:<digest>; the mirror stays disabled'
    return
  fi
  systemctl enable runners-mirror.service >/dev/null 2>&1
  if ! systemctl is-active --quiet runners-mirror.service; then
    log 'starting runners-mirror.service'
    systemctl reset-failed runners-mirror.service 2>/dev/null || true
    systemctl start runners-mirror.service
    return
  fi
  running=$(docker inspect --format '{{.Config.Image}}' runners-mirror 2>/dev/null || true)
  if ((MIRROR_UNIT_CHANGED)) || [[ $running != "$image" ]]; then
    log 'restarting runners-mirror.service (changed unit or image)'
    systemctl restart runners-mirror.service
  fi
}

# The allowlist is copied once; after that the local file is the one in use (a local edit survives).
install_proxy_allowlist() {
  install -d -o root -g root -m 0755 "$(dirname "$PROXY_ALLOWLIST")"
  if [[ ! -f $PROXY_ALLOWLIST ]]; then
    install -o root -g root -m 0644 "$REPO_DIR/proxy/allowlist/hosts.txt" "$PROXY_ALLOWLIST"
    log "installed $PROXY_ALLOWLIST (the hosts the proxy decrypts and caches; see docs/proxy.md)"
  elif ! cmp -s "$REPO_DIR/proxy/allowlist/hosts.txt" "$PROXY_ALLOWLIST"; then
    log "note: $PROXY_ALLOWLIST differs from proxy/allowlist/hosts.txt in this checkout; the local file is used"
  fi
}

# Proxy CA tooling (Phase 7). Own flag, like the mirror: a daemon-reload, never a dockerd restart.
install_proxy_ca_files() {
  PROXY_CA_UNIT_CHANGED=0
  local pair src dest mode
  for pair in \
    'proxy/ca-rotate.sh /usr/local/sbin/runners-proxy-ca.sh 755' \
    'host/systemd/runners-proxy-ca.service /etc/systemd/system/runners-proxy-ca.service 644' \
    'host/systemd/runners-proxy-ca.timer /etc/systemd/system/runners-proxy-ca.timer 644'; do
    read -r src dest mode <<<"$pair"
    if sync_file "$REPO_DIR/$src" "$dest" "$mode"; then PROXY_CA_UNIT_CHANGED=1; fi
  done
  install_proxy_allowlist
}

# Enables the daily CA timer and issues the first CA, once PROXY_IMAGE is set and pinned: a host that
# does not use the proxy gets no CA key. Later rotation steps are left to the timer, so a deploy never
# activates a CA (which restarts the proxy). A failure here must not stop the rest of the deploy.
configure_proxy_ca() {
  ((PROXY_CA_UNIT_CHANGED == 0)) || systemctl daemon-reload
  if [[ ! -f $RUNNERS_ENV ]]; then
    log "no $RUNNERS_ENV yet: the proxy CA is not issued (see docs/proxy.md)"
    return
  fi
  local image
  image=$(env_value PROXY_IMAGE)
  if [[ -z $image ]]; then
    log 'PROXY_IMAGE is not set in runners.env: no proxy CA is issued'
    return
  fi
  if [[ ! $image =~ @sha256:[0-9a-f]{64}$ ]]; then
    log 'PROXY_IMAGE must be pinned: ...:<tag>@sha256:<digest>; no proxy CA is issued'
    return
  fi
  systemctl enable runners-proxy-ca.timer >/dev/null 2>&1
  systemctl start runners-proxy-ca.timer
  if [[ ! -L $PROXY_CA_BASE/active ]]; then
    log 'issuing the proxy CA'
    "$PROXY_CA_SCRIPT" auto || log "warning: the first CA issue failed; see: sudo $PROXY_CA_SCRIPT status"
  fi
}

# Proxy service script and unit (Phase 7). Own flag again: a daemon-reload, never a dockerd restart.
install_proxy_files() {
  PROXY_UNIT_CHANGED=0
  local pair src dest mode
  for pair in \
    'host/runners-proxy.sh /usr/local/sbin/runners-proxy.sh 755' \
    'host/systemd/runners-proxy.service /etc/systemd/system/runners-proxy.service 644'; do
    read -r src dest mode <<<"$pair"
    if sync_file "$REPO_DIR/$src" "$dest" "$mode"; then PROXY_UNIT_CHANGED=1; fi
  done
}

# warn_proxy_disk CACHE_MB: the cache lives on the runner daemon's data root, on the gh-runners virtual
# disk. Warns when the free space is below the cache size plus 20 %; never stops the install.
warn_proxy_disk() {
  local cache_mb=$1 root avail_mb need_mb
  root=$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)
  [[ -n $root && -d $root ]] || root=/var/lib/docker
  avail_mb=$(df -Pk "$root" 2>/dev/null | awk 'NR == 2 { print int($4 / 1024) }')
  [[ $avail_mb =~ ^[0-9]+$ ]] || {
    log "warning: cannot determine the free space at $root"
    return 0
  }
  need_mb=$((cache_mb + cache_mb / 5))
  if ((avail_mb < need_mb)); then
    log "warning: $avail_mb MB free at $root, but the proxy cache (PROXY_CACHE_MB=$cache_mb) plus 20 % wants $need_mb MB; lower PROXY_CACHE_MB in runners.env or free disk space"
  fi
}

# Enables and starts the proxy once PROXY_IMAGE is set and pinned and an active CA exists. A running
# proxy is restarted when its unit changed or it runs another image than PROXY_IMAGE: that only
# interrupts the cache (jobs started meanwhile run uncached).
configure_proxy() {
  ((PROXY_UNIT_CHANGED == 0)) || systemctl daemon-reload
  if [[ ! -f $RUNNERS_ENV ]]; then
    log "no $RUNNERS_ENV yet: the proxy stays disabled (see docs/proxy.md)"
    return
  fi
  local image cache_mb running
  image=$(env_value PROXY_IMAGE)
  if [[ -z $image ]]; then
    log 'PROXY_IMAGE is not set in runners.env: the proxy stays disabled'
    return
  fi
  if [[ ! $image =~ @sha256:[0-9a-f]{64}$ ]]; then
    log 'PROXY_IMAGE must be pinned: ...:<tag>@sha256:<digest>; the proxy stays disabled'
    return
  fi
  if [[ ! -L $PROXY_CA_BASE/active ]]; then
    log "no active proxy CA under $PROXY_CA_BASE: the proxy stays disabled (sudo $PROXY_CA_SCRIPT status)"
    return
  fi
  cache_mb=$(env_value PROXY_CACHE_MB)
  cache_mb=${cache_mb:-$PROXY_DEFAULT_CACHE_MB}
  if [[ ! $cache_mb =~ ^[1-9][0-9]{2,}$ ]]; then
    log "PROXY_CACHE_MB must be a number of at least 100, got: $cache_mb; the proxy stays disabled"
    return
  fi
  warn_proxy_disk "$cache_mb"
  systemctl enable runners-proxy.service >/dev/null 2>&1
  if ! systemctl is-active --quiet runners-proxy.service; then
    log 'starting runners-proxy.service'
    systemctl reset-failed runners-proxy.service 2>/dev/null || true
    systemctl start runners-proxy.service
    return
  fi
  running=$(docker inspect --format '{{.Config.Image}}' runners-proxy 2>/dev/null || true)
  if ((PROXY_UNIT_CHANGED)) || [[ $running != "$image" ]]; then
    log 'restarting runners-proxy.service (changed unit or image)'
    systemctl restart runners-proxy.service
  fi
}

main() {
  check_host
  TMP=$(mktemp -d)
  trap cleanup EXIT

  install_base_packages
  install_host_files
  install_slot_files
  install_mirror_files
  install_proxy_ca_files
  install_proxy_files
  start_netns

  # Remember whether dockerd was already running before the package install could start it.
  local was_active=0
  if systemctl is-active --quiet docker.service; then was_active=1; fi

  install_docker
  check_docker_unit
  start_docker "$was_active"
  configure_mirror
  configure_proxy_ca
  configure_proxy
  configure_slots
  configure_dispatcher

  log 'install complete (Phases 1, 3 and 4, Phase 7 CA tooling and proxy service, Phase 6 dispatcher when a slot is dynamic)'
  printf '    dockerd network namespace: %s\n' \
    "$(ip netns identify "$(systemctl show docker.service -p MainPID --value)" 2>/dev/null || echo 'unknown')"
  printf '    docker %s\n' "$(docker version --format '{{.Server.Version}}' 2>/dev/null || echo 'unreachable')"
  printf '    next: sudo scripts/check-phase1.sh, then see docs/slots.md and docs/mirror.md, and run sudo scripts/check-phase3.sh and scripts/check-phase4.sh, and scripts/check-phase6.sh when a slot is dynamic\n'
}

# Sourcing this file (scripts/test-slots.sh does) defines the functions without deploying anything.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
