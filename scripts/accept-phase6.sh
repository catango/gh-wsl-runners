#!/usr/bin/env bash
# Phase 6 acceptance scenarios (docs/slots.md, "Demand-based slots"), automated, with the evidence
# captured in a report. Runs inside the gh-runners distro, from a checkout, through sudo from your
# own login:
#   sudo scripts/accept-phase6.sh [idle] [claim] [timeout] [stale]     (no argument: all four, in that order)
#
#   idle     with no demand the dynamic slots hold no container, no registration and no claim
#   claim    a smoke run is served by dynamic slots only: every job succeeds on a dynamic slot's runner,
#            no more jobs run at once than there are dynamic slots, and the slots go back to idle.
#            Also records how a fresh JIT runner looks to the API (offline window), for the
#            idle-runner accounting of the dispatcher
#   timeout  a run is cancelled right after the first claim: the runner that registered for it takes no
#            job and the idle watchdog stops it; the slot returns to waiting
#   stale    with the dispatcher stopped the dynamic slots do not claim anything (no snapshot), and
#            they claim again once it runs (the dispatcher is restarted afterwards, also on Ctrl-C)
#
# Needs: at least one slot with ASSIGNMENT=dynamic, RUNNER_REPOS listing the smoke repository, no
# static slot on that repository (a static slot would take the jobs first and blur the result), the
# dispatcher running, and your own `gh` login (it starts and cancels the smoke workflow and lists
# runners; the GitHub App cannot dispatch workflows). It runs `gh` as the user who ran sudo.
#
# Writes $OUT_DIR (default /tmp/gh-runners-accept6-<time>, mode 0700):
#   report.txt   what to paste back: PASS/FAIL per check with evidence, owner and host masked
#   jobs.json    raw job list of the claim run (contains repository URLs: keep it local)
# It never reads the App key, never mints a token and never prints one. It does change the host
# while it runs: it dispatches smoke workflow runs, cancels them, and stops and starts
# runners-dispatcher.service during `stale`.
#
# Settings through the environment: SMOKE_REPO (default: the first entry of RUNNER_REPOS),
# SMOKE_WORKFLOW (default runner-smoke-test), EXPECTED_JOBS (default 6, the matrix size of the smoke
# workflow), CLAIM_TIMEOUT and RUN_TIMEOUT (seconds), OUT_DIR.
# Helpers called through wait_until and the EXIT trap look unreachable to shellcheck.
# shellcheck disable=SC2317
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT_DIR=${OUT_DIR:-/tmp/gh-runners-accept6-$(date +%Y%m%d-%H%M%S)}
REPORT=$OUT_DIR/report.txt
CONFIG_DIR=/etc/gh-runners
RUNNERS_ENV=$CONFIG_DIR/runners.env
RUN_DIR=/run/gh-runners
SMOKE_WORKFLOW=${SMOKE_WORKFLOW:-runner-smoke-test}
EXPECTED_JOBS=${EXPECTED_JOBS:-6}
CLAIM_TIMEOUT=${CLAIM_TIMEOUT:-120}
RUN_TIMEOUT=${RUN_TIMEOUT:-900}
DISPATCHER=runners-dispatcher.service

PASS=0
FAIL=0
GH_USER=
OWNER=
PREFIX=
SMOKE=
SMOKE_NAME=
IDLE_TIMEOUT=120
MAX_AGE=60
declare -a DYNAMIC=()
RUNNER_LIST=
BEFORE_IDS=
RUN_ID=
STOPPED_DISPATCHER=0
declare -a DISPATCHED=()

pass() {
  printf '[PASS] %s\n' "$1"
  PASS=$((PASS + 1))
}
fail() {
  printf '[FAIL] %s\n' "$1"
  FAIL=$((FAIL + 1))
}
section() { printf '\n== %s\n' "$1"; }
note() { printf '       %s\n' "$1"; }
indent() { sed 's/^/       /'; }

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

