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
  'info '*)
    # `docker info --format '{{.DockerRootDir}}'` is how install.sh finds the runner daemon's data root
    [[ $* != *DockerRootDir* ]] || echo "$STUB_LOG/dockerroot"
    exit "${DOCKER_INFO_RC:-0}"
    ;;
  'image inspect')
    ref=${*: -1}
    awk -v r="$ref" '$1 == r { print $2; found = 1 } END { exit !found }' "$STUB_LOG/inspect.map" 2>/dev/null
    ;;
  'image ls') cat "$STUB_LOG/images.list" 2>/dev/null || true ;;
  'image rm')
    ! grep -qxF "${3:-}" "$STUB_LOG/busy.list" 2>/dev/null
    ;;
  'inspect '*)
    if [[ " $* " == *' runners-proxy '* ]]; then
      cat "$STUB_LOG/proxy.image" 2>/dev/null
    else
      cat "$STUB_LOG/mirror.image" 2>/dev/null
    fi
    ;;
  'run '*) printf '%s\n' "$@" >"$STUB_LOG/docker.run.argv" ;;
  *) exit 0 ;;
esac
EOF
cat >"$STUBS/systemctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_LOG/systemctl.calls"
case ${1:-} in
  is-active) [[ -f $STUB_LOG/state.${*: -1} ]] ;;
  is-system-running)
    echo "${SYSTEMD_STATE:-running}"
    [[ ${SYSTEMD_STATE:-running} == running ]]
    ;;
  *) exit 0 ;;
esac
EOF
# df: answers with STUB_DF_AVAIL_KB free space when that is set, otherwise the real df
cat >"$STUBS/df" <<'EOF'
#!/usr/bin/env bash
if [[ -n ${STUB_DF_AVAIL_KB:-} ]]; then
  printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/stub 999999999 1 %s 1%% /\n' "$STUB_DF_AVAIL_KB"
else
  exec /bin/df "$@"
fi
EOF
chmod +x "$STUBS/docker" "$STUBS/systemctl" "$STUBS/df"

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

# --- install.sh install_proxy_ca_files and configure_proxy_ca ----------------------------------
echo 'install.sh (install_proxy_allowlist, configure_proxy_ca, with stub systemctl)'
PROXY_REF=ghcr.io/o/runner-proxy:2026.12.16@sha256:$(printf '%064d' 9)
cat >"$STUBS/ca-script" <<'EOF2'
#!/usr/bin/env bash
printf 'ca-script %s\n' "$*" >>"$STUB_LOG/ca.calls"
exit "${CA_SCRIPT_RC:-0}"
EOF2
chmod +x "$STUBS/ca-script"
# pc: configure_proxy_ca with PROXY_CA_SCRIPT and PROXY_CA_BASE pointing into the test directory
pc() { ( . "$ROOT/install.sh"; RUNNERS_ENV=$T/runners.env PROXY_CA_UNIT_CHANGED=${CHANGED:-0} PROXY_CA_BASE=$T/proxy-ca PROXY_CA_SCRIPT=$STUBS/ca-script; configure_proxy_ca ); }
ca_timer_enabled() { grep -qx 'enable runners-proxy-ca.timer' "$LOG/systemctl.calls" 2>/dev/null; }
rm -rf "$T/proxy-ca"
reset; rm -f "$T/runners.env"
run pc
check 'without runners.env no CA is issued and no timer enabled' bash -c "[[ $rc == 0 && ! -e '$LOG/ca.calls' && ! -e '$LOG/systemctl.calls' ]]"
reset; mconf GITHUB_OWNER=o
run pc
check 'PROXY_IMAGE unset: no CA, no timer' bash -c "[[ $rc == 0 && ! -e '$LOG/ca.calls' ]] && ! grep -q 'proxy-ca' '$LOG/systemctl.calls' 2>/dev/null"
reset; mconf "PROXY_IMAGE=ghcr.io/o/runner-proxy:2026.12.16"
run pc
check 'an unpinned PROXY_IMAGE: no CA, and it says why' bash -c "[[ ! -e '$LOG/ca.calls' ]]" 
check 'with the reason in the output' out_has 'pinned'
reset; mconf "PROXY_IMAGE=$PROXY_REF"
run pc
check 'a pinned PROXY_IMAGE enables and starts the timer' bash -c "$(declare -f ca_timer_enabled); LOG='$LOG'; ca_timer_enabled && grep -qx 'start runners-proxy-ca.timer' '$LOG/systemctl.calls'"
check 'and issues the first CA through the script' bash -c "grep -qx 'ca-script auto' '$LOG/ca.calls'"
reset; mconf "PROXY_IMAGE=\"$PROXY_REF\""
run pc
check 'quotes around the value are accepted' bash -c "grep -qx 'ca-script auto' '$LOG/ca.calls'"
reset; mconf "PROXY_IMAGE=$PROXY_REF"; mkdir -p "$T/proxy-ca/gen/x"; ln -s gen/x "$T/proxy-ca/active"
run pc
check 'with an active CA a deploy does not touch the rotation' bash -c "[[ $rc == 0 && ! -e '$LOG/ca.calls' ]]"
rm -rf "$T/proxy-ca"
reset; mconf "PROXY_IMAGE=$PROXY_REF"
CA_SCRIPT_RC=1 run pc
check 'a failing first issue does not stop the deploy' bash -c "[[ $rc == 0 ]]"
check 'and the output tells what to run' out_has 'first CA issue failed'
reset; mconf "PROXY_IMAGE=$PROXY_REF"
CHANGED=1 run pc
check 'a changed unit is picked up with a daemon-reload' bash -c "grep -qx daemon-reload '$LOG/systemctl.calls'"
unset CHANGED
rm -rf "$T/proxy-ca"

