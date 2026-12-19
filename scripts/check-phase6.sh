#!/usr/bin/env bash
# Phase 6 checks for demand-based (dynamic) slots. Runs inside the gh-runners distro, as root, from
# a checkout:
#   sudo scripts/check-phase6.sh
#
# Prints PASS/FAIL per check with evidence, then diagnostics, and saves the report to a file so it
# can be pasted back. Read-only. It never reads or prints the App key or any token: the helper
# script that mints a token (to list runners with the narrow permissions the idle watchdog uses)
# prints nothing but the token to a variable. Settings are reported as present or absent; repository
# names appear (they are the point of the report), the owner is replaced and so is the host name.
#
# Checks the state: installed files, configuration, the dispatcher unit, the demand snapshot, the
# claims, the dynamic slots, and the watchdog's token permissions against GitHub. The scenarios that
# need jobs (claim, idle timeout, dispatcher down) are in scripts/accept-phase6.sh.
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
REPORT=${REPORT:-/tmp/gh-runners-phase6-$(date +%Y%m%d-%H%M%S).txt}
CONFIG_DIR=/etc/gh-runners
RUNNERS_ENV=$CONFIG_DIR/runners.env
LIB_DIR=/usr/local/lib/gh-runners
RUN_DIR=/run/gh-runners
DISPATCHER_UNIT=runners-dispatcher.service

PASS=0
FAIL=0
OWNER=
SLOT_COUNT=3
declare -a DYNAMIC=() STATIC=() REPOS=()
ANY_REPO=0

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

# slot_env N CMD...: runs CMD with the environment slot N would get.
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
global() { setting 1 "$1"; }

# number NAME DEFAULT: the setting as a number (or the default when unset); empty when malformed.
number() {
  local v
  v=$(global "$1")
  v=${v:-$2}
  if [[ $v =~ ^[0-9]+$ ]]; then printf '%s' "$v"; fi
}

mask() {
  local -a args=(-u -e "s|$(hostname)|<host>|g")
  [[ -z $OWNER ]] || args+=(-e "s|$OWNER/|<owner>/|g")
  sed "${args[@]}"
}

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
  for src in host/systemd/runners-dispatcher.service slots/systemd/gh-runner@.service; do
    dest=/etc/systemd/system/$(basename "$src")
    if cmp -s "$REPO_DIR/$src" "$dest"; then pass "$dest"; else fail "$dest differs from the checkout"; fi
  done
  if command -v flock >/dev/null 2>&1; then pass 'flock is available (util-linux)'; else fail 'flock is missing (util-linux)'; fi
}