# setting N NAME: the value slot N would get (runners.env, then slot-N.env), empty if unset.
setting() {
  local n=$1
  (
    load_env "$RUNNERS_ENV"
    [[ ! -f $CONFIG_DIR/slot-$n.env ]] || load_env "$CONFIG_DIR/slot-$n.env"
    printenv "$2" 2>/dev/null || true
  )
}

mask() {
  local -a args=(-u -e "s|$(hostname)|<host>|g")
  [[ -z $OWNER ]] || args+=(-e "s|$OWNER/|<owner>/|g")
  sed "${args[@]}"
}

gh_user() { sudo -u "$GH_USER" -H gh "$@"; }

# wait_until LIMIT STEP CMD...: run CMD (in this shell) every STEP seconds until it succeeds.
wait_until() {
  local limit=$1 step=$2 start=$SECONDS
  shift 2
  while ! "$@"; do
    ((SECONDS - start < limit)) || return 1
    sleep "$step"
  done
}

# refresh_runners: RUNNER_LIST = "name status busy=bool" per runner registered on the smoke
# repository. Fails if the API call fails, so an outage is never read as "no runners".
refresh_runners() {
  RUNNER_LIST=$(gh_user api "repos/$SMOKE/actions/runners?per_page=100" \
    --jq '.runners[] | "\(.name) \(.status) busy=\(.busy)"' 2>/dev/null) || return 1
}

# dyn_regex: matches the name of a runner a dynamic slot registered.
dyn_regex() { printf '^%s-(%s)-[0-9]+$' "$PREFIX" "$(IFS='|'; printf '%s' "${DYNAMIC[*]}")"; }

dynamic_runners() { refresh_runners && { grep -E "$(dyn_regex | sed 's/\$$/ /')" <<<"$RUNNER_LIST" || true; }; }

no_containers() {
  local n
  for n in "${DYNAMIC[@]}"; do
    ! docker inspect "gh-runner-$n" >/dev/null 2>&1 || return 1
  done
}

no_claims() {
  local n
  for n in "${DYNAMIC[@]}"; do
    [[ ! -e $RUN_DIR/claims/slot-$n ]] || return 1
  done
}

some_claim() {
  local n
  for n in "${DYNAMIC[@]}"; do
    if [[ -e $RUN_DIR/claims/slot-$n ]] || docker inspect "gh-runner-$n" >/dev/null 2>&1; then return 0; fi
  done
  return 1
}

# all_idle: the dynamic slots are active and hold no container, no registration and no claim.
all_idle() {
  local n
  no_containers && no_claims || return 1
  for n in "${DYNAMIC[@]}"; do
    [[ $(systemctl is-active "gh-runner@$n.service" || true) == active ]] || return 1
  done
  refresh_runners || return 1
  ! grep -Eq "$(dyn_regex | sed 's/\$$/ /')" <<<"$RUNNER_LIST"
}

list_run_ids() {
  gh_user run list --repo "$SMOKE" --workflow "$SMOKE_WORKFLOW" -L 30 --json databaseId --jq '.[].databaseId' 2>/dev/null
}

# dispatch: starts the smoke workflow; RUN_ID = the new run.
new_run() {
  local ids
  ids=$(list_run_ids) || return 1
  RUN_ID=$(grep -vxF "$BEFORE_IDS" <<<"$ids" | head -1) || true
  [[ -n $RUN_ID ]]
}
dispatch() {
  BEFORE_IDS=$(list_run_ids) || BEFORE_IDS=
  if ! gh_user workflow run "$SMOKE_WORKFLOW" --repo "$SMOKE" >/dev/null 2>&1; then
    fail "could not start workflow $SMOKE_WORKFLOW"
    return 1
  fi
  if ! wait_until 90 3 new_run; then
    fail 'the new workflow run did not appear within 90s'
    return 1
  fi
  DISPATCHED+=("$RUN_ID")
  note "started $SMOKE_WORKFLOW, run id $RUN_ID"
}

run_completed() { [[ $(gh_user run view "$1" --repo "$SMOKE" --json status --jq .status 2>/dev/null) == completed ]]; }
cancel_run() { gh_user run cancel "$1" --repo "$SMOKE" >/dev/null 2>&1 || true; }

