#!/usr/bin/env bash
# Provisions a fresh Ubuntu 26.04 WSL distro as the runner host. Run as root inside the new distro;
# gh-runners.cmd streams this file in and calls it:
#   bootstrap-distro.sh provision [REPO_URL]   wsl.conf, package upgrade, unattended upgrades, admin user,
#                                              git, optional clone
#   bootstrap-distro.sh needs-password          exit 0 when the admin user has no password yet
#   bootstrap-distro.sh wait-systemd [SECONDS]  wait until systemd has finished booting
#   bootstrap-distro.sh install-env             runners.env from stdin to /etc/gh-runners (0600)
#   bootstrap-distro.sh install-key             the GitHub App key from stdin (0600, checked, never printed)
#   bootstrap-distro.sh deploy                  git pull, install.sh and the check scripts
# Idempotent. Docker and the runner stack are installed by install.sh (the deploy step).
set -euo pipefail

ADMIN_USER=runneradmin
CLONE_NAME=gh-wsl-runners
# openssl checks the App key before it is installed.
PACKAGES=(ca-certificates git sudo openssl unattended-upgrades)
# The next three can be overridden for tests.
CONFIG_DIR=${GH_RUNNERS_CONFIG_DIR:-/etc/gh-runners}
CHECKOUT=${GH_RUNNERS_CHECKOUT:-/home/$ADMIN_USER/$CLONE_NAME}
APT_CONF_DIR=${GH_RUNNERS_APT_CONF_DIR:-/etc/apt/apt.conf.d}
TMPFILE=''

log() { printf '==> %s\n' "$*"; }
die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

check_host() {
  [[ $EUID -eq 0 ]] || die 'must run as root'
  [[ -r /etc/os-release ]] || die '/etc/os-release not found'
  local id version_id
  id=$(. /etc/os-release && printf '%s' "${ID:-}")
  version_id=$(. /etc/os-release && printf '%s' "${VERSION_ID:-}")
  [[ $id == ubuntu && $version_id == 26.04 ]] \
    || die "expected Ubuntu 26.04, found ${id:-unknown} ${version_id:-unknown}"
}

# systemd is required by the runner stack; the default user is the admin account.
# Takes effect when the distro restarts (gh-runners.cmd terminates it after provisioning).
write_wsl_conf() {
  local tmp
  tmp=$(mktemp)
  cat >"$tmp" <<EOF
[boot]
systemd=true

[user]
default=$ADMIN_USER
EOF
  if [[ -f /etc/wsl.conf ]] && cmp -s "$tmp" /etc/wsl.conf; then
    rm -f "$tmp"
    return
  fi
  if [[ -f /etc/wsl.conf ]]; then
    cp -a /etc/wsl.conf /etc/wsl.conf.bak
    log 'previous /etc/wsl.conf saved as /etc/wsl.conf.bak'
  fi
  install -o root -g root -m 644 "$tmp" /etc/wsl.conf
  rm -f "$tmp"
  log 'wrote /etc/wsl.conf'
}

# apt_retry CMD...: runs an apt-get command, and again after a pause when it fails (the same helper
# as in install.sh: this file is streamed in alone, so it cannot source it). Ubuntu mirrors
# sometimes serve an index that is being replaced; a few minutes later the same command works.
# APT_ATTEMPTS (default 4) and APT_RETRY_SLEEP (default 30 s, times the attempt number) override.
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