# install_proxy_allowlist: copied once, a local edit survives. The root-only install options are
# stripped by a wrapper so the test runs without root.
pa() {
  (
    . "$ROOT/install.sh"
    install() {
      local a=()
      while (($#)); do
        case $1 in
          -o | -g) shift 2 ;;
          *)
            a+=("$1")
            shift
            ;;
        esac
      done
      command install "${a[@]}"
    }
    REPO_DIR=$T/repo PROXY_ALLOWLIST=$T/etc/proxy/hosts.txt
    install_proxy_allowlist
  )
}
rm -rf "${T:?}/repo" "${T:?}/etc"
mkdir -p "$T/repo/proxy/allowlist"
printf 'nodejs.org\nregistry.npmjs.org\n' >"$T/repo/proxy/allowlist/hosts.txt"
run pa
check 'the allowlist is copied when there is none' bash -c "[[ $rc == 0 ]] && cmp -s '$T/repo/proxy/allowlist/hosts.txt' '$T/etc/proxy/hosts.txt' && [[ \$(stat -c %a '$T/etc/proxy/hosts.txt') == 644 ]]"
run pa
check 'a second run says nothing and changes nothing' bash -c "[[ $rc == 0 && -z \"\$(printf %s '$out')\" ]]"
printf 'nodejs.org\nlocal.example.org\n' >"$T/etc/proxy/hosts.txt"
run pa
check 'a local allowlist is never overwritten' bash -c "grep -qx local.example.org '$T/etc/proxy/hosts.txt'"
check 'but the difference is announced' out_has 'differs from proxy/allowlist/hosts.txt'

# --- host/runners-proxy.sh --------------------------------------------------------------------
echo 'host/runners-proxy.sh'
PROXY=$ROOT/host/runners-proxy.sh
PROXY_REF=ghcr.io/o/runner-proxy:2026.12.16@sha256:$(printf '%064d' 9)
CAB=$T/proxy-ca-run
# make_ca MODE: an active CA generation with a key of the given file mode
make_ca() {
  rm -rf "$CAB"
  mkdir -p "$CAB/gen/abc123"
  : >"$CAB/gen/abc123/ca.pem"
  : >"$CAB/gen/abc123/ca.key"
  printf 'nodejs.org\n' >"$CAB/gen/abc123/hosts.txt"
  chmod "${1:-640}" "$CAB/gen/abc123/ca.key"
  ln -s gen/abc123 "$CAB/active"
}
pr() { run env "$@" PROXY_CA_BASE="$CAB" "$PROXY"; }
GEN=$(readlink -f "$CAB/gen/abc123" 2>/dev/null || echo "$CAB/gen/abc123")
make_ca
GEN=$(readlink -f "$CAB/active")
reset
pr -u PROXY_IMAGE
check 'no PROXY_IMAGE: exit 78 and no container' bash -c "[[ $rc == 78 ]] && ! grep -q '^run' '$LOG/docker.calls' 2>/dev/null"
reset
pr PROXY_IMAGE=ghcr.io/o/runner-proxy:2026.12.16
check 'an image without a digest is refused (78), saying it must be pinned' bash -c "[[ $rc == 78 ]]"
check 'with the reason' out_has 'pinned by digest'
for addr in 0.0.0.0:3128 127.0.0.1:3128 192.168.1.5:3128 localhost:3128 172.31.1.1:3128 172.31.0.1; do
  reset
  pr PROXY_IMAGE="$PROXY_REF" PROXY_ADDR="$addr"
  check "PROXY_ADDR '$addr' is refused (78)" bash -c "[[ $rc == 78 ]] && ! grep -q '^run' '$LOG/docker.calls' 2>/dev/null"
