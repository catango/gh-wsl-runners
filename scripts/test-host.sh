#!/usr/bin/env bash
# Tests for the Phase 4 host scripts: host/runners-mirror.sh, host/runners-prune.sh and the mirror
# part of install.sh (configure_mirror). No Docker and no systemd: `docker` and `systemctl` are
# stubs placed first on PATH. Run: scripts/test-host.sh   (also part of scripts/lint.sh all)
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

STUBS=$T/bin LOG=$T/log
mkdir -p "$STUBS" "$LOG"
export PATH="$STUBS:$PATH"
export STUB_LOG=$LOG

# --- stubs ------------------------------------------------------------------------------------
# docker: state comes from files in $STUB_LOG, everything it is called with is recorded.
#   inspect.map     lines "REF ID": what `docker image inspect REF` answers
#   images.list     lines "ID REPO:TAG": what `docker image ls` prints
#   busy.list       targets `docker image rm` refuses (in use)
#   mirror.image    the image of the running runners-mirror container
cat >"$STUBS/docker" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_LOG/docker.calls"
case "${1:-} ${2:-}" in
  'info '*) exit "${DOCKER_INFO_RC:-0}" ;;
  'image inspect')
    ref=${*: -1}
    awk -v r="$ref" '$1 == r { print $2; found = 1 } END { exit !found }' "$STUB_LOG/inspect.map" 2>/dev/null
    ;;
  'image ls') cat "$STUB_LOG/images.list" 2>/dev/null || true ;;
  'image rm')
    ! grep -qxF "${3:-}" "$STUB_LOG/busy.list" 2>/dev/null
    ;;
  'inspect '*) cat "$STUB_LOG/mirror.image" 2>/dev/null ;;
  'run '*) printf '%s\n' "$@" >"$STUB_LOG/docker.run.argv" ;;
  *) exit 0 ;;
esac
EOF
cat >"$STUBS/systemctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_LOG/systemctl.calls"
if [[ ${1:-} == is-active ]]; then
  [[ -f $STUB_LOG/state.${*: -1} ]]
else
  exit 0
fi
EOF
chmod +x "$STUBS/docker" "$STUBS/systemctl"

# --- harness ----------------------------------------------------------------------------------
PASS=0 FAIL=0 rc=0 out=''
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
check() {
  local desc=$1
  shift
  if "$@"; then pass "$desc"; else fail "$desc"; fi
}
has() { grep -qF -- "$2" "$1" 2>/dev/null; }
lacks() { ! grep -qF -- "$2" "$1" 2>/dev/null; }
rc_is() { [[ $rc == "$1" ]]; }
out_has() { grep -qF -- "$1" <<<"$out"; }
reset() { rm -rf "$LOG"; mkdir -p "$LOG"; }
run() {
  rc=0
  out=$("$@" 2>&1) || rc=$?
}

DIGEST=$(printf '%064d' 7)
OTHER=$(printf '%064d' 8)
MIRROR_REF=docker.io/library/registry:3.1.3@sha256:$DIGEST
RUNNER_REF=ghcr.io/o/runner-ubuntu-26.04:2026.12.15@sha256:$(printf '%064d' 1)

# --- host/runners-mirror.sh -------------------------------------------------------------------
echo 'host/runners-mirror.sh'
MIRROR=$ROOT/host/runners-mirror.sh
reset
run env -u MIRROR_IMAGE -u MIRROR_ADDR "$MIRROR"
check 'no MIRROR_IMAGE: exit 78' rc_is 78
check 'and it starts no container' lacks "$LOG/docker.calls" 'run'
reset
run env MIRROR_IMAGE=docker.io/library/registry:3.1.3 "$MIRROR"
check 'an image without a digest: exit 78' rc_is 78
check 'and the message says it must be pinned' out_has 'pinned by digest'
reset
run env MIRROR_IMAGE="$MIRROR_REF" MIRROR_ADDR=0.0.0.0:5000 "$MIRROR"
check 'listening on all interfaces is refused (78)' rc_is 78
reset
run env MIRROR_IMAGE="$MIRROR_REF" MIRROR_ADDR=localhost:5000 "$MIRROR"
check 'a malformed MIRROR_ADDR is refused (78)' rc_is 78
reset
run env MIRROR_IMAGE="$MIRROR_REF" "$MIRROR"
argv=$LOG/docker.run.argv
check 'a pinned image starts the container' rc_is 0
check 'it is published on the docker0 address by default' has "$argv" '172.31.0.1:5000:5000'
check 'the cache data is on the named volume' has "$argv" 'runners-mirror-data:/var/lib/registry'
check 'Docker Hub is the upstream' has "$argv" 'REGISTRY_PROXY_REMOTEURL=https://registry-1.docker.io'
check 'the pinned image is the last argument' test "$(tail -n 1 "$argv")" = "$MIRROR_REF"
check 'it is removed on exit and not privileged' bash -c "grep -qx -- '--rm' '$argv' && ! grep -q -- 'privileged' '$argv'"
check 'it cannot gain privileges and has limits' bash -c "grep -qx -- 'no-new-privileges' '$argv' && grep -qx -- '--memory' '$argv'"
reset
run env MIRROR_IMAGE="$MIRROR_REF" MIRROR_ADDR=172.31.0.1:5050 "$MIRROR"
check 'MIRROR_ADDR sets the published port' has "$argv" '172.31.0.1:5050:5000'

