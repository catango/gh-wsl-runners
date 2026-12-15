#!/usr/bin/env bash
# Provisions a fresh Ubuntu 26.04 WSL distro as the runner host. Run as root inside the new distro;
# gh-runners.cmd streams this file in and calls it:
#   bootstrap-distro.sh provision [REPO_URL]   wsl.conf, admin user, git, optional clone
#   bootstrap-distro.sh needs-password          exit 0 when the admin user has no password yet
# Idempotent. Docker and the runner stack are installed later by install.sh.
set -euo pipefail

ADMIN_USER=runneradmin
CLONE_NAME=gh-wsl-runners
PACKAGES=(ca-certificates git sudo)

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

install_packages() {
  local missing=() pkg
  for pkg in "${PACKAGES[@]}"; do
    [[ $(dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null || true) == installed ]] \
      || missing+=("$pkg")
  done
  if ((${#missing[@]} > 0)); then
    log "installing packages: ${missing[*]}"
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}"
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
  local url=$1 dest=/home/$ADMIN_USER/$CLONE_NAME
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

case "${1:-}" in
  provision) provision "${2:-}" ;;
  needs-password) needs_password ;;
  *)
    echo "usage: $0 provision [REPO_URL] | needs-password" >&2
    exit 2
    ;;
esac