done
for mb in 99 abc 0 -5 10.5; do
  reset
  pr PROXY_IMAGE="$PROXY_REF" PROXY_CACHE_MB="$mb"
  check "PROXY_CACHE_MB '$mb' is refused (78)" bash -c "[[ $rc == 78 ]]"
done
reset
rm "$CAB/active"
pr PROXY_IMAGE="$PROXY_REF"
check 'no active CA is refused (78)' bash -c "[[ $rc == 78 ]] && ! grep -q '^run' '$LOG/docker.calls' 2>/dev/null"
check 'and says how to get one' out_has 'runners-proxy-ca.sh'
for missing in ca.pem ca.key hosts.txt; do
  make_ca
  rm "$CAB/gen/abc123/$missing"
  reset
  pr PROXY_IMAGE="$PROXY_REF"
  check "an active CA without $missing is refused (78)" bash -c "[[ $rc == 78 ]]"
done
make_ca 644
reset
pr PROXY_IMAGE="$PROXY_REF"
check 'a CA key that others can read is refused (78)' bash -c "[[ $rc == 78 ]] && ! grep -q '^run' '$LOG/docker.calls' 2>/dev/null"
make_ca 600
reset
pr PROXY_IMAGE="$PROXY_REF"
check 'a CA key readable by the owner only is accepted' bash -c "[[ $rc == 0 ]]"
make_ca
GEN=$(readlink -f "$CAB/active")
reset
pr PROXY_IMAGE="$PROXY_REF"
argv=$LOG/docker.run.argv
ARGS=$(tr '\n' ' ' <"$argv" 2>/dev/null || true)
has_args() { [[ $ARGS == *" $1 "* ]]; }
check 'a pinned image with an active CA starts the container' bash -c "[[ $rc == 0 ]]"
check 'it is named runners-proxy and removed on exit' has_args '--rm --name runners-proxy'
check 'it runs as UID and GID 13 (the CA key is root:13 0640)' has_args '--user 13:13'
check 'with a read-only root filesystem' has_args '--read-only'
check 'no capabilities and no new privileges' has_args '--cap-drop ALL --security-opt no-new-privileges'
check 'memory 1g and 256 processes at most' has_args '--memory 1g --pids-limit 256'
check 'a tmpfs for /run/squid owned by the proxy user' has_args '--tmpfs /run/squid:uid=13'
check 'the cache size is passed on (default 40000)' has_args '-e PROXY_CACHE_MB=40000'
check 'the cache and certificate volumes are named volumes' has_args '-v squid-cache:/var/spool/squid -v squid-ssldb:/var/lib/squid/ssl_db'
check 'the active CA generation is mounted read-only' has_args "-v $GEN:/etc/squid/ca:ro"
check 'its allowlist snapshot is the proxy allowlist, read-only' has_args "-v $GEN/hosts.txt:/etc/squid/allowlist/hosts.txt:ro"
check 'published on the docker0 address only' has_args '-p 172.31.0.1:3128:3128'
check 'the pinned image is the last argument' test "$(tail -n 1 "$argv")" = "$PROXY_REF"
check 'there are exactly four mounts' bash -c "[[ \$(grep -cx -- '-v' '$argv') == 4 ]]"
check 'no Docker socket, host network, privileged mode or added capability' bash -c "! grep -qE '^(--network|--net|--pid|--ipc|--uts|--privileged|--cap-add|--device)(=|$)|docker.sock' '$argv'"
reset
pr PROXY_IMAGE="$PROXY_REF" PROXY_CACHE_MB=1234 PROXY_ADDR=172.31.0.1:3129
ARGS=$(tr '\n' ' ' <"$argv")
check 'PROXY_CACHE_MB is passed on' has_args '-e PROXY_CACHE_MB=1234'
check 'PROXY_ADDR sets the published host port' has_args '-p 172.31.0.1:3129:3128'
reset
pr PROXY_IMAGE="$PROXY_REF" PROXY_ADDR=172.31.0.1:3129 PROXY_CONTAINER_NAME=gh-accept-rot-proxy PROXY_CACHE_VOLUME=gh-accept-rot-cache PROXY_SSLDB_VOLUME=gh-accept-rot-ssldb
ARGS=$(tr '\n' ' ' <"$argv")
check 'a second instance: its own container name' has_args '--rm --name gh-accept-rot-proxy'
check 'and its own volumes, never the live proxy volumes' has_args '-v gh-accept-rot-cache:/var/spool/squid -v gh-accept-rot-ssldb:/var/lib/squid/ssl_db'
check 'the live volumes are not used by it' bash -c "! grep -qx -- 'squid-cache:/var/spool/squid' '$argv'"
for bad in 'a b' '-x' '../x' 'x;y' ''; do
  reset
  pr PROXY_IMAGE="$PROXY_REF" PROXY_CONTAINER_NAME="$bad"
  # an empty value falls back to the default (the unit never sets it)
  if [[ -z $bad ]]; then
    check "an empty PROXY_CONTAINER_NAME means the default" bash -c "[[ $rc == 0 ]]"
  else
    check "PROXY_CONTAINER_NAME '$bad' is refused (78)" bash -c "[[ $rc == 78 ]] && ! grep -q '^run' '$LOG/docker.calls' 2>/dev/null"
  fi