# --- host/runners-prune.sh --------------------------------------------------------------------
echo 'host/runners-prune.sh'
PRUNE=$ROOT/host/runners-prune.sh
# prune_state: the runner and mirror images present, plus stale images, a dangling one and a busy one.
prune_state() {
  reset
  printf '%s sha256:runner\n%s sha256:mirror\n' "$RUNNER_REF" "$MIRROR_REF" >"$LOG/inspect.map"
  cat >"$LOG/images.list" <<'EOL'
sha256:runner ghcr.io/o/runner-ubuntu-26.04:2026.12.15
sha256:mirror docker.io/library/registry:3.1.3
sha256:old ghcr.io/o/runner-ubuntu-26.04:2026.12.01
sha256:local runner-test:local
sha256:dangling <none>:<none>
sha256:busy docker.io/library/alpine:3.23
EOL
  printf 'docker.io/library/alpine:3.23\n' >"$LOG/busy.list"
}
ran_prune() { grep -q '^image ls' "$STUB_LOG/docker.calls" 2>/dev/null; }
removed() { grep -qxF "image rm $1" "$LOG/docker.calls"; }
export -f ran_prune 2>/dev/null || true
prune() { run env RUNNER_IMAGE="$RUNNER_REF" MIRROR_IMAGE="$MIRROR_REF" "$@" "$PRUNE"; }
prune_state
run env -u RUNNER_IMAGE "$PRUNE"
check 'without RUNNER_IMAGE it refuses (78) and removes nothing' bash -c "[[ $rc == 78 ]] && ! grep -q 'image rm' '$LOG/docker.calls' 2>/dev/null"
prune_state
run env DOCKER_INFO_RC=1 RUNNER_IMAGE="$RUNNER_REF" "$PRUNE"
check 'an unreachable daemon is exit 1' rc_is 1
prune_state
prune env
check 'the run succeeds' rc_is 0
check 'the pinned runner image is kept' bash -c "ran_prune && ! grep -qx 'image rm ghcr.io/o/runner-ubuntu-26.04:2026.12.15' '$LOG/docker.calls'"
check 'the mirror image is kept' bash -c "ran_prune && ! grep -qx 'image rm docker.io/library/registry:3.1.3' '$LOG/docker.calls'"
check 'an older runner image is removed' removed ghcr.io/o/runner-ubuntu-26.04:2026.12.01
check 'a local test image is removed' removed runner-test:local
check 'a dangling image is removed by its ID' removed sha256:dangling
check 'an image in use is left (the removal fails, the run does not)' bash -c "grep -qx 'image rm docker.io/library/alpine:3.23' '$LOG/docker.calls' && [[ $rc == 0 ]]"
check 'removals are never forced' bash -c "ran_prune && ! grep -E 'image rm .*(-f|--force)|rmi' '$LOG/docker.calls'"
check 'docker image prune is not used' bash -c "ran_prune && ! grep -q 'image prune' '$LOG/docker.calls'"
check 'unused anonymous volumes are pruned, never named ones' bash -c "grep -qx 'volume prune -f' '$LOG/docker.calls' && ! grep -E 'volume prune.*(-a|--all)' '$LOG/docker.calls'"
check 'only containers older than 24 h are pruned' has "$LOG/docker.calls" 'container prune -f --filter until=24h'
prune_state
prune env PRUNE_DRY_RUN=1
check 'a dry run lists what would go' out_has 'would remove image runner-test:local'
check 'and removes nothing' bash -c "ran_prune && ! grep -qE 'image rm|prune' '$LOG/docker.calls'"
prune_state
run env RUNNER_IMAGE="$RUNNER_REF" "$PRUNE"
check 'without MIRROR_IMAGE the registry image is not protected' removed docker.io/library/registry:3.1.3
check 'but the runner image still is' bash -c "ran_prune && ! grep -qx 'image rm ghcr.io/o/runner-ubuntu-26.04:2026.12.15' '$LOG/docker.calls'"
prune_state
: >"$LOG/inspect.map"
prune env
check 'a runner image that is not present yet does not stop the run' rc_is 0