install_packages() {
  local missing=() pkg
  for pkg in "${PACKAGES[@]}"; do
    [[ $(dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null || true) == installed ]] \
      || missing+=("$pkg")
  done
  if ((${#missing[@]} > 0)); then
    log "installing packages: ${missing[*]}"
    apt_retry apt-get update -qq
    apt_retry env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}"
  fi
}

# Brings the installed packages up to date. Packages on hold (Docker Engine and containerd, held
# by install.sh) stay where they are, so the pinned versions are never moved here. Config files
# that were changed locally are kept. Runs on every setup, when the distro restarts right after.
upgrade_system() {
  log 'upgrading installed packages (apt-get full-upgrade; held packages stay)'
  apt_retry apt-get update -qq
  apt_retry env DEBIAN_FRONTEND=noninteractive apt-get full-upgrade -y -qq \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold
}

# write_if_changed DEST: stdin becomes DEST (root, 0644) unless it already has that content.
write_if_changed() {
  local dest=$1 new
  new=$(mktemp)
  cat >"$new"
  if [[ -f $dest ]] && cmp -s "$new" "$dest"; then
    rm -f "$new"
    return 0
  fi
  install -D -m 0644 "$new" "$dest"
  rm -f "$new"
  log "wrote $dest"
}

# Daily security updates through unattended-upgrades. Its packaged defaults (50unattended-upgrades)
# allow only the Ubuntu security pockets; the Docker repo is not among them. The drop-in below
# also blacklists Docker and containerd, and never reboots (there is no reboot in WSL).
configure_unattended_upgrades() {
  write_if_changed "$APT_CONF_DIR/20auto-upgrades" <<'CONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
CONF
  write_if_changed "$APT_CONF_DIR/52gh-runners-unattended-upgrades" <<'CONF'
// Managed by gh-wsl-runners (host/bootstrap-distro.sh). Docker is pinned by install.sh.
Unattended-Upgrade::Package-Blacklist {
  "docker-ce";
  "docker-ce-cli";
  "containerd.io";
};
Unattended-Upgrade::Automatic-Reboot "false";
CONF
  # The package enables its timers; on a distro that is already running make sure of it.
  if [[ -d /run/systemd/system ]]; then
    systemctl enable apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 \
      || log 'warning: could not enable apt-daily timers'
  fi
}

ensure_admin_user() {
  if id -u "$ADMIN_USER" >/dev/null 2>&1; then
    log "user $ADMIN_USER exists"
  else
    useradd --create-home --shell /bin/bash "$ADMIN_USER"
    log "created user $ADMIN_USER (no password yet)"
  fi
  usermod -aG sudo "$ADMIN_USER"
}

# clone_repo URL: clone the public repository into the admin user's home, as that user.
clone_repo() {
  local url=$1 dest=$CHECKOUT
  if [[ -z $url ]]; then
    log "no repository URL given: clone it yourself into ~/$CLONE_NAME (docs/windows-host-setup.md)"
    return
  fi
  [[ $url == https://* ]] || die 'repository URL must start with https://'
  if [[ -d $dest/.git ]]; then
    log "checkout exists: ~/$CLONE_NAME (update it with git pull)"
    return
  fi
  [[ ! -e $dest ]] || die "$dest exists but is not a git checkout"
  log "cloning into ~/$CLONE_NAME"
  runuser -u "$ADMIN_USER" -- env HOME="/home/$ADMIN_USER" git clone --quiet -- "$url" "$dest"
}

provision() {
  local url=${1:-}
  check_host
  write_wsl_conf
  install_packages
  upgrade_system
  configure_unattended_upgrades
  ensure_admin_user
  clone_repo "$url"
  log 'provisioning done'
}

# Exit 0 when the admin user still needs a password (none set, locked, or user missing).
needs_password() {
  local state
  state=$(passwd -S "$ADMIN_USER" 2>/dev/null | awk '{print $2}' || true)
  [[ $state != P ]]
}

require_root() {
  [[ $EUID -eq 0 || ${GH_RUNNERS_ALLOW_NONROOT:-0} == 1 ]] || die 'must run as root'
}

# After `wsl --terminate` the next start boots systemd. install.sh needs it up.
wait_systemd() {
  local state
  state=$(timeout "${1:-180}" systemctl is-system-running --wait 2>/dev/null) || true
  case $state in
    running | degraded) log "systemd is $state" ;;
    *) die "systemd is not up (state: ${state:-unknown}); is boot.systemd=true in /etc/wsl.conf and has the distro been restarted?" ;;
  esac
}

# Files edited on Windows carry a UTF-8 BOM and CRLF line ends: remove both. Reads stdin.
normalize() { sed -e '1s/^\xEF\xBB\xBF//' -e 's/\r$//'; }

# stage_input: stdin, normalized, into a 0600 temp file inside the config directory (same
# filesystem, so the final install is atomic). Sets TMPFILE; removed on exit.
stage_input() {
  require_root
  install -d -m 0700 "$CONFIG_DIR"
  TMPFILE=$(umask 077 && mktemp "$CONFIG_DIR/.incoming.XXXXXX")
  trap 'rm -f "$TMPFILE"' EXIT
  normalize >"$TMPFILE"
  [[ -s $TMPFILE ]] || die 'the input is empty'
}

# install_env: runners.env from stdin. Only line numbers are reported, never line contents.
# systemd EnvironmentFile syntax: NAME=value lines and own-line comments, no trailing comments.
install_env() {
  stage_input
  local n=0 settings=0 line dest=$CONFIG_DIR/runners.env
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    [[ -z ${line//[[:space:]]/} || $line =~ ^[[:space:]]*# ]] && continue
    settings=$((settings + 1))
    [[ $line =~ ^[A-Z_][A-Z0-9_]*= ]] || die "runners.env line $n is neither NAME=value nor a comment"
    [[ $line != *' #'* && $line != *$'\t#'* ]] \
      || die "runners.env line $n has a trailing comment: systemd does not allow them, put it on its own line"
    [[ $line != 'GITHUB_OWNER=your-user' ]] || die "runners.env line $n still has the example value for GITHUB_OWNER"
  done <"$TMPFILE"
  ((settings > 0)) || die 'the input has no NAME=value settings'
  if [[ -f $dest ]] && ! cmp -s "$TMPFILE" "$dest"; then
    install -m 0600 "$dest" "$dest.bak"
    log "previous runners.env saved as runners.env.bak"
  fi
  install -m 0600 "$TMPFILE" "$dest"
  log "installed $dest (0600)"
}

# key_path: where the App key goes: GITHUB_APP_KEY_FILE from runners.env, which must be inside the
# config directory; /etc/gh-runners/app.pem without it. The file is parsed, never sourced.
key_path() {
  local p=''
  if [[ -f $CONFIG_DIR/runners.env ]]; then
    p=$(sed -n 's/^GITHUB_APP_KEY_FILE=//p' "$CONFIG_DIR/runners.env" | tail -n 1 | tr -d '\r' \
      | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/")
  fi
  p=${p:-$CONFIG_DIR/app.pem}
  [[ $p == "$CONFIG_DIR"/* && $p != *..* ]] \
    || die "GITHUB_APP_KEY_FILE must be a path inside $CONFIG_DIR, got: $p"
  printf '%s' "$p"
}

# install_key: the GitHub App private key from stdin. It is checked with openssl and installed
# 0600. Nothing of its content is ever printed.
install_key() {
  command -v openssl >/dev/null 2>&1 || die 'openssl is not installed (run provision first)'
  local dest
  dest=$(key_path)
  stage_input
  openssl rsa -check -noout -in "$TMPFILE" >/dev/null 2>&1 \
    || die 'the input is not a valid RSA private key (the .pem downloaded from the GitHub App settings)'
  install -m 0600 "$TMPFILE" "$dest"
  log "installed the App key at $dest (0600, not displayed)"
}

# run_check SCRIPT: runs one check script of the checkout; failures are counted, not fatal.
CHECK_FAILED=0
run_check() {
  log "running $1"
  if ! bash "$CHECKOUT/scripts/$1"; then
    CHECK_FAILED=$((CHECK_FAILED + 1))
  fi
}

# deploy: update the checkout, run install.sh, then the check scripts. Exit 3 when install.sh
# worked but a check script reported failures.
deploy() {
  require_root
  [[ -d $CHECKOUT/.git ]] || die "no checkout at $CHECKOUT: run setup with the repository URL"
  log 'updating the checkout (git pull)'
  runuser -u "$ADMIN_USER" -- env HOME="/home/$ADMIN_USER" git -C "$CHECKOUT" pull --ff-only --quiet \
    || die 'git pull failed (local changes in the checkout, or it is not on a branch that tracks the remote)'
  log 'running install.sh'
  (cd "$CHECKOUT" && ./install.sh) || die 'install.sh failed (output above)'
  run_check check-phase1.sh
  # Slots and the mirror have checks once their settings exist.
  if [[ -f $CONFIG_DIR/runners.env ]]; then
    run_check check-phase3.sh
    if grep -q '^MIRROR_IMAGE=.' "$CONFIG_DIR/runners.env"; then run_check check-phase4.sh; fi
  fi
  if ((CHECK_FAILED > 0)); then
    log "install.sh finished, but $CHECK_FAILED check script(s) reported failures (output above)"
    exit 3
  fi
  log 'install.sh finished and all checks passed'
}

# Sourced by the tests: only run the subcommand when executed.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  case "${1:-}" in
    provision) provision "${2:-}" ;;
    needs-password) needs_password ;;
    wait-systemd) wait_systemd "${2:-}" ;;
    install-env) install_env ;;
    install-key) install_key ;;
    deploy) deploy ;;
    *)
      echo "usage: $0 provision [REPO_URL] | needs-password | wait-systemd [SECONDS] | install-env | install-key | deploy" >&2
      exit 2
      ;;
  esac
fi