check_config() {
  section 'Configuration (names and shape only)'
  if [[ ! -f $RUNNERS_ENV ]]; then
    fail "$RUNNERS_ENV does not exist"
    return 1
  fi
  OWNER=$(global GITHUB_OWNER)
  SLOT_COUNT=$(global SLOT_COUNT)
  SLOT_COUNT=${SLOT_COUNT:-3}
  [[ $SLOT_COUNT =~ ^[0-9]+$ ]] || {
    fail "SLOT_COUNT is not a number: $SLOT_COUNT"
    SLOT_COUNT=0
  }
  local raw name n a poll max_age ttl idle
  raw=$(global RUNNER_REPOS)
  if [[ -z $raw ]]; then
    fail 'RUNNER_REPOS is not set (the dispatcher and dynamic slots need it)'
  elif [[ $raw =~ ^[[:space:]]*\*[[:space:]]*$ ]]; then
    ANY_REPO=1
    pass 'RUNNER_REPOS=*: every private repository the App is installed on is served'
  elif [[ $raw =~ ^[[:space:]]*[A-Za-z0-9._-]+([[:space:]]*,[[:space:]]*[A-Za-z0-9._-]+)*[[:space:]]*$ ]]; then
    IFS=, read -ra REPOS <<<"${raw//[[:space:]]/}"
    pass "RUNNER_REPOS lists ${#REPOS[@]} repositories: ${REPOS[*]}"
  else
    fail 'RUNNER_REPOS is neither * nor a comma separated list of repository names'
  fi
  for ((n = 1; n <= SLOT_COUNT; n++)); do
    a=$(setting "$n" ASSIGNMENT)
    case ${a:-static} in
      dynamic) DYNAMIC+=("$n") ;;
      static) STATIC+=("$n") ;;
      *) fail "slot $n: ASSIGNMENT must be static or dynamic, got: $a" ;;
    esac
  done
  printf '       static slots: %s; dynamic slots: %s\n' "${STATIC[*]:-none}" "${DYNAMIC[*]:-none}"
  if ((${#DYNAMIC[@]} > 0)); then pass "${#DYNAMIC[@]} dynamic slot(s)"; else fail 'no slot is dynamic (set ASSIGNMENT=dynamic in a slot-N.env, then restart that idle slot)'; fi
  for name in ASSIGN_POLL_SEC ASSIGN_MAX_AGE_SEC CLAIM_TTL_SEC RUNNER_IDLE_TIMEOUT_SEC; do
    if [[ -n $(global "$name") && -z $(number "$name" 0) ]]; then fail "$name is not a number"; fi
  done
  poll=$(number ASSIGN_POLL_SEC 15)
  max_age=$(number ASSIGN_MAX_AGE_SEC 60)
  ttl=$(number CLAIM_TTL_SEC 90)
  idle=$(number RUNNER_IDLE_TIMEOUT_SEC 120)
  printf '       ASSIGN_POLL_SEC=%s ASSIGN_MAX_AGE_SEC=%s CLAIM_TTL_SEC=%s RUNNER_IDLE_TIMEOUT_SEC=%s\n' \
    "${poll:-?}" "${max_age:-?}" "${ttl:-?}" "${idle:-?}"
  if [[ -n $poll && -n $max_age ]]; then
    if ((max_age >= 2 * poll + 5)); then
      pass 'ASSIGN_MAX_AGE_SEC leaves room for a missed poll (at least twice the poll interval)'
    else
      fail 'ASSIGN_MAX_AGE_SEC is too close to ASSIGN_POLL_SEC: a single slow poll would stop the slots'
    fi
  fi
  if [[ -n $idle ]]; then
    if ((idle >= 60)); then pass 'RUNNER_IDLE_TIMEOUT_SEC is at least 60 s (a runner needs time to connect)'; else fail 'RUNNER_IDLE_TIMEOUT_SEC is under 60 s: runners would be stopped before they connect'; fi
  fi
}

check_dispatcher() {
  section 'Dispatcher unit'
  local state restarts status
  if systemctl is-enabled --quiet "$DISPATCHER_UNIT" 2>/dev/null; then pass "$DISPATCHER_UNIT is enabled"; else fail "$DISPATCHER_UNIT is not enabled (install.sh enables it when RUNNER_REPOS is set and a slot is dynamic)"; fi
  state=$(systemctl is-active "$DISPATCHER_UNIT" || true)
  status=$(systemctl show "$DISPATCHER_UNIT" -p ExecMainStatus --value)
  case $state in
    active) pass "$DISPATCHER_UNIT is active" ;;
    failed)
      if [[ $status == 78 ]]; then
        fail "$DISPATCHER_UNIT is failed with exit code 78 (settings, credentials or the installation: the journal below says which)"
      else
        fail "$DISPATCHER_UNIT is failed (exit code $status)"
      fi
      ;;
    *) fail "$DISPATCHER_UNIT is $state" ;;
  esac
  restarts=$(systemctl show "$DISPATCHER_UNIT" -p NRestarts --value)
  if [[ $state != active ]]; then
    : # the restart count says nothing about a unit that is not running
  elif [[ $restarts =~ ^[0-9]+$ ]] && ((restarts <= 1)); then
    pass "the dispatcher restarted $restarts times since it was started"
  else
    fail "the dispatcher restarted ${restarts:-?} times (a loop? see the journal)"
  fi
  systemctl show "$DISPATCHER_UNIT" -p ActiveState,SubState,Result,ExecMainStatus,NRestarts | indent
}