done
reset
pr PROXY_IMAGE="$PROXY_REF" PROXY_SSLDB_VOLUME='bad name'
check 'a bad volume name is refused (78)' bash -c "[[ $rc == 78 ]] && ! grep -q '^run' '$LOG/docker.calls' 2>/dev/null"


# --- install.sh configure_proxy ---------------------------------------------------------------
echo 'install.sh (configure_proxy and the disk warning, with stub systemctl, docker and df)'
mkdir -p "$LOG"
cpx() {
  (
    . "$ROOT/install.sh"
    RUNNERS_ENV=$T/runners.env PROXY_UNIT_CHANGED=${CHANGED:-0} PROXY_CA_BASE=$T/proxy-ca-inst
    configure_proxy
  )
}
proxy_started() { grep -qx 'start runners-proxy.service' "$LOG/systemctl.calls" 2>/dev/null; }
proxy_restarted() { grep -qx 'restart runners-proxy.service' "$LOG/systemctl.calls" 2>/dev/null; }
proxy_enabled() { grep -qx 'enable runners-proxy.service' "$LOG/systemctl.calls" 2>/dev/null; }
no_proxy_calls() { ! grep -q 'runners-proxy' "$LOG/systemctl.calls" 2>/dev/null; }
rm -rf "$T/proxy-ca-inst"
mkdir -p "$T/proxy-ca-inst/gen/x"
ln -s gen/x "$T/proxy-ca-inst/active"
reset; rm -f "$T/runners.env"
run cpx
check 'without runners.env the proxy stays disabled' bash -c "[[ $rc == 0 ]]"
check 'and nothing is started' no_proxy_calls
reset; mconf GITHUB_OWNER=o
run cpx
check 'PROXY_IMAGE unset: not enabled, not started, and it says so' bash -c "[[ $rc == 0 ]]"
check 'and nothing is started for it' no_proxy_calls
check 'with the reason' out_has 'PROXY_IMAGE is not set'
reset; mconf "PROXY_IMAGE=ghcr.io/o/runner-proxy:2026.12.16"
run cpx
check 'an unpinned PROXY_IMAGE keeps the proxy disabled' no_proxy_calls
check 'and says it must be pinned' out_has 'pinned'
rm "$T/proxy-ca-inst/active"
reset; mconf "PROXY_IMAGE=$PROXY_REF"
run cpx
check 'no active CA: the proxy stays disabled and nothing is started' no_proxy_calls
check 'and the message points to the CA script' out_has 'runners-proxy-ca.sh'
ln -s gen/x "$T/proxy-ca-inst/active"
for mb in 50 abc; do
  reset; mconf "PROXY_IMAGE=$PROXY_REF" "PROXY_CACHE_MB=$mb"
  run cpx
  check "an invalid PROXY_CACHE_MB '$mb' keeps the proxy disabled" bash -c "[[ $rc == 0 ]] && ! grep -q 'runners-proxy' '$LOG/systemctl.calls' 2>/dev/null"
