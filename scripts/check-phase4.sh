#!/usr/bin/env bash
# Phase 4 checks for the registry mirror and the prune timer. Runs inside the gh-runners distro, as
# root, from a checkout:  sudo scripts/check-phase4.sh
#
# Prints PASS/FAIL per check with evidence, then diagnostics, and saves the report to a file so it
# can be pasted back. Read-only apart from two harmless things: a throwaway container (the pinned
# alpine image of check-phase1.sh, pulled on first use) that asks the mirror for /v2/, and a request
# for one manifest through the mirror, which makes the mirror cache it. The prune script only runs
# as a dry run. The report holds no tokens or keys.
#
# The acceptance of Phase 4 (a pull inside a job is served by the mirror) needs a job: see
# docs/mirror.md.
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
REPORT=${REPORT:-/tmp/gh-runners-phase4-$(date +%Y%m%d-%H%M%S).txt}
CONFIG_DIR=/etc/gh-runners
RUNNERS_ENV=$CONFIG_DIR/runners.env
NS=runners
# Keep in step with TEST_IMAGE in check-phase1.sh.
TEST_REPO=library/alpine
TEST_DIGEST=sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf
TEST_IMAGE="alpine:3.24@$TEST_DIGEST"
MANIFEST_ACCEPT='application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'

PASS=0
FAIL=0

pass() {
  printf '[PASS] %s\n' "$1"
  PASS=$((PASS + 1))
}
fail() {
  printf '[FAIL] %s\n' "$1"
  FAIL=$((FAIL + 1))
}
section() { printf '\n== %s\n' "$1"; }
indent() { sed 's/^/       /'; }
show() {
  [[ -z $1 ]] || printf '%s\n' "$1" | indent
}

# load_env FILE: export NAME=value lines (systemd EnvironmentFile syntax). Parsed, never sourced.
# Call it in a subshell.
load_env() {
  local k v
  while IFS='=' read -r k v; do
    [[ $k =~ ^[A-Z_][A-Z0-9_]*$ ]] || continue
    v=${v#\"}
    v=${v%\"}
    export "$k=$v"
  done <"$1"
}
setting() { (load_env "$RUNNERS_ENV" && printenv "$1" 2>/dev/null) || true; }

MIRROR_IMAGE=''
CONFIGURED=0
MIRROR_ADDR=''
RUNNER_IMAGE=''

check_installed() {
  section 'Installed files match this checkout (a mismatch usually means git pull or install.sh was skipped)'
  local pair src dest mode
  for pair in \
    'host/runners-mirror.sh /usr/local/sbin/runners-mirror.sh 755' \
    'host/runners-prune.sh /usr/local/sbin/runners-prune.sh 755' \
    'host/systemd/runners-mirror.service /etc/systemd/system/runners-mirror.service 644' \
    'host/systemd/runners-prune.service /etc/systemd/system/runners-prune.service 644' \
    'host/systemd/runners-prune.timer /etc/systemd/system/runners-prune.timer 644'; do
    read -r src dest mode <<<"$pair"
    if cmp -s "$REPO_DIR/$src" "$dest" && [[ $(stat -c %a "$dest") == "$mode" ]]; then
      pass "$dest"
    else
      fail "$dest differs from the checkout, is missing, or is not mode $mode"
    fi
  done
}

check_config() {
  section 'Configuration (no secrets live here; the image pins are shown)'
  if [[ ! -f $RUNNERS_ENV ]]; then
    fail "$RUNNERS_ENV does not exist"
    return
  fi
  MIRROR_IMAGE=$(setting MIRROR_IMAGE)
  MIRROR_ADDR=$(setting MIRROR_ADDR)
  MIRROR_ADDR=${MIRROR_ADDR:-172.31.0.1:5000}
  RUNNER_IMAGE=$(setting RUNNER_IMAGE)
  if [[ $MIRROR_IMAGE =~ @sha256:[0-9a-f]{64}$ ]]; then
    pass 'MIRROR_IMAGE is set and pinned by digest'
    CONFIGURED=1
    printf '       %s\n' "$MIRROR_IMAGE"
  else
    fail 'MIRROR_IMAGE is not set or not pinned by digest (see config/runners.env.example): the mirror is off, so its own checks are skipped below'
  fi
  printf '       MIRROR_ADDR=%s\n' "$MIRROR_ADDR"
  if [[ $MIRROR_ADDR == 172.31.0.1:5000 ]]; then
    pass 'MIRROR_ADDR matches image/docker-daemon.json (172.31.0.1:5000)'
  else
    fail 'MIRROR_ADDR differs from the mirror address in image/docker-daemon.json: the inner daemons will not find the mirror'
  fi
  if [[ $RUNNER_IMAGE =~ @sha256:[0-9a-f]{64}$ ]]; then pass 'RUNNER_IMAGE is pinned (the prune script keeps it)'; else fail 'RUNNER_IMAGE is not pinned by digest'; fi
}

check_units() {
  section 'Units'
  local unit state units=(runners-prune.timer)
  # The mirror unit is only expected once MIRROR_IMAGE is set and pinned (install.sh enables it then).
  ((CONFIGURED == 0)) || units=(runners-mirror.service runners-prune.timer)
  for unit in "${units[@]}"; do
    if systemctl is-enabled --quiet "$unit" 2>/dev/null; then pass "$unit is enabled"; else fail "$unit is not enabled"; fi
    state=$(systemctl is-active "$unit" || true)
    case $state in
      active | activating) pass "$unit is $state" ;;
      *) fail "$unit is $state" ;;
    esac
  done
  if ((CONFIGURED == 1)); then
    printf '       runners-mirror.service:\n'
    systemctl show runners-mirror.service -p ActiveState,SubState,Result,ExecMainStatus,NRestarts | sed 's/^/         /'
  else
    printf '       runners-mirror.service is not checked: MIRROR_IMAGE is not set and pinned\n'
  fi
  printf '       next prune: %s\n' "$(systemctl show runners-prune.timer -p NextElapseUSecRealtime --value)"
}