journal_since() {
  { journalctl -u "$1" --since "$2" --no-pager -o cat 2>&1 || true; } | indent
}

smoke_idle() {
  local queued running
  queued=$(gh_user run list --repo "$SMOKE" --status queued --json databaseId --jq length 2>/dev/null) || queued='?'
  running=$(gh_user run list --repo "$SMOKE" --status in_progress --json databaseId --jq length 2>/dev/null) || running='?'
  if [[ $queued == 0 && $running == 0 ]]; then
    pass 'no queued or running workflow runs in the smoke repository'
    return 0
  fi
  fail "the smoke repository has $queued queued and $running running workflow runs: wait for them or cancel them, then run this again"
  return 1
}

# shellcheck disable=SC2016  # $e is a jq variable
JQ_MAX_CONCURRENT='[.jobs[] | select(.started_at and .completed_at) | ({t: .started_at, d: 1}, {t: .completed_at, d: -1})]
  | sort_by([.t, .d])
  | reduce .[] as $e ({cur: 0, max: 0}; .cur += $e.d | .max = ([.max, .cur] | max))
  | .max'

cleanup() {
  local id
  if [[ $STOPPED_DISPATCHER == 1 ]]; then
    systemctl start "$DISPATCHER" 2>/dev/null || true
  fi
  for id in "${DISPATCHED[@]:-}"; do
    [[ -n $id ]] || continue
    run_completed "$id" 2>/dev/null || cancel_run "$id"
  done
}