done
reset; mconf "PROXY_IMAGE=$PROXY_REF"
run cpx
check 'a pinned PROXY_IMAGE and an active CA enable and start the proxy' bash -c "$(declare -f proxy_enabled proxy_started); LOG='$LOG'; proxy_enabled && proxy_started"
reset; mconf "PROXY_IMAGE=\"$PROXY_REF\""
run cpx
check 'quotes around the value are accepted' bash -c "$(declare -f proxy_started); LOG='$LOG'; proxy_started"
reset; mconf "PROXY_IMAGE=$PROXY_REF"; echo active >"$LOG/state.runners-proxy.service"; printf '%s\n' "$PROXY_REF" >"$LOG/proxy.image"
run cpx
check 'a running proxy with the same image is left alone' bash -c "$(declare -f proxy_started proxy_restarted); LOG='$LOG'; ! proxy_started && ! proxy_restarted"
reset; mconf "PROXY_IMAGE=$PROXY_REF"; echo active >"$LOG/state.runners-proxy.service"; printf 'ghcr.io/o/runner-proxy:2026.12.09@sha256:%s\n' "$OTHER" >"$LOG/proxy.image"
run cpx
check 'a running proxy with another image is restarted' bash -c "$(declare -f proxy_restarted); LOG='$LOG'; proxy_restarted"
reset; mconf "PROXY_IMAGE=$PROXY_REF"; echo active >"$LOG/state.runners-proxy.service"; printf '%s\n' "$PROXY_REF" >"$LOG/proxy.image"
CHANGED=1 run cpx
check 'a changed unit restarts the running proxy and reloads systemd' bash -c "$(declare -f proxy_restarted); LOG='$LOG'; proxy_restarted && grep -qx daemon-reload '$LOG/systemctl.calls'"
unset CHANGED
reset; mconf "PROXY_IMAGE=$PROXY_REF" PROXY_CACHE_MB=1000
STUB_DF_AVAIL_KB=$((1199 * 1024)) run cpx
check 'free space below cache + 20 % warns' out_has 'warning: 1199 MB free'
check 'the warning names the setting' out_has 'PROXY_CACHE_MB=1000'
check 'a warning does not stop the proxy' bash -c "$(declare -f proxy_started); LOG='$LOG'; [[ $rc == 0 ]] && proxy_started"
reset; mconf "PROXY_IMAGE=$PROXY_REF" PROXY_CACHE_MB=1000
STUB_DF_AVAIL_KB=$((1200 * 1024)) run cpx
check 'exactly cache + 20 % free does not warn' bash -c "! grep -q warning <<<\"$out\""
reset; mconf "PROXY_IMAGE=$PROXY_REF"
STUB_DF_AVAIL_KB=$((30000 * 1024)) run cpx
check 'the default cache size is 40000 MB: 30000 MB free warns' out_has 'wants 48000 MB'

# --- host/bootstrap-distro.sh (config files, systemd wait, deploy) ------------------------------
echo 'host/bootstrap-distro.sh (install-env, install-key, wait-systemd, deploy)'
BOOT=$ROOT/host/bootstrap-distro.sh
export GH_RUNNERS_ALLOW_NONROOT=1
CFG=$T/etc-gh-runners
export GH_RUNNERS_CONFIG_DIR=$CFG
boot() { run env "$@"; }
feed() { # feed TEXT SUBCOMMAND: stdin = TEXT
  local text=$1
  shift
  rc=0
  out=$(printf '%b' "$text" | "$BOOT" "$@" 2>&1) || rc=$?
}
mode_of() { stat -c %a "$1"; }
cfg_reset() { rm -rf "$CFG"; reset; }