# --- install.sh configure_mirror --------------------------------------------------------------
echo 'install.sh (configure_mirror, with stub systemctl and docker)'
mconf() { printf '%s\n' "$@" >"$T/runners.env"; }
cm() { ( . "$ROOT/install.sh"; RUNNERS_ENV=$T/runners.env MIRROR_UNIT_CHANGED=${CHANGED:-0}; configure_mirror ); }
mirror_started() { grep -qx 'start runners-mirror.service' "$LOG/systemctl.calls" 2>/dev/null; }
mirror_restarted() { grep -qx 'restart runners-mirror.service' "$LOG/systemctl.calls" 2>/dev/null; }
mirror_enabled() { grep -qx 'enable runners-mirror.service' "$LOG/systemctl.calls" 2>/dev/null; }
reset; rm -f "$T/runners.env"
run cm
check 'without runners.env only the prune timer is enabled' bash -c "grep -qx 'enable runners-prune.timer' '$LOG/systemctl.calls' && grep -qx 'start runners-prune.timer' '$LOG/systemctl.calls' && ! grep -q 'runners-mirror' '$LOG/systemctl.calls'"
reset; mconf GITHUB_OWNER=o
run cm
check 'MIRROR_IMAGE unset: the mirror is not enabled or started' bash -c "[[ $rc == 0 ]]"
check 'and nothing is started for it' bash -c "! grep -q 'runners-mirror' '$LOG/systemctl.calls'"
reset; mconf "MIRROR_IMAGE=docker.io/library/registry:3.1.3"
run cm
check 'an unpinned MIRROR_IMAGE keeps the mirror disabled' bash -c "! grep -q 'runners-mirror' '$LOG/systemctl.calls'"
check 'and says why' out_has 'pinned'
reset; mconf "MIRROR_IMAGE=$MIRROR_REF"
run cm
check 'a pinned MIRROR_IMAGE enables and starts the mirror' bash -c "$(declare -f mirror_enabled mirror_started); LOG='$LOG'; mirror_enabled && mirror_started"
reset; mconf "MIRROR_IMAGE=\"$MIRROR_REF\""
run cm
check 'quotes around the value are accepted' bash -c "$(declare -f mirror_started); LOG='$LOG'; mirror_started"
reset; mconf "MIRROR_IMAGE=$MIRROR_REF"; echo active >"$LOG/state.runners-mirror.service"; printf '%s\n' "$MIRROR_REF" >"$LOG/mirror.image"
run cm
check 'a running mirror with the same image is left alone' bash -c "$(declare -f mirror_started mirror_restarted); LOG='$LOG'; ! mirror_started && ! mirror_restarted"
reset; mconf "MIRROR_IMAGE=$MIRROR_REF"; echo active >"$LOG/state.runners-mirror.service"; printf 'docker.io/library/registry:3.1.2@sha256:%s\n' "$OTHER" >"$LOG/mirror.image"
run cm
check 'a running mirror with another image is restarted' bash -c "$(declare -f mirror_restarted); LOG='$LOG'; mirror_restarted"
reset; mconf "MIRROR_IMAGE=$MIRROR_REF"; echo active >"$LOG/state.runners-mirror.service"; printf '%s\n' "$MIRROR_REF" >"$LOG/mirror.image"
CHANGED=1 run cm
check 'a changed unit restarts the running mirror and reloads systemd' bash -c "$(declare -f mirror_restarted); LOG='$LOG'; mirror_restarted && grep -qx daemon-reload '$LOG/systemctl.calls'"
unset CHANGED

echo
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
((FAIL == 0))