preflight() {
  section 'Preflight'
  local ok=1 tool n repos first
  for tool in docker systemctl jq journalctl sudo; do
    command -v "$tool" >/dev/null 2>&1 || {
      fail "$tool not found; has install.sh run?"
      ok=0
    }
  done
  if [[ -z $GH_USER || $GH_USER == root ]]; then
    fail 'run it through sudo from your own login (sudo scripts/accept-phase6.sh): it needs your gh login'
    return 1
  fi
  if gh_user auth status >/dev/null 2>&1; then pass "gh is logged in for $GH_USER"; else
    fail "gh is not logged in for $GH_USER (run gh auth login as that user)"
    ok=0
  fi
  [[ -f $RUNNERS_ENV ]] || {
    fail "$RUNNERS_ENV does not exist"
    return 1
  }
  PREFIX=$(setting 1 RUNNER_NAME_PREFIX)
  repos=$(setting 1 RUNNER_REPOS)
  first=${repos%%,*}
  first=${first//[[:space:]]/}
  SMOKE_NAME=${SMOKE_REPO:-$first}
  SMOKE="$OWNER/$SMOKE_NAME"
  IDLE_TIMEOUT=$(setting 1 RUNNER_IDLE_TIMEOUT_SEC)
  IDLE_TIMEOUT=${IDLE_TIMEOUT:-120}
  MAX_AGE=$(setting 1 ASSIGN_MAX_AGE_SEC)
  MAX_AGE=${MAX_AGE:-60}
  if [[ -z $OWNER || -z $PREFIX || -z $SMOKE_NAME ]]; then
    fail 'GITHUB_OWNER, RUNNER_NAME_PREFIX or RUNNER_REPOS is not set'
    return 1
  fi
  if ! grep -qiE "(^|,)[[:space:]]*${SMOKE_NAME}[[:space:]]*(,|$)" <<<"$repos"; then
    fail "the smoke repository ${SMOKE/$OWNER\//<owner>/} is not in RUNNER_REPOS"
    ok=0
  fi
  local count
  count=$(setting 1 SLOT_COUNT)
  count=${count:-3}
  for ((n = 1; n <= count; n++)); do
    if [[ $(setting "$n" ASSIGNMENT) == dynamic ]]; then
      DYNAMIC+=("$n")
    elif [[ $(setting "$n" GITHUB_REPO | tr '[:upper:]' '[:lower:]') == "${SMOKE_NAME,,}" ]]; then
      fail "slot $n is static on ${SMOKE/$OWNER\//<owner>/}: it would take the jobs before a dynamic slot (make it dynamic, or point it elsewhere, for this acceptance)"
      ok=0
    fi
  done
  if ((${#DYNAMIC[@]} > 0)); then
    pass "dynamic slots: ${DYNAMIC[*]}; smoke repository ${SMOKE/$OWNER\//<owner>/}; idle timeout ${IDLE_TIMEOUT}s"
  else
    fail 'no slot is dynamic (ASSIGNMENT=dynamic in a slot-N.env, restart that idle slot)'
    ok=0
  fi
  if [[ $(systemctl is-active "$DISPATCHER" || true) == active ]]; then pass "$DISPATCHER is active"; else
    fail "$DISPATCHER is not active (sudo scripts/check-phase6.sh says why)"
    ok=0
  fi
  [[ $ok == 1 ]]
}

scenario_idle() {
  section 'idle. No demand: dynamic slots hold nothing'
  smoke_idle || return 0
  if wait_until 90 3 all_idle; then
    pass "all dynamic slots (${DYNAMIC[*]}) are active with no container, no registration and no claim"
  else
    fail 'a dynamic slot still holds a container, a claim or a registered runner after 90s with no demand'
    no_containers || note 'a container exists: sudo docker ps --filter name=gh-runner-'
    no_claims || note "a claim exists: ls $RUN_DIR/claims"
    dynamic_runners | indent
    return 0
  fi
  local q
  q=$(jq -r --arg r "${SMOKE_NAME,,}" '[.repos | to_entries[] | select(.key | ascii_downcase == $r) | .value.queued][0] // "missing"' "$RUN_DIR/demand.json" 2>/dev/null) || q=unreadable
  if [[ $q == 0 ]]; then pass 'the snapshot says queued=0 for the smoke repository'; else fail "the snapshot says queued=$q for the smoke repository"; fi
}

# observe: while run $1 is not completed, record how the dynamic slots' runners look to the API
# for the first 120 s: the first status seen for each runner and when. Fills OFFLINE_SEEN.
OFFLINE_SEEN=0
observe() {
  local id=$1 start=$SECONDS t line name status busy
  local -A seen=()
  while ! run_completed "$id"; do
    ((SECONDS - start < RUN_TIMEOUT)) || return 1
    t=$((SECONDS - start))
    if ((t < 120)) && refresh_runners; then
      while IFS= read -r line; do
        [[ -n $line ]] || continue
        read -r name status busy <<<"$line"
        [[ $name =~ $(dyn_regex) ]] || continue
        if [[ -z ${seen[$name]:-} ]]; then
          seen[$name]=$status
          note "+${t}s first sight of runner ${name%-*}-<epoch>: $status $busy"
          [[ $status != offline ]] || OFFLINE_SEEN=1
        fi
      done < <(grep -E "^$PREFIX-" <<<"$RUNNER_LIST" || true)
    fi
    sleep 2
  done
}

scenario_claim() {
  section 'claim. A smoke run is served by dynamic slots only'
  smoke_idle || return 0
  all_idle || {
    fail 'the dynamic slots are not idle at the start (run the idle scenario first)'
    return 0
  }
  local since id start=$SECONDS
  since=$(date '+%Y-%m-%d %H:%M:%S')
  dispatch || return 0
  id=$RUN_ID
  if wait_until "$CLAIM_TIMEOUT" 2 some_claim; then
    pass "a dynamic slot claimed demand $((SECONDS - start))s after the dispatch"
  else
    fail "no dynamic slot claimed anything within ${CLAIM_TIMEOUT}s (journal of the dispatcher and the slots below)"
    journal_since "$DISPATCHER" "$since"
    cancel_run "$id"
    return 0
  fi
  if ! observe "$id"; then
    fail "the run did not complete within ${RUN_TIMEOUT}s"
    return 0
  fi
  note "run completed after $((SECONDS - start))s"
  if ((OFFLINE_SEEN)); then
    note 'a fresh JIT runner was first seen OFFLINE: the dispatcher counts it as idle for RUNNER_IDLE_TIMEOUT_SEC + 60 s, as designed'
  else
    note 'no runner was first seen offline: either GitHub shows a JIT runner online at once, or it appears after it connected; the idle accounting covers both'
  fi

  local conclusion ok max names distinct bad=0 name
  conclusion=$(gh_user run view "$id" --repo "$SMOKE" --json conclusion --jq .conclusion 2>/dev/null) || conclusion='?'
  if [[ $conclusion == success ]]; then pass 'the run concluded: success'; else fail "the run concluded: $conclusion"; fi
  if ! gh_user api "repos/$SMOKE/actions/runs/$id/jobs?per_page=100" >"$OUT_DIR/jobs.json" 2>/dev/null; then
    fail 'could not read the job list of the run'
    return 0
  fi
  ok=$(jq '[.jobs[] | select(.conclusion == "success")] | length' "$OUT_DIR/jobs.json")
  if [[ $ok == "$EXPECTED_JOBS" ]]; then pass "$ok of $EXPECTED_JOBS jobs succeeded"; else fail "$ok of $EXPECTED_JOBS jobs succeeded"; fi
  names=$(jq -r '.jobs[].runner_name' "$OUT_DIR/jobs.json" | sort -u)
  distinct=$(wc -l <<<"$names")
  for name in $names; do
    [[ $name =~ $(dyn_regex) ]] || {
      bad=1
      note "job ran on $name, which is not a dynamic slot's runner"
    }
  done
  if ((bad == 0)); then pass "every job ran on a dynamic slot's runner ($distinct distinct runners)"; else fail 'a job ran on a runner that is not a dynamic slot'; fi
  max=$(jq "$JQ_MAX_CONCURRENT" "$OUT_DIR/jobs.json")
  if ((max >= 1 && max <= ${#DYNAMIC[@]})); then
    pass "at most $max jobs at the same time, with ${#DYNAMIC[@]} dynamic slot(s)"
  else
    fail "$max jobs at the same time with ${#DYNAMIC[@]} dynamic slot(s)"
  fi
  if ((${#DYNAMIC[@]} >= 2 && distinct < 2)); then fail 'only one runner served the run although two or more dynamic slots exist'; fi
  if wait_until 150 3 all_idle; then
    pass 'the dynamic slots went back to idle: no container, no registration, no claim'
  else
    fail 'a dynamic slot did not return to idle within 150s of the run completing'
  fi
}

scenario_timeout() {
  section 'timeout. A runner that takes no job is stopped by the idle watchdog'
  smoke_idle || return 0
  all_idle || {
    fail 'the dynamic slots are not idle at the start'
    return 0
  }
  local since id stops
  since=$(date '+%Y-%m-%d %H:%M:%S')
  dispatch || return 0
  id=$RUN_ID
  if ! wait_until "$CLAIM_TIMEOUT" 1 some_claim; then
    fail "no dynamic slot claimed anything within ${CLAIM_TIMEOUT}s"
    cancel_run "$id"
    return 0
  fi
  cancel_run "$id"
  pass 'cancelled the run right after the first claim, so its runner has nothing to do'
  if wait_until "$((IDLE_TIMEOUT + 150))" 3 all_idle; then
    pass "the dynamic slots returned to idle within $((IDLE_TIMEOUT + 150))s: containers gone, runners deregistered, claims removed"
  else
    fail "a dynamic slot still holds a container, claim or runner after $((IDLE_TIMEOUT + 150))s"
    return 0
  fi
  stops=0
  local n
  for n in "${DYNAMIC[@]}"; do
    if journalctl -u "gh-runner@$n" --since "$since" --no-pager -o cat 2>/dev/null | grep -q 'took no job'; then stops=$((stops + 1)); fi
  done
  if ((stops >= 1)); then
    pass "the idle watchdog stopped the container of $stops slot(s) (journal: 'took no job')"
  else
    fail 'no slot journal shows the watchdog stopping a container: the cancel came after the runner took the job (run this scenario again), or the watchdog did not work'
    for n in "${DYNAMIC[@]}"; do
      note "journal of slot $n since the dispatch:"
      journal_since "gh-runner@$n.service" "$since"
    done
  fi
}

scenario_stale() {
  section 'stale. With the dispatcher stopped nothing is claimed; it resumes when it runs'
  smoke_idle || return 0
  all_idle || {
    fail 'the dynamic slots are not idle at the start'
    return 0
  }
  local since id start n warned=0
  since=$(date '+%Y-%m-%d %H:%M:%S')
  systemctl stop "$DISPATCHER"
  STOPPED_DISPATCHER=1
  note "stopped $DISPATCHER"
  if wait_until 15 1 test ! -e "$RUN_DIR/demand.json"; then
    pass 'the snapshot was removed when the dispatcher stopped (nothing stale to trust)'
  else
    fail 'the snapshot is still there after the dispatcher stopped'
  fi
  dispatch || return 0
  id=$RUN_ID
  note "waiting $((MAX_AGE + 20))s: a dynamic slot must not claim without a snapshot"
  sleep "$((MAX_AGE + 20))"
  if no_claims && no_containers; then
    pass 'no dynamic slot claimed or registered while the dispatcher was down'
  else
    fail 'a dynamic slot claimed demand although the dispatcher was down'
  fi
  for n in "${DYNAMIC[@]}"; do
    if journalctl -u "gh-runner@$n" --since "$since" --no-pager -o cat 2>/dev/null | grep -q 'no demand snapshot'; then warned=1; fi
  done
  if ((warned)); then pass "a waiting slot warned in its journal: 'no demand snapshot (is runners-dispatcher running?)'"; else fail 'no slot journal carries the missing-snapshot warning'; fi
  systemctl start "$DISPATCHER"
  STOPPED_DISPATCHER=0
  start=$SECONDS
  if wait_until "$CLAIM_TIMEOUT" 2 some_claim; then
    pass "claims resumed $((SECONDS - start))s after the dispatcher started"
  else
    fail "no dynamic slot claimed within ${CLAIM_TIMEOUT}s of the dispatcher starting"
  fi
  cancel_run "$id"
  if wait_until "$((IDLE_TIMEOUT + 150))" 3 all_idle; then
    pass 'the cancelled run left the dynamic slots idle again'
  else
    fail "the dynamic slots are not idle $((IDLE_TIMEOUT + 150))s after the cancel"
  fi
}

summary() {
  section 'Summary'
  printf '%d passed, %d failed\n' "$PASS" "$FAIL"
  printf 'report: %s\n' "$REPORT"
  printf 'other files in %s: jobs.json (if claim ran; keep it local)\n' "$OUT_DIR"
}

main() {
  trap cleanup EXIT
  trap 'exit 130' INT TERM
  printf 'gh-runners Phase 6 acceptance, %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'checkout: %s (%s)\n' "$REPO_DIR" "$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo 'no git')"
  if ! preflight; then
    summary
    return 1
  fi
  local s
  for s in "${SCENARIOS[@]}"; do
    case $s in
      idle) scenario_idle ;;
      claim) scenario_claim ;;
      timeout) scenario_timeout ;;
      stale) scenario_stale ;;
    esac
  done
  summary
  ((FAIL == 0))
}

if [[ $EUID -ne 0 ]]; then
  echo 'error: run it through sudo inside gh-runners: sudo scripts/accept-phase6.sh' >&2
  exit 1
fi
SCENARIOS=("$@")
((${#SCENARIOS[@]} > 0)) || SCENARIOS=(idle claim timeout stale)
for s in "${SCENARIOS[@]}"; do
  case $s in
    idle | claim | timeout | stale) ;;
    *)
      echo "error: unknown scenario '$s' (idle, claim, timeout or stale)" >&2
      exit 2
      ;;
  esac
done
GH_USER=${SUDO_USER:-}
if [[ -f $RUNNERS_ENV ]]; then OWNER=$(setting 1 GITHUB_OWNER); fi
(umask 077 && mkdir -p "$OUT_DIR")

# Tee through a pipe so the report file is complete when the script exits.
main 2>&1 | mask | tee "$REPORT"
exit "${PIPESTATUS[0]}"
