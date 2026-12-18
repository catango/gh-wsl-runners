#!/usr/bin/env bash
# Lint entry point, used locally and by .github/workflows/lint.yml.
# Usage: scripts/lint.sh [all|shell|json|units|actions|docker|test]   (default: all)
# Tools: shellcheck, jq, systemd-analyze, actionlint, hadolint (install locally with `mise install`).
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

STAGE=''
cleanup() {
  [[ -z $STAGE ]] || rm -rf "$STAGE"
}
trap cleanup EXIT

# Tracked and new (untracked, not ignored) files matching the given pathspecs.
list_files() {
  git ls-files -z --cached --others --exclude-standard -- "$@"
}

need() {
  command -v "$1" >/dev/null 2>&1 || {
    printf 'error: %s not found\n' "$1" >&2
    exit 2
  }
}

lint_shell() {
  need shellcheck
  local files=()
  mapfile -d '' files < <(list_files '*.sh')
  echo "shellcheck: ${#files[@]} files"
  shellcheck -x "${files[@]}"
}

lint_json() {
  need jq
  local files=() f
  mapfile -d '' files < <(list_files '*.json')
  echo "jq: ${#files[@]} files"
  for f in "${files[@]}"; do
    jq empty "$f"
  done
}

# Units are verified in a staged root that mirrors the installed layout, so ExecStart= paths
# resolve. docker.service is a stub; it only exists so the drop-in has something to attach to.
lint_units() {
  need systemd-analyze
  STAGE=$(mktemp -d)
  install -D -m 755 host/runners-netns.sh "$STAGE/usr/local/sbin/runners-netns.sh"
  install -D -m 644 host/systemd/runners-netns.service "$STAGE/etc/systemd/system/runners-netns.service"
  install -D -m 644 host/systemd/docker.service.d/netns.conf \
    "$STAGE/etc/systemd/system/docker.service.d/netns.conf"
  install -D -m 755 /dev/null "$STAGE/usr/bin/dockerd"
  install -D -m 755 /dev/null "$STAGE/usr/bin/nsenter"
  install -D -m 755 /dev/null "$STAGE/usr/bin/docker"
  local script
  for script in slots/lib/*.sh; do
    install -D -m 755 "$script" "$STAGE/usr/local/lib/gh-runners/$(basename "$script")"
  done
  install -D -m 644 slots/systemd/gh-runner@.service "$STAGE/etc/systemd/system/gh-runner@.service"
  install -D -m 644 host/systemd/runners-dispatcher.service "$STAGE/etc/systemd/system/runners-dispatcher.service"
  install -D -m 755 host/runners-mirror.sh "$STAGE/usr/local/sbin/runners-mirror.sh"
  install -D -m 755 host/runners-prune.sh "$STAGE/usr/local/sbin/runners-prune.sh"
  local unit
  install -D -m 755 proxy/ca-rotate.sh "$STAGE/usr/local/sbin/runners-proxy-ca.sh"
  install -D -m 755 host/runners-proxy.sh "$STAGE/usr/local/sbin/runners-proxy.sh"
  for unit in runners-mirror.service runners-prune.service runners-prune.timer \
    runners-proxy-ca.service runners-proxy-ca.timer runners-proxy.service; do
    install -D -m 644 "host/systemd/$unit" "$STAGE/etc/systemd/system/$unit"
  done
  # Empty stand-ins for the targets that default dependencies and [Install] sections name.
  local target
  for target in sysinit basic shutdown multi-user network network-online timers; do
    # Not empty: systemd treats a zero-size unit file as masked.
    mkdir -p "$STAGE/etc/systemd/system"
    printf '[Unit]\nDescription=stub %s\n' "$target" >"$STAGE/etc/systemd/system/$target.target"
  done
  printf '[Service]\nExecStart=/usr/bin/dockerd\n' >"$STAGE/etc/systemd/system/docker.service"
  echo 'systemd-analyze verify: runners-netns.service, docker.service (+ drop-in), gh-runner@1.service, dispatcher, mirror, prune, proxy CA and proxy units'
  systemd-analyze verify --root="$STAGE" \
    /etc/systemd/system/runners-netns.service \
    /etc/systemd/system/docker.service \
    /etc/systemd/system/gh-runner@1.service \
    /etc/systemd/system/runners-dispatcher.service \
    /etc/systemd/system/runners-mirror.service \
    /etc/systemd/system/runners-prune.service \
    /etc/systemd/system/runners-prune.timer \
    /etc/systemd/system/runners-proxy-ca.service \
    /etc/systemd/system/runners-proxy-ca.timer \
    /etc/systemd/system/runners-proxy.service
}

# Unit tests of the slot scripts, the mirror and prune scripts and the proxy scripts (stubbed curl, docker and
# systemctl; no network, no Docker).
lint_test() {
  scripts/test-slots.sh
  scripts/test-dispatcher.sh
  scripts/test-host.sh
  scripts/test-proxy.sh
  scripts/test-image-entrypoint.sh
}

lint_docker() {
  need hadolint
  local files=()
  mapfile -d '' files < <(list_files '*Dockerfile')
  echo "hadolint: ${#files[@]} files"
  ((${#files[@]} == 0)) || hadolint "${files[@]}"
}

lint_actions() {
  need actionlint
  local files=()
  mapfile -d '' files < <(list_files '.github/workflows/*.yml' 'examples/*/.github/workflows/*.yml')
  echo "actionlint: ${#files[@]} files"
  actionlint "${files[@]}"
}

# This repository is public: its own workflows must never target self-hosted runners.
lint_policy() {
  local files=()
  mapfile -d '' files < <(list_files '.github/workflows/*.yml' '.github/workflows/*.yaml')
  echo "policy: no self-hosted runners in ${#files[@]} workflow(s)"
  if ((${#files[@]} > 0)) && grep -nEi 'self-hosted|wsl-ubuntu' -- "${files[@]}"; then
    echo 'error: workflows in this public repo must use GitHub-hosted runners only' >&2
    return 1
  fi
}

case "${1:-all}" in
  shell) lint_shell ;;
  json) lint_json ;;
  units) lint_units ;;
  docker) lint_docker ;;
  test) lint_test ;;
  actions)
    lint_actions
    lint_policy
    ;;
  all)
    lint_shell
    lint_json
    lint_units
    lint_docker
    lint_test
    lint_actions
    lint_policy
    ;;
  *)
    echo "usage: $0 [all|shell|json|units|actions|docker|test]" >&2
    exit 2
    ;;
esac