cfg_reset
feed '\xEF\xBB\xBFGITHUB_OWNER=o\r\n# a comment\r\nSLOT_COUNT=3\r\n' install-env
check 'install-env installs the file' rc_is 0
check 'it is mode 0600' test "$(mode_of "$CFG/runners.env")" = 600
check 'the config directory is 0700' test "$(mode_of "$CFG")" = 700
check 'a BOM and CRLF line ends from Windows are removed' bash -c "[[ \$(cat '$CFG/runners.env') == \$'GITHUB_OWNER=o\n# a comment\nSLOT_COUNT=3' ]] && ! grep -q \$'\r' '$CFG/runners.env' && head -c 3 '$CFG/runners.env' | grep -q '^GIT'"
check 'no temp file is left behind' bash -c "[[ -z \$(ls -A '$CFG' | grep '^\.incoming') ]]"
feed 'GITHUB_OWNER=o\n# a comment\nSLOT_COUNT=3\n' install-env
check 'the same content again leaves no backup' test ! -e "$CFG/runners.env.bak"
feed 'GITHUB_OWNER=other\n' install-env
check 'new content replaces the file' has "$CFG/runners.env" 'GITHUB_OWNER=other'
check 'and the previous file is kept as runners.env.bak, 0600' bash -c "grep -q 'GITHUB_OWNER=o' '$CFG/runners.env.bak' && [[ \$(stat -c %a '$CFG/runners.env.bak') == 600 ]]"
cp "$CFG/runners.env" "$T/before.env"
feed 'GITHUB_OWNER=ok\nthis is not a setting SECRETMARK\n' install-env
check 'a line that is not NAME=value is refused' rc_is 1
check 'the message names the line number only, not its content' bash -c "grep -q 'line 2' <<<'$out' && ! grep -q SECRETMARK <<<'$out'"
check 'and the installed file is untouched' cmp -s "$CFG/runners.env" "$T/before.env"
feed 'GITHUB_OWNER=ok\nRUNNER_LABELS=a,b # why\n' install-env
check 'a trailing comment is refused (systemd does not allow it)' rc_is 1
feed 'GITHUB_OWNER=your-user\n' install-env
check 'the example owner value is refused' rc_is 1
feed '' install-env
check 'empty input is refused' rc_is 1
feed '\r\n\r\n' install-env
check 'input with only blank lines is refused' rc_is 1
check 'all refusals left the file as it was' cmp -s "$CFG/runners.env" "$T/before.env"

# install-key with the throwaway key the test makes itself (never a real key)
openssl genrsa -out "$T/test.pem" 2048 2>/dev/null
cfg_reset
printf 'GITHUB_OWNER=o\n' >/dev/null
KEY=$(sed 's/$/\r/' "$T/test.pem")
feed "$KEY\r\n" install-key
check 'a valid key (with CRLF line ends) is installed' rc_is 0
check 'at the default path, mode 0600' test "$(mode_of "$CFG/app.pem")" = 600
check 'and is still a valid key' openssl rsa -check -noout -in "$CFG/app.pem" >/dev/null
check 'its content is not printed' bash -c "! grep -q 'PRIVATE KEY' <<<'$out'"
cfg_reset
feed 'not a key SECRETMARK\n' install-key
check 'an invalid key is refused' rc_is 1
check 'nothing of the input is echoed' bash -c "! grep -q SECRETMARK <<<'$out'"
check 'and nothing is installed' test ! -e "$CFG/app.pem"
cfg_reset; mkdir -p "$CFG"; printf 'GITHUB_APP_KEY_FILE=%s/custom.pem\n' "$CFG" >"$CFG/runners.env"
feed "$KEY\n" install-key
check 'the path comes from GITHUB_APP_KEY_FILE in runners.env' test -f "$CFG/custom.pem"
cfg_reset; mkdir -p "$CFG"; printf 'GITHUB_APP_KEY_FILE=/etc/elsewhere/app.pem\n' >"$CFG/runners.env"
feed "$KEY\n" install-key
check 'a key path outside the config directory is refused' rc_is 1
cfg_reset; mkdir -p "$CFG"; printf 'GITHUB_APP_KEY_FILE=%s/../escape.pem\n' "$CFG" >"$CFG/runners.env"
feed "$KEY\n" install-key
check 'and so is one with ..' rc_is 1

# wait-systemd
reset
boot SYSTEMD_STATE=running "$BOOT" wait-systemd 5
check 'wait-systemd accepts running' rc_is 0
boot SYSTEMD_STATE=degraded "$BOOT" wait-systemd 5
check 'and degraded' rc_is 0
boot SYSTEMD_STATE=offline "$BOOT" wait-systemd 5
check 'but not a distro without systemd' rc_is 1