check_snapshot() {
  section 'Demand snapshot'
  local snap=$RUN_DIR/demand.json now gen age max_age mode name
  max_age=$(number ASSIGN_MAX_AGE_SEC 60)
  # A restart removes the snapshot and the first cycle takes a moment (it polls every repository):
  # give a running dispatcher up to 90 s before calling it missing.
  if [[ ! -f $snap ]] && [[ $(systemctl is-active "$DISPATCHER_UNIT" 2>/dev/null || true) == active ]]; then
    show "waiting up to 90s for the first snapshot of the dispatcher"
    for _ in $(seq 1 45); do
      [[ -f $snap ]] && break
      sleep 2
    done
  fi
  if [[ ! -f $snap ]]; then
    fail "$snap does not exist (the dispatcher is not running, or has not finished its first cycle)"
    return
  fi
  mode=$(stat -c '%a %U' "$snap")
  if [[ $mode == '600 root' ]]; then pass 'the snapshot is 0600 root'; else fail "the snapshot is $mode, want 600 root"; fi
  if ! jq -e '(.generated_at | type) == "number" and (.repos | type) == "object"' "$snap" >/dev/null 2>&1; then
    fail 'the snapshot is not the expected JSON (generated_at number, repos object)'
    return
  fi
  pass 'the snapshot has the expected shape'
  now=$(date +%s)
  gen=$(jq -r '.generated_at | floor' "$snap")
  age=$((now - gen))
  if [[ -n $max_age ]] && ((age >= 0 && age <= max_age)); then
    pass "the snapshot is ${age}s old (limit ${max_age}s)"
  else
    fail "the snapshot is ${age}s old (limit ${max_age:-?}s): the dispatcher is stuck or the API is failing"
  fi
  if jq -e '[.repos[] | select((.queued | type) != "number" or (.idle_runners | type) != "number" or (.oldest_queued_at != null and (.oldest_queued_at | type) != "number"))] | length == 0' "$snap" >/dev/null 2>&1; then
    pass 'every entry has numeric queued and idle_runners and a numeric or null oldest_queued_at'
  else
    fail 'an entry in the snapshot has a malformed field'
  fi
  for name in "${REPOS[@]}"; do
    if jq -e --arg n "${name,,}" '.repos | keys | map(ascii_downcase) | index($n) != null' "$snap" >/dev/null 2>&1; then
      pass "RUNNER_REPOS entry $name is served (installed for the App, private, readable)"
    else
      fail "RUNNER_REPOS entry $name is not in the snapshot: not installed for the App, not private, or the poll was refused (the dispatcher journal says 'not served' or 'refused')"
    fi
  done
  if ((ANY_REPO)); then
    pass "any-repository mode: the snapshot holds $(jq '.repos | length' "$snap") private repositories of the installation"
  elif jq -e --argjson want "$(printf '%s\n' "${REPOS[@]:-}" | tr '[:upper:]' '[:lower:]' | jq -Rsc 'split("\n") | map(select(length > 0))')" \
    '[.repos | keys[] | ascii_downcase | select(. as $k | $want | index($k) | not)] | length == 0' "$snap" >/dev/null 2>&1; then
    pass 'the snapshot holds no repository outside RUNNER_REPOS'
  else
    fail 'the snapshot holds a repository that RUNNER_REPOS does not list'
  fi
  jq -r '.repos | to_entries[] | "\(.key): queued=\(.value.queued) idle_runners=\(.value.idle_runners) oldest_queued_age=\(if .value.oldest_queued_at then ('"$now"' - .value.oldest_queued_at | tostring) + "s" else "-" end)"' "$snap" | indent
}

check_claims() {
  section 'Claims'
  local dir=$RUN_DIR/claims f slot repo claimed registered ttl now n found=0 stale=0
  ttl=$(number CLAIM_TTL_SEC 90)
  now=$(date +%s)
  if [[ ! -d $dir ]]; then
    pass "no claims directory yet (no dynamic slot has claimed since the last boot)"
    return
  fi
  if [[ $(stat -c %a "$dir") == 700 ]]; then pass 'the claims directory is 0700'; else fail 'the claims directory is not 0700'; fi
  for f in "$dir"/slot-*; do
    [[ -f $f ]] || continue
    found=$((found + 1))
    slot=${f##*/slot-}
    if ! read -r repo claimed registered <"$f" || [[ ! $slot =~ ^[0-9]+$ || ! $claimed =~ ^[0-9]+$ ]]; then
      fail "claim file for slot $slot is malformed"
      continue
    fi
    n=$((now - claimed))
    printf '       slot %s: %s claimed %ss ago, %s\n' "$slot" "$repo" "$n" "$([[ $registered == - ]] && echo 'not registered yet' || echo 'registered')"
    if [[ " ${DYNAMIC[*]:-} " != *" $slot "* ]]; then
      fail "claim of slot $slot, which is not a dynamic slot"
      stale=1
    elif ! docker inspect "gh-runner-$slot" >/dev/null 2>&1 && [[ -n $ttl ]] && ((n > ttl + 30)); then
      fail "claim of slot $slot is ${n}s old and the slot has no container (the slot died or is stuck before docker run)"
      stale=1
    fi
  done
  if ((found == 0)); then pass 'no claims (all dynamic slots are idle or have not claimed)'; elif ((stale == 0)); then pass "$found claim(s), all well-formed and recent"; fi
}

check_slots() {
  section 'Dynamic slots'
  local n unit state c line
  for n in "${DYNAMIC[@]:-}"; do
    [[ -n $n ]] || continue
    unit=gh-runner@$n.service
    state=$(systemctl is-active "$unit" || true)
    case $state in
      active | activating) pass "$unit is $state" ;;
      *) fail "$unit is $state" ;;
    esac
    if docker inspect "gh-runner-$n" >/dev/null 2>&1; then
      pass "slot $n has a container: a runner is registered for demand or is running a job"
    else
      pass "slot $n has no container: waiting for demand"
    fi
    if [[ -n $(setting "$n" GITHUB_REPO) ]]; then
      line="slot $n also has GITHUB_REPO set (ignored in dynamic mode)"
      printf '       %s\n' "$line"
    fi
    c=$(systemctl show "$unit" -p NRestarts --value)
    printf '       slot %s restarts since its unit started: %s\n' "$n" "${c:-?}"
  done
}