# wait_for_mirror: the container exists once the image is pulled (first start) and docker run has
# created it. Gives up at once if the unit is not active, and after about 2 minutes otherwise.
wait_for_mirror() {
  local i
  for ((i = 0; i < 60; i++)); do
    if docker inspect runners-mirror >/dev/null 2>&1; then return 0; fi
    case $(systemctl is-active runners-mirror.service || true) in
      active | activating) ;;
      *) return 1 ;;
    esac
    sleep 2
  done
  return 1
}

check_container() {
  section 'Mirror container'
  if ! wait_for_mirror; then
    fail 'container runners-mirror is not running (the unit is not active, or no container appeared within about 2 minutes)'
    return
  fi
  local line priv mem image
  line=$(docker inspect -f '{{.HostConfig.Privileged}} {{.HostConfig.Memory}} {{.Config.Image}}' runners-mirror)
  read -r priv mem image <<<"$line"
  if [[ $image == "$MIRROR_IMAGE" ]]; then pass 'runs the pinned MIRROR_IMAGE'; else fail 'runs a different image than MIRROR_IMAGE (install.sh restarts it on a change)'; fi
  if [[ $priv == false ]]; then pass 'is not privileged'; else fail 'is privileged'; fi
  if [[ $mem == 536870912 ]]; then pass 'has the 512 MiB memory limit'; else fail "Memory=$mem, expected 536870912"; fi
  if docker inspect -f '{{range .Mounts}}{{.Type}} {{.Name}} {{.Destination}}{{"\n"}}{{end}}' runners-mirror \
    | grep -qx 'volume runners-mirror-data /var/lib/registry'; then
    pass 'stores its data on the named volume runners-mirror-data'
  else
    fail 'does not mount the named volume runners-mirror-data on /var/lib/registry'
  fi
  local bound
  bound=$(docker inspect -f '{{with index .NetworkSettings.Ports "5000/tcp"}}{{range .}}{{.HostIp}}:{{.HostPort}}{{"\n"}}{{end}}{{end}}' runners-mirror)
  if [[ $bound == "$MIRROR_ADDR" ]]; then pass "is published on $MIRROR_ADDR and nowhere else"; else fail "published on: ${bound:-nothing} (expected only $MIRROR_ADDR)"; fi
}