# deploy: a fake checkout whose install.sh and check scripts only record that they ran
CO=$T/checkout
# shellcheck disable=SC2016  # the generated scripts expand these variables when they run
mk_checkout() {
  rm -rf "$CO"
  mkdir -p "$CO/.git" "$CO/scripts"
  printf '#!/usr/bin/env bash\necho install >>"$STUB_LOG/deploy.calls"\nexit "${INSTALL_RC:-0}"\n' >"$CO/install.sh"
  local n
  for n in 1 3 4; do
    printf '#!/usr/bin/env bash\necho check%s >>"$STUB_LOG/deploy.calls"\nexit "${CHECK%s_RC:-0}"\n' "$n" "$n" >"$CO/scripts/check-phase$n.sh"
  done
  chmod +x "$CO/install.sh"
}
cat >"$STUBS/runuser" <<'EOF'
#!/usr/bin/env bash
echo "pull $*" >>"$STUB_LOG/deploy.calls"
exit "${PULL_RC:-0}"
EOF
chmod +x "$STUBS/runuser"
dep() { run env GH_RUNNERS_CHECKOUT="$CO" "$@" "$BOOT" deploy; }
calls() { tr '\n' ' ' <"$LOG/deploy.calls" 2>/dev/null; }
cfg_reset; mk_checkout
dep
check 'deploy without runners.env: pull, install, then only the Phase 1 check' bash -c "[[ \$(tr '\n' ' ' <'$LOG/deploy.calls') == 'pull -u runneradmin -- env HOME=/home/runneradmin git -C $CO pull --ff-only --quiet install check1 ' ]] && [[ $rc == 0 ]]"
cfg_reset; mk_checkout; mkdir -p "$CFG"; printf 'GITHUB_OWNER=o\n' >"$CFG/runners.env"
dep
check 'with runners.env the slot check runs too' bash -c "[[ \$(grep -c '^check' '$LOG/deploy.calls') == 2 ]] && grep -qx check3 '$LOG/deploy.calls' && ! grep -qx check4 '$LOG/deploy.calls'"
cfg_reset; mk_checkout; mkdir -p "$CFG"; printf 'GITHUB_OWNER=o\nMIRROR_IMAGE=x@sha256:1\n' >"$CFG/runners.env"
dep
check 'with MIRROR_IMAGE set the mirror check runs as well' grep -qx check4 "$LOG/deploy.calls"
cfg_reset; mk_checkout; rm -rf "$CO/.git"
dep
check 'no checkout: error, nothing runs' bash -c "[[ $rc == 1 ]] && [[ ! -e '$LOG/deploy.calls' ]]"
cfg_reset; mk_checkout
dep PULL_RC=1
check 'a failed git pull stops before install.sh' bash -c "[[ $rc == 1 ]] && ! grep -qx install '$LOG/deploy.calls'"
cfg_reset; mk_checkout
dep INSTALL_RC=1
check 'a failed install.sh stops before the checks' bash -c "[[ $rc == 1 ]] && ! grep -q '^check' '$LOG/deploy.calls'"
cfg_reset; mk_checkout
dep CHECK1_RC=1
check 'a failing check exits 3 (installed, but not healthy)' rc_is 3
check 'and the message says so' out_has 'reported failures'

# --- install.sh apt_retry ------------------------------------------------------------------------
echo 'install.sh (apt_retry, with a stub apt-get that fails a set number of times)'
cat >"$STUBS/apt-get" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$STUB_LOG/apt.calls"
n=$(wc -l <"$STUB_LOG/apt.calls")
if ((n <= ${APT_FAILS:-0})); then
  echo 'E: Failed to fetch ... File has unexpected size (2 != 1). Mirror sync in progress?' >&2
  exit 100