# The idle watchdog reads the runner with a token limited to Administration and Metadata read and to
# one repository. That permission subset has not been tried against GitHub before this check.
check_watchdog_token() {
  section 'Idle watchdog token (read-only API call with the narrow permissions the watchdog uses)'
  local repo list rc=0
  repo=${REPOS[0]:-}
  if ((ANY_REPO)); then repo=$(jq -r '.repos | keys[0] // empty' "$RUN_DIR/demand.json" 2>/dev/null || true); fi
  [[ -n $repo ]] || {
    fail 'no repository to try (RUNNER_REPOS is empty, or with * the snapshot holds none)'
    return
  }
  # shellcheck disable=SC2016  # the single-quoted script is meant to expand in the inner bash
  list=$(slot_env 1 env LIB="$LIB_DIR" REPO="$repo" bash -c '
    set -euo pipefail
    export FAILURE_BACKOFF_SEC=0
    API_AUTH=$(GITHUB_REPO="$REPO" TOKEN_PERMISSIONS=administration:read,metadata:read "$LIB/app-token.sh")
    . "$LIB/common.sh"
    api GET "/repos/$GITHUB_OWNER/$REPO/actions/runners?per_page=100"
    api_expect "runner list" 200
    jq -r ".total_count" <<<"$HTTP_BODY"
  ' 2>&1) || rc=$?
  if ((rc == 0)); then
    pass "a token limited to administration:read and metadata:read lists the runners of $repo ($list registered)"
  else
    fail "the narrow watchdog token did not work for $repo; the watchdog would never stop an idle runner"
    show "$list"
  fi
}

diagnostics() {
  section 'Diagnostics'
  local host n
  host=$(hostname)
  printf -- '-- %s\n' "$RUN_DIR"
  { find "$RUN_DIR" -maxdepth 2 -printf "%M %u %s %p\n" 2>&1 || true; } | indent
  printf '\n-- journal: runners-dispatcher (last 15 lines)\n'
  { journalctl -u runners-dispatcher -n 15 --no-pager -o cat 2>&1 || true; } | sed "s|$host|<host>|g" | indent
  for n in "${DYNAMIC[@]:-}"; do
    [[ -n $n ]] || continue
    printf '\n-- journal: gh-runner@%s (last 10 lines)\n' "$n"
    { journalctl -u "gh-runner@$n" -n 10 --no-pager -o cat 2>&1 || true; } | sed "s|$host|<host>|g" | indent
  done
}

main() {
  printf 'gh-runners Phase 6 checks, %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'checkout: %s (%s)\n' "$REPO_DIR" "$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo 'no git')"
  check_installed
  if check_config; then
    check_dispatcher
    check_snapshot
    check_claims
    check_slots
    check_watchdog_token
  fi
  diagnostics
  section 'Summary'
  printf '%d passed, %d failed\n' "$PASS" "$FAIL"
  printf 'report saved to %s\n' "$REPORT"
  ((FAIL == 0))
}

if [[ $EUID -ne 0 ]]; then
  echo 'error: run as root inside gh-runners: sudo scripts/check-phase6.sh' >&2
  exit 1
fi
for tool in docker systemctl jq journalctl flock; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "error: $tool not found; has install.sh run?" >&2
    exit 1
  }
done
[[ -f $RUNNERS_ENV ]] && OWNER=$(global GITHUB_OWNER)

# Tee through a pipe so the report file is complete when the script exits.
main 2>&1 | mask | tee "$REPORT"
exit "${PIPESTATUS[0]}"