check_reachability() {
  section 'Reachability and pull-through (the path the slots use)'
  local code
  code=$(ip netns exec "$NS" curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://$MIRROR_ADDR/v2/" 2>/dev/null) || code=000
  if [[ $code == 200 ]]; then pass "GET /v2/ from the runners namespace: HTTP 200"; else fail "GET /v2/ from the runners namespace: HTTP $code"; fi

  # The slot containers sit on docker0 and reach the mirror at the gateway address: a throwaway
  # container on the default bridge does the same.
  local body
  if body=$(docker run --rm "$TEST_IMAGE" wget -q -O - -T 10 "http://$MIRROR_ADDR/v2/" 2>&1); then
    pass "a container on docker0 reaches the mirror (GET /v2/ answered: $body)"
  else
    fail 'a container on docker0 cannot reach the mirror:'
    show "$body"
  fi

  # The first request makes the mirror fetch the manifest from Docker Hub, the second is served
  # from its cache. Both must answer with the requested digest.
  local i headers
  for i in 1 2; do
    headers=$(ip netns exec "$NS" curl -s -D - -o /dev/null --max-time 30 -H "Accept: $MANIFEST_ACCEPT" \
      "http://$MIRROR_ADDR/v2/$TEST_REPO/manifests/$TEST_DIGEST" 2>/dev/null | tr -d '\r') || headers=
    if grep -q '^HTTP/[0-9.]* 200' <<<"$headers" && grep -qi "^docker-content-digest: $TEST_DIGEST\$" <<<"$headers"; then
      pass "request $i for $TEST_REPO@${TEST_DIGEST:0:19}…: 200 with the same digest"
    else
      fail "request $i for the test manifest did not answer 200 with the requested digest:"
      show "$(head -n 6 <<<"$headers")"
    fi
  done
  printf '       cached repositories in the mirror volume:\n'
  { docker exec runners-mirror ls /var/lib/registry/docker/registry/v2/repositories/library 2>&1 || true; } | indent
}

check_prune() {
  section 'Prune script (dry run: it only lists what it would remove)'
  local rc=0 outp
  outp=$(
    load_env "$RUNNERS_ENV"
    PRUNE_DRY_RUN=1 /usr/local/sbin/runners-prune.sh 2>&1
  ) || rc=$?
  if ((rc == 0)); then pass 'runners-prune.sh runs (dry run, exit 0)'; else fail "runners-prune.sh exited $rc"; fi
  if [[ -n $RUNNER_IMAGE ]] && grep -q "^runners-prune: keeping $RUNNER_IMAGE" <<<"$outp"; then
    pass 'it keeps the pinned runner image'
  else
    printf '       (the runner image is not present locally yet, or the output did not name it)\n'
  fi
  show "$outp"
}

diagnostics() {
  section 'Diagnostics'
  local host
  host=$(hostname)
  printf -- '-- containers\n'
  { docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}' 2>&1 || true; } | sed "s|$host|<host>|g" | indent
  printf -- '-- disk usage\n'
  { docker system df 2>&1 || true; } | indent
  printf -- '-- volumes\n'
  { docker volume ls 2>&1 || true; } | indent
  printf -- '-- journal: runners-mirror (last 12 lines)\n'
  { journalctl -u runners-mirror.service -n 12 --no-pager -o cat 2>&1 || true; } | sed "s|$host|<host>|g" | indent
  printf -- '-- mirror log (last 10 lines)\n'
  { docker logs --tail 10 runners-mirror 2>&1 || true; } | indent
}

main() {
  printf 'gh-runners Phase 4 checks, %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'checkout: %s (%s)\n' "$REPO_DIR" "$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo 'no git')"
  check_installed
  check_config
  check_units
  if ((CONFIGURED == 1)); then
    check_container
    check_reachability
  else
    section 'Mirror container, reachability and pull-through'
    printf '       skipped: set MIRROR_IMAGE in %s (see docs/mirror.md), run sudo ./install.sh, then run this again\n' "$RUNNERS_ENV"
  fi
  check_prune
  diagnostics
  section 'Summary'
  printf '%d passed, %d failed\n' "$PASS" "$FAIL"
  printf 'report saved to %s\n' "$REPORT"
  ((FAIL == 0))
}

if [[ $EUID -ne 0 ]]; then
  echo 'error: run as root inside gh-runners: sudo scripts/check-phase4.sh' >&2
  exit 1
fi
for tool in docker systemctl ip curl journalctl; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "error: $tool not found; has install.sh run?" >&2
    exit 1
  }
done

# Tee through a pipe so the report file is complete when the script exits.
main 2>&1 | tee "$REPORT"
exit "${PIPESTATUS[0]}"
