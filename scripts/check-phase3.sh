#!/usr/bin/env bash
# Phase 3 checks for the runner slots. Runs inside the gh-runners distro, as root, from a checkout:
#   sudo scripts/check-phase3.sh
#
# Prints PASS/FAIL per check with evidence, then diagnostics, and saves the report to a file so it
# can be pasted back. Read-only. It never reads or prints the App key or any token: it only stats
# the key file, and the helper script that mints a token (to list the runners registered on GitHub)
# prints nothing but the token to a variable. Settings are reported as present/absent; the image is
# reported as pinned or not. Hostnames are replaced in the journal excerpts.
#
# This checks the state of the slots. The acceptance scenarios that need a job (one slot end to end,
# all slots, stop removes the registration, a public repository is refused) are in docs/slots.md.
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
REPORT=${REPORT:-/tmp/gh-runners-phase3-$(date +%Y%m%d-%H%M%S).txt}
CONFIG_DIR=/etc/gh-runners
RUNNERS_ENV=$CONFIG_DIR/runners.env
LIB_DIR=/usr/local/lib/gh-runners
RUN_DIR=/run/gh-runners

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

# load_env FILE: export NAME=value lines (systemd EnvironmentFile syntax). The file is parsed,
# never sourced. Call it in a subshell.
load_env() {
  local k v
  while IFS='=' read -r k v; do
    [[ $k =~ ^[A-Z_][A-Z0-9_]*$ ]] || continue
    v=${v#\"}
    v=${v%\"}
    export "$k=$v"
  done <"$1"
}

# slot_env N: runs the rest of the arguments with the environment slot N would get.
slot_env() {
  local n=$1
  shift
  (
    load_env "$RUNNERS_ENV"
    [[ ! -f $CONFIG_DIR/slot-$n.env ]] || load_env "$CONFIG_DIR/slot-$n.env"
    "$@"
  )
}

setting() { slot_env "$1" printenv "$2" 2>/dev/null || true; }

# to_bytes SIZE: 5g, 512m, 1024k or plain bytes, with Docker's 1024-based units.
to_bytes() {
  awk -v s="$1" 'BEGIN {
    n = s + 0; u = tolower(substr(s, length(s), 1))
    if (u == "g") n *= 1024 ^ 3; else if (u == "m") n *= 1024 ^ 2; else if (u == "k") n *= 1024
    printf "%.0f", n }'
}

SLOT_COUNT=3

check_installed() {
  section 'Installed files match this checkout (a mismatch usually means git pull or install.sh was skipped)'
  local src dest
  for src in "$REPO_DIR"/slots/lib/*.sh; do
    dest=$LIB_DIR/$(basename "$src")
    if cmp -s "$src" "$dest" && [[ $(stat -c %a "$dest") == 755 ]]; then
      pass "$dest"
    else
      fail "$dest differs from the checkout or is not mode 755"
    fi
  done
  dest=/etc/systemd/system/gh-runner@.service
  if cmp -s "$REPO_DIR/slots/systemd/gh-runner@.service" "$dest"; then
    pass "$dest"
  else
    fail "$dest differs from the checkout"
  fi
  local pkg
  for pkg in jq openssl; do
    if dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null | grep -qx installed; then
      pass "package $pkg is installed"
    else
      fail "package $pkg is missing"
    fi
  done
}

check_config() {
  section 'Configuration (names and shape only; no values except sizes, counts and the pin check)'
  if [[ ! -f $RUNNERS_ENV ]]; then
    fail "$RUNNERS_ENV does not exist (copy config/runners.env.example and fill it in)"
    return
  fi
  local mode name image key
  mode=$(stat -c '%a %U' "$RUNNERS_ENV")
  if [[ $mode == '600 root' ]]; then pass "$RUNNERS_ENV is 0600 root"; else fail "$RUNNERS_ENV is $mode, want 600 root"; fi
  for name in GITHUB_OWNER GITHUB_APP_ID GITHUB_APP_INSTALLATION_ID GITHUB_APP_KEY_FILE \
    RUNNER_LABELS RUNNER_NAME_PREFIX RUNNER_IMAGE SLOT_CPUS SLOT_MEMORY; do
    if [[ -n $(setting 1 "$name") ]]; then pass "$name is set"; else fail "$name is not set"; fi
  done
  image=$(setting 1 RUNNER_IMAGE)
  if [[ $image =~ @sha256:[0-9a-f]{64}$ ]]; then pass 'RUNNER_IMAGE is pinned by digest'; else fail 'RUNNER_IMAGE is not pinned by digest'; fi
  SLOT_COUNT=$(setting 1 SLOT_COUNT)
  SLOT_COUNT=${SLOT_COUNT:-3}
  [[ $SLOT_COUNT =~ ^[0-9]+$ ]] || {
    fail "SLOT_COUNT is not a number: $SLOT_COUNT"
    SLOT_COUNT=0
  }
  printf '       SLOT_COUNT=%s SLOT_CPUS=%s SLOT_MEMORY=%s\n' "$SLOT_COUNT" "$(setting 1 SLOT_CPUS)" "$(setting 1 SLOT_MEMORY)"
  key=$(setting 1 GITHUB_APP_KEY_FILE)
  if [[ -n $key && -f $key ]]; then
    mode=$(stat -c '%a %U' "$key")
    if [[ $mode == '600 root' ]]; then pass 'the App key file exists, 0600 root (not read)'; else fail "the App key file is $mode, want 600 root"; fi
  else
    fail 'the App key file does not exist'
  fi
  if [[ -d $CONFIG_DIR && $(stat -c %a "$CONFIG_DIR") == 700 ]]; then pass "$CONFIG_DIR is 0700"; else fail "$CONFIG_DIR is not 0700"; fi
  local n repo
  for ((n = 1; n <= SLOT_COUNT; n++)); do
    repo=$(setting "$n" GITHUB_REPO)
    if [[ $(setting "$n" ASSIGNMENT) == dynamic ]]; then
      printf '       slot %s -> dynamic (scripts/check-phase6.sh checks it)\n' "$n"
      continue
    fi
    printf '       slot %s -> repository %s\n' "$n" "${repo:+<owner>/}${repo:-<unset>}"
    if [[ -z $repo ]]; then fail "slot $n is static but has no GITHUB_REPO"; fi
  done
}

check_slots() {
  section 'Slot units'
  local n unit state status
  for ((n = 1; n <= SLOT_COUNT; n++)); do
    unit=gh-runner@$n.service
    state=$(systemctl is-active "$unit" || true)
    if systemctl is-enabled --quiet "$unit" 2>/dev/null; then pass "$unit is enabled"; else fail "$unit is not enabled"; fi
    status=$(systemctl show "$unit" -p ExecMainStatus --value)
    case $state in
      active | activating) pass "$unit is $state" ;;
      failed)
        if [[ $status == 78 ]]; then
          fail "$unit is failed: refused with exit code 78 (the guard or a config check; the journal below says which)"
        else
          fail "$unit is failed (exit code $status; the journal below says why)"
        fi
        ;;
      *) fail "$unit is $state (never started, or stopped; install.sh only starts slots once runners.env is complete)" ;;
    esac
    systemctl show "$unit" -p ActiveState,SubState,Result,ExecMainStatus,NRestarts | indent
  done
}

# wait_for_container NAME UNIT: a slot that is active has a container once its start-up is done
# (token, guard, JIT config, the dockerd inside the container: several seconds), and again a few
# seconds after every job. Wait for that instead of reporting the race as a failure. Gives up at
# once if the slot is not active, and after about 48 s otherwise.
wait_for_container() {
  local name=$1 unit=$2 i
  for ((i = 0; i < 24; i++)); do
    if docker inspect "$name" >/dev/null 2>&1; then return 0; fi
    case $(systemctl is-active "$unit" || true) in
      active | activating) ;;
      *) return 1 ;;
    esac
    sleep 2
  done
  return 1
}

check_containers() {
  section 'Slot containers (limits, image, volume, no leftover JIT files)'
  local n name image cpus mem want_cpus want_mem line
  image=$(setting 1 RUNNER_IMAGE)
  want_cpus=$(awk -v c="$(setting 1 SLOT_CPUS)" 'BEGIN { printf "%.0f", c * 1000000000 }')
  want_mem=$(to_bytes "$(setting 1 SLOT_MEMORY)")
  for ((n = 1; n <= SLOT_COUNT; n++)); do
    name=gh-runner-$n
    if [[ $(setting "$n" ASSIGNMENT) == dynamic ]] && ! docker inspect "$name" >/dev/null 2>&1 \
      && [[ $(systemctl is-active "gh-runner@$n.service" || true) == active ]]; then
      pass "$name: dynamic slot, no demand, so no container (this is the idle state)"
      continue
    fi
    if ! wait_for_container "$name" "gh-runner@$n.service"; then
      fail "container $name is not running (its slot is not active, or no container appeared within about 48 s)"
      continue
    fi
    line=$(docker inspect -f '{{.HostConfig.Privileged}} {{.HostConfig.NanoCpus}} {{.HostConfig.Memory}} {{.HostConfig.AutoRemove}} {{.Config.Image}}' "$name")
    read -r priv cpus mem rm img <<<"$line"
    if [[ $priv == true ]]; then pass "$name is privileged (DinD)"; else fail "$name is not privileged"; fi
    if [[ $cpus == "$want_cpus" ]]; then pass "$name --cpus matches SLOT_CPUS"; else fail "$name NanoCpus=$cpus, want $want_cpus"; fi
    if [[ $mem == "$want_mem" ]]; then pass "$name --memory matches SLOT_MEMORY"; else fail "$name Memory=$mem, want $want_mem"; fi
    if [[ $rm == true ]]; then pass "$name has --rm"; else fail "$name has no --rm"; fi
    if [[ $img == "$image" ]]; then pass "$name runs the pinned RUNNER_IMAGE"; else fail "$name runs a different image than RUNNER_IMAGE"; fi
    if docker inspect -f '{{range .Mounts}}{{.Type}} {{.Destination}}{{"\n"}}{{end}}' "$name" | grep -qx 'volume /var/lib/docker'; then
      pass "$name has a volume on /var/lib/docker"
    else
      fail "$name has no volume on /var/lib/docker"
    fi
  done
  if compgen -G "$RUN_DIR/*.jit" >/dev/null; then
    fail "JIT env files are still on disk in $RUN_DIR (they must be deleted once the container is up)"
    find "$RUN_DIR" -maxdepth 1 -type f -printf "%M %u %s %f\n" | indent
  else
    pass "no JIT env files left in $RUN_DIR"
  fi
}

# Lists the runners GitHub has for each slot repository, using a token minted by app-token.sh.
check_registrations() {
  section 'Runners registered on GitHub (read-only API call with an installation token)'
  local n repo seen=' ' list
  for ((n = 1; n <= SLOT_COUNT; n++)); do
    repo=$(setting "$n" GITHUB_REPO)
    [[ -n $repo && $seen != *" $repo "* ]] || continue
    seen+="$repo "
    # shellcheck disable=SC2016  # the single-quoted script is meant to expand in the inner bash
    list=$(slot_env "$n" env LIB="$LIB_DIR" bash -c '
      set -euo pipefail
      export FAILURE_BACKOFF_SEC=0
      API_AUTH=$("$LIB/app-token.sh")
      . "$LIB/common.sh"
      api GET "/repos/$GITHUB_OWNER/$GITHUB_REPO/actions/runners?per_page=100"
      api_expect "runner list" 200
      jq -r ".runners[] | \"\(.name | sub(\"-[0-9]+$\"; \"-<epoch>\")) \(.status) busy=\(.busy)\"" <<<"$HTTP_BODY"
    ' 2>&1) && RC=0 || RC=$?
    if ((RC != 0)); then
      fail "could not list runners for slot $n's repository"
      show "$list"
      continue
    fi
    pass "listed runners for slot $n's repository"
    show "${list:-(none registered)}"
  done
}

diagnostics() {
  section 'Diagnostics'
  printf -- '-- containers\n'
  { docker ps -a --filter 'name=gh-runner-' --format 'table {{.Names}}\t{{.Status}}\t{{.RunningFor}}' 2>&1 || true; } | indent
  printf -- '-- %s\n' "$RUN_DIR"
  { find "$RUN_DIR" -maxdepth 1 -printf "%M %u %s %f\n" 2>&1 || true; } | indent
  local n host
  host=$(hostname)
  for ((n = 1; n <= SLOT_COUNT; n++)); do
    printf '\n-- journal: gh-runner@%s (last 12 lines)\n' "$n"
    { journalctl -u "gh-runner@$n" -n 12 --no-pager -o cat 2>&1 || true; } | sed "s|$host|<host>|g" | indent
  done
}

main() {
  printf 'gh-runners Phase 3 checks, %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'checkout: %s (%s)\n' "$REPO_DIR" "$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo 'no git')"
  check_installed
  check_config
  check_slots
  check_containers
  check_registrations
  diagnostics
  section 'Summary'
  printf '%d passed, %d failed\n' "$PASS" "$FAIL"
  printf 'report saved to %s\n' "$REPORT"
  ((FAIL == 0))
}

if [[ $EUID -ne 0 ]]; then
  echo 'error: run as root inside gh-runners: sudo scripts/check-phase3.sh' >&2
  exit 1
fi
for tool in docker systemctl jq dpkg-query journalctl; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "error: $tool not found; has install.sh run?" >&2
    exit 1
  }
done

# Tee through a pipe so the report file is complete when the script exits.
main 2>&1 | tee "$REPORT"
exit "${PIPESTATUS[0]}"