fi
STUB
chmod +x "$STUBS/apt-get"
ar() { ( . "$ROOT/install.sh"; APT_RETRY_SLEEP=0 apt_retry "$@" ); }
reset
run ar apt-get update -qq
check 'a working command runs once and succeeds' bash -c "[[ $rc == 0 && \$(wc -l <'$LOG/apt.calls') == 1 ]]"
reset; export APT_FAILS=2
run ar apt-get update -qq
check 'two failures, then success: exit 0' bash -c "[[ $rc == 0 ]]"
check 'and it was tried three times' bash -c "[[ \$(wc -l <'$LOG/apt.calls') == 3 ]]"
check 'each retry is announced' out_has 'attempt 2 of 4'
reset; export APT_FAILS=99
run ar apt-get update -qq
check 'a command that always fails stops after 4 attempts with exit 1' bash -c "[[ $rc == 1 && \$(wc -l <'$LOG/apt.calls') == 4 ]]"
check 'and the error says how often it failed' out_has 'failed 4 times'
reset; export APT_FAILS=99
run bash -c "( . '$ROOT/install.sh'; APT_ATTEMPTS=2 APT_RETRY_SLEEP=0 apt_retry apt-get update )"
check 'APT_ATTEMPTS sets the number of attempts' bash -c "[[ \$(wc -l <'$LOG/apt.calls') == 2 ]]"
reset; export APT_FAILS=1
run ar env DEBIAN_FRONTEND=noninteractive apt-get install -y jq
check 'a prefix such as env is retried as a whole' bash -c "[[ $rc == 0 && \$(wc -l <'$LOG/apt.calls') == 2 ]]"
unset APT_FAILS
check 'install.sh runs every apt-get through apt_retry' bash -c "! grep -nE '^[[:space:]]*(DEBIAN_FRONTEND=[^ ]+ )?apt-get ' '$ROOT/install.sh'"

# --- host/bootstrap-distro.sh upgrade and unattended upgrades ------------------------------------
echo 'host/bootstrap-distro.sh (upgrade_system, configure_unattended_upgrades)'
AC=$T/apt.conf.d
export GH_RUNNERS_APT_CONF_DIR=$AC
# shellcheck disable=SC1090  # BOOT is a path variable
bs() { ( . "$BOOT"; APT_RETRY_SLEEP=0 "$@" ); }
reset; rm -rf "$AC"; unset APT_FAILS
run bs upgrade_system
check 'upgrade_system updates the index, then full-upgrades' bash -c "[[ $rc == 0 ]] && sed -n 1p '$LOG/apt.calls' | grep -qx 'update -qq' && sed -n 2p '$LOG/apt.calls' | grep -q '^full-upgrade -y'"
check 'it keeps locally changed config files' bash -c "grep -q 'force-confold' '$LOG/apt.calls'"
reset; export APT_FAILS=1
run bs upgrade_system
check 'a mirror hiccup during the upgrade is retried' bash -c "[[ $rc == 0 ]] && [[ \$(grep -c '^update' '$LOG/apt.calls') == 2 ]]"
unset APT_FAILS
reset; export APT_FAILS=99
run bs upgrade_system
check 'a mirror that stays broken fails the upgrade' bash -c "[[ $rc == 1 ]]"
unset APT_FAILS
reset; rm -rf "$AC"
run bs configure_unattended_upgrades
check 'unattended upgrades are switched on' bash -c "[[ $rc == 0 ]] && grep -qx 'APT::Periodic::Unattended-Upgrade \"1\";' '$AC/20auto-upgrades' && grep -qx 'APT::Periodic::Update-Package-Lists \"1\";' '$AC/20auto-upgrades'"
check 'Docker and containerd are blacklisted' bash -c "for p in docker-ce docker-ce-cli containerd.io; do grep -qx \"  \\\"\$p\\\";\" '$AC/52gh-runners-unattended-upgrades' || exit 1; done"
check 'there is never an automatic reboot' bash -c "grep -qx 'Unattended-Upgrade::Automatic-Reboot \"false\";' '$AC/52gh-runners-unattended-upgrades'"
check 'the files are 0644' bash -c "[[ \$(stat -c %a '$AC/20auto-upgrades') == 644 && \$(stat -c %a '$AC/52gh-runners-unattended-upgrades') == 644 ]]"
reset
run bs configure_unattended_upgrades
check 'a second run changes nothing and says nothing about files' bash -c "[[ $rc == 0 ]] && ! grep -q '^==> wrote' <<<\"$out\""
printf 'junk\n' >"$AC/20auto-upgrades"
run bs configure_unattended_upgrades
check 'a changed file is put back' bash -c "grep -qx 'APT::Periodic::Unattended-Upgrade \"1\";' '$AC/20auto-upgrades'"
check 'the package is installed by provisioning' bash -c "grep -qE '^PACKAGES=\(.*unattended-upgrades' '$BOOT'"
check 'provision upgrades and configures unattended upgrades after installing packages, before the user' bash -c "sed -n '/^provision() {/,/^}/p' '$BOOT' | grep -v '^ *#' | tr -s ' \n' ' ' | grep -q 'install_packages upgrade_system configure_unattended_upgrades ensure_admin_user'"
unset GH_RUNNERS_APT_CONF_DIR

echo
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
((FAIL == 0))
