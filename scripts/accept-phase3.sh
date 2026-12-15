#!/usr/bin/env bash
# Phase 3 acceptance scenarios 4b-4d (docs/slots.md), automated, with the evidence captured in files.
# Runs inside the gh-runners distro, from a checkout, through sudo from your own login:
#   sudo scripts/accept-phase3.sh [4b] [4c] [4d]        (no argument: all three, in that order)
#
#   4b  all slots: three jobs run at the same time on distinct runners, the rest queue, the
#       smoke run succeeds, scripts/check-phase3.sh passes while the slots are waiting
#   4c  stopping a listening slot removes its registration; the slot then comes back
#   4d  a slot pointed at this public repository ends failed with exit code 78 and registers nothing
#       (the slot is put back afterwards, also on Ctrl-C)
#
# 4a (one slot end to end) needs SLOT_COUNT=1 and is not repeated here.
#
# Needs: SLOT_COUNT=3 with all three slots on the private smoke repository (slot-N.env overrides
# count), a digest-pinned image, and your own `gh` login (it starts the smoke workflow and lists
# runners; the GitHub App cannot dispatch workflows). It runs `gh` as the user who ran sudo.
#
# Writes $OUT_DIR (default /tmp/gh-runners-accept-<time>, mode 0700):
#   report.txt         what to paste back: PASS/FAIL per check with evidence, owner and host masked
#   check-phase3.txt   the full output of scripts/check-phase3.sh from 4b
#   jobs.json          raw job list of the smoke run (contains repository URLs: keep it local)
# It never reads the App key, never mints a token and never prints one. Journals of the slots do not
# contain tokens or JIT configs by design. It does change the host while it runs: it stops and
# starts slot 1, restarts slot 3 and writes /etc/gh-runners/slot-3.env during 4d, and starts one
# smoke workflow run. It restores slot 3 on exit.
#
# Settings through the environment: SMOKE_WORKFLOW (default runner-smoke-test), PUBLIC_REPO (the
# public repository name under GITHUB_OWNER, default gh-wsl-runners), EXPECTED_JOBS (default 6, the
# matrix size of the smoke workflow), LISTEN_TIMEOUT and RUN_TIMEOUT (seconds), OUT_DIR.
# Helpers called through wait_until and the EXIT trap look unreachable to shellcheck.
# shellcheck disable=SC2317
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT_DIR=${OUT_DIR:-/tmp/gh-runners-accept-$(date +%Y%m%d-%H%M%S)}
REPORT=$OUT_DIR/report.txt
CONFIG_DIR=/etc/gh-runners
RUNNERS_ENV=$CONFIG_DIR/runners.env
SMOKE_WORKFLOW=${SMOKE_WORKFLOW:-runner-smoke-test}
PUBLIC_REPO=${PUBLIC_REPO:-gh-wsl-runners}
EXPECTED_JOBS=${EXPECTED_JOBS:-6}
LISTEN_TIMEOUT=${LISTEN_TIMEOUT:-150}
RUN_TIMEOUT=${RUN_TIMEOUT:-900}

PASS=0
FAIL=0
GH_USER=
OWNER=
PREFIX=
SMOKE=
SLOT_COUNT=0
READY_NAME=
RUNNER_LIST=
BEFORE_IDS=
RUN_ID=
SLOT3_TOUCHED=0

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
now() { date '+%Y-%m-%d %H:%M:%S'; }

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

# Everything printed is masked: the machine's host name and the owner in "<owner>/<repo>".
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

# slot_ready N: slot N has an online, idle runner registered. Sets READY_NAME.
slot_ready() {
  local name
  refresh_runners || return 1
  name=$(awk -v p="$PREFIX-$1-" 'index($1, p) == 1 && $2 == "online" && $3 == "busy=false" { print $1; exit }' <<<"$RUNNER_LIST")
  [[ -n $name ]] || return 1
  READY_NAME=$name
}

# runner_gone NAME: the API answered and NAME is not in the list.
runner_gone() {
  refresh_runners || return 1
  ! grep -q "^$1 " <<<"$RUNNER_LIST"
}

# slot_prop N NAME: a systemd property of slot N's unit.
slot_prop() { systemctl show "gh-runner@$1.service" -p "$2" --value; }

slot_failed() { [[ $(slot_prop "$1" ActiveState) == failed ]]; }

# need_slots K: the scenario needs K slots, all on the same repository as slot 1.
need_slots() {
  local k=$1 n
  if ((SLOT_COUNT < k)); then
    fail "SLOT_COUNT is $SLOT_COUNT but this scenario needs $k (set it in runners.env, run sudo ./install.sh, run this again)"
    return 1
  fi
  for ((n = 2; n <= k; n++)); do
    if [[ $(setting "$n" GITHUB_REPO) != "$(setting 1 GITHUB_REPO)" ]]; then
      fail "slot $n is not on the same repository as slot 1 (check /etc/gh-runners/slot-$n.env)"
      return 1
    fi
  done
}

# smoke_idle: no workflow run of the smoke repository is queued or running; leftovers would take
# the slots' jobs and blur what the scenario measures.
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

list_run_ids() {
  gh_user run list --repo "$SMOKE" --workflow "$SMOKE_WORKFLOW" -L 30 --json databaseId --jq '.[].databaseId' 2>/dev/null
}

# new_run: RUN_ID = the newest run of the smoke workflow that was not there before the dispatch.
new_run() {
  local ids
  ids=$(list_run_ids) || return 1
  RUN_ID=$(grep -vxF "$BEFORE_IDS" <<<"$ids" | head -1) || true
  [[ -n $RUN_ID ]]
}

run_completed() { [[ $(gh_user run view "$1" --repo "$SMOKE" --json status --jq .status 2>/dev/null) == completed ]]; }

journal_since() {
  { journalctl -u "$1" --since "$2" --no-pager -o cat 2>&1 || true; } | indent
}

# The job filters run on the REST job list of one run ({"jobs": [{runner_name, started_at, ...}]}).
# Highest number of jobs running at the same time; at equal seconds an end counts before a start,
# so the result is never too high.
# shellcheck disable=SC2016  # $e is a jq variable
JQ_MAX_CONCURRENT='[.jobs[] | select(.started_at and .completed_at) | ({t: .started_at, d: 1}, {t: .completed_at, d: -1})]
  | sort_by([.t, .d])
  | reduce .[] as $e ({cur: 0, max: 0}; .cur += $e.d | .max = ([.max, .cur] | max))
  | .max'
JQ_DISTINCT_RUNNERS='[.jobs[].runner_name] | unique | length'
JQ_DISTINCT_SLOTS='[.jobs[].runner_name | sub("-[0-9]+$"; "")] | unique | length'
JQ_SUCCEEDED='[.jobs[] | select(.conclusion == "success")] | length'
JQ_TABLE='.jobs | sort_by(.started_at)[] | [.name, .conclusion, .runner_name, .started_at, .completed_at] | @tsv'

restore_slot3() {
  [[ $SLOT3_TOUCHED == 1 ]] || return 0
  local f=$CONFIG_DIR/slot-3.env
  if [[ -f $OUT_DIR/slot-3.env.orig ]]; then
    cp -p "$OUT_DIR/slot-3.env.orig" "$f"
    rm -f "$OUT_DIR/slot-3.env.orig"
  else
    rm -f "$f"
  fi
  SLOT3_TOUCHED=0
  systemctl reset-failed gh-runner@3.service 2>/dev/null || true
  systemctl start gh-runner@3.service 2>/dev/null || true
}

cleanup() {
  restore_slot3 >/dev/null 2>&1 || true
}

preflight() {
  section 'Preflight'
  local ok=1 tool
  for tool in docker systemctl jq journalctl sudo; do
    command -v "$tool" >/dev/null 2>&1 || {
      fail "$tool not found; has install.sh run?"
      ok=0
    }
  done
  if [[ -z $GH_USER || $GH_USER == root ]]; then
    fail 'run it through sudo from your own login (sudo scripts/accept-phase3.sh): it needs your gh login'
    return 1
  fi
  if gh_user auth status >/dev/null 2>&1; then
    pass "gh is logged in for $GH_USER"
  else
    fail "gh is not logged in for $GH_USER (run gh auth login as that user)"
    ok=0
  fi
  [[ -f $RUNNERS_ENV ]] || {
    fail "$RUNNERS_ENV does not exist"
    return 1
  }
  SLOT_COUNT=$(setting 1 SLOT_COUNT)
  SLOT_COUNT=${SLOT_COUNT:-3}
  [[ $SLOT_COUNT =~ ^[0-9]+$ ]] || SLOT_COUNT=0
  PREFIX=$(setting 1 RUNNER_NAME_PREFIX)
  SMOKE="$OWNER/$(setting 1 GITHUB_REPO)"
  if [[ -n $OWNER && -n $PREFIX && $SMOKE != */ ]]; then
    pass "SLOT_COUNT=$SLOT_COUNT, runner prefix $PREFIX, slot 1 repository ${SMOKE/$OWNER\//<owner>/}"
  else
    fail 'GITHUB_OWNER, GITHUB_REPO or RUNNER_NAME_PREFIX is not set'
    ok=0
  fi
  [[ $ok == 1 ]]
}

scenario_4b() {
  section '4b. All slots: three jobs at the same time, three queued'
  need_slots 3 || return 0
  smoke_idle || return 0
  local n start=$SECONDS
  for ((n = 1; n <= 3; n++)); do
    if wait_until "$LISTEN_TIMEOUT" 3 slot_ready "$n"; then
      pass "slot $n is listening as $READY_NAME"
    else
      fail "slot $n has no idle online runner after ${LISTEN_TIMEOUT}s (journal: sudo journalctl -u gh-runner@$n -n 30 -o cat)"
      return 0
    fi
  done
  note "all slots listening after $((SECONDS - start))s"

  local rc=0
  REPORT=$OUT_DIR/check-phase3.txt "$REPO_DIR/scripts/check-phase3.sh" >/dev/null 2>&1 || rc=$?
  if ((rc == 0)); then
    pass 'scripts/check-phase3.sh passes with all slots waiting'
  else
    fail "scripts/check-phase3.sh failed (exit $rc); failing checks:"
  fi
  { grep -E '^\[FAIL\]|passed, .* failed' "$OUT_DIR/check-phase3.txt" || true; } | indent

  local id
  BEFORE_IDS=$(list_run_ids) || BEFORE_IDS=
  if ! gh_user workflow run "$SMOKE_WORKFLOW" --repo "$SMOKE" >/dev/null 2>&1; then
    fail "could not start workflow $SMOKE_WORKFLOW"
    return 0
  fi
  pass "started workflow $SMOKE_WORKFLOW"
  if ! wait_until 90 3 new_run; then
    fail 'the new workflow run did not appear within 90s'
    return 0
  fi
  id=$RUN_ID
  note "run id $id"
  start=$SECONDS
  if wait_until "$RUN_TIMEOUT" 5 run_completed "$id"; then
    note "run completed after $((SECONDS - start))s"
  else
    fail "the run did not complete within ${RUN_TIMEOUT}s (still queued or running; slots keep working on it)"
    return 0
  fi

  local conclusion
  conclusion=$(gh_user run view "$id" --repo "$SMOKE" --json conclusion --jq .conclusion 2>/dev/null) || conclusion='?'
  if [[ $conclusion == success ]]; then pass 'the run concluded: success'; else fail "the run concluded: $conclusion"; fi

  if ! gh_user api "repos/$SMOKE/actions/runs/$id/jobs?per_page=100" >"$OUT_DIR/jobs.json" 2>/dev/null; then
    fail 'could not read the jobs of the run'
    return 0
  fi
  printf '       %s\n' 'job, conclusion, runner, started, completed:'
  jq -r "$JQ_TABLE" "$OUT_DIR/jobs.json" | indent
  local total ok runners slots conc
  total=$(jq '.jobs | length' "$OUT_DIR/jobs.json")
  ok=$(jq "$JQ_SUCCEEDED" "$OUT_DIR/jobs.json")
  runners=$(jq "$JQ_DISTINCT_RUNNERS" "$OUT_DIR/jobs.json")
  slots=$(jq "$JQ_DISTINCT_SLOTS" "$OUT_DIR/jobs.json")
  conc=$(jq "$JQ_MAX_CONCURRENT" "$OUT_DIR/jobs.json")
  if ((total == EXPECTED_JOBS && ok == total)); then pass "$ok of $total jobs succeeded"; else fail "$ok of $total jobs succeeded (expected $EXPECTED_JOBS, all successful)"; fi
  if ((runners == total)); then pass "$runners distinct runner names (one fresh runner per job)"; else fail "$runners distinct runner names for $total jobs"; fi
  if ((slots == 3)); then pass 'jobs ran on all 3 slots'; else fail "jobs ran on $slots slots, expected 3"; fi
  if ((conc == 3)); then pass 'at most and at least 3 jobs ran at the same time'; else fail "highest number of jobs running at the same time: $conc, expected 3"; fi

  local hosts
  # The log also echoes the workflow's command line ("job N on $HOSTNAME ..."): the host class has no $.
  hosts=$(gh_user run view "$id" --repo "$SMOKE" --log 2>/dev/null | grep -oE 'job [0-9]+ on [A-Za-z0-9.-]+ \([^)]*\)' | sort -u) || hosts=
  printf '       %s\n' 'identify step of each job (job, container host name, runner):'
  indent <<<"$hosts"
  if (($(awk '{ print $4 }' <<<"$hosts" | sort -u | grep -c .) == total)); then
    pass "$total distinct container host names"
  else
    fail "container host names are not $total distinct values (see above)"
  fi
}

scenario_4c() {
  section '4c. Stopping a slot removes its registration'
  need_slots 1 || return 0
  if ! wait_until "$LISTEN_TIMEOUT" 3 slot_ready 1; then
    fail "slot 1 has no idle online runner after ${LISTEN_TIMEOUT}s"
    return 0
  fi
  local name=$READY_NAME since
  pass "slot 1 is listening as $name"
  since=$(now)
  systemctl stop gh-runner@1.service
  if [[ $(slot_prop 1 ActiveState) == inactive && $(slot_prop 1 Result) == success ]]; then
    pass 'a deliberate stop ends the unit inactive with Result=success (not failed)'
  else
    fail "after a deliberate stop the unit is $(slot_prop 1 ActiveState) with Result=$(slot_prop 1 Result), expected inactive and success"
  fi
  if wait_until 20 1 runner_gone "$name"; then
    pass "runner $name is gone from GitHub after systemctl stop"
  else
    fail "runner $name is still registered 20s after systemctl stop (or the API call failed)"
  fi
  if [[ -z $(docker ps -aq --filter name=^gh-runner-1$) ]]; then pass 'container gh-runner-1 is gone'; else fail 'container gh-runner-1 still exists'; fi
  note 'journal since the stop:'
  journal_since gh-runner@1.service "$since"
  systemctl start gh-runner@1.service
  if wait_until "$LISTEN_TIMEOUT" 3 slot_ready 1; then
    pass "slot 1 is back, listening as $READY_NAME"
  else
    fail 'slot 1 did not come back (sudo systemctl start gh-runner@1)'
  fi
}

scenario_4d() {
  section '4d. A slot pointed at a public repository is refused'
  need_slots 3 || return 0
  smoke_idle || return 0
  local f=$CONFIG_DIR/slot-3.env since restarts state status
  note "slot 3 is pointed at $PUBLIC_REPO for this test and restored afterwards"
  note "(if this script is killed hard: edit or delete $f, then systemctl reset-failed and start gh-runner@3)"
  SLOT3_TOUCHED=1
  if [[ -f $f ]]; then cp -p "$f" "$OUT_DIR/slot-3.env.orig"; fi
  (
    umask 077
    printf 'GITHUB_REPO=%s\n' "$PUBLIC_REPO" >"$f"
  )
  chmod 600 "$f"
  since=$(now)
  if ! systemctl restart gh-runner@3.service; then fail 'systemctl restart gh-runner@3 failed'; fi
  if wait_until 90 2 slot_failed 3; then
    pass 'slot 3 ended in state failed'
  else
    fail "slot 3 did not fail within 90s (ActiveState=$(slot_prop 3 ActiveState))"
  fi
  status=$(slot_prop 3 ExecMainStatus)
  if [[ $status == 78 ]]; then pass 'exit code 78 (configuration or policy refusal)'; else fail "ExecMainStatus=$status, expected 78"; fi
  restarts=$(slot_prop 3 NRestarts)
  sleep 15
  state=$(slot_prop 3 ActiveState)
  if [[ $state == failed && $(slot_prop 3 NRestarts) == "$restarts" ]]; then
    pass 'slot 3 is not restarted (still failed after 15 s, longer than RestartSec)'
  else
    fail "slot 3 is $state after 15 s (NRestarts $restarts -> $(slot_prop 3 NRestarts))"
  fi
  if [[ -z $(docker ps -aq --filter name=^gh-runner-3$) ]]; then pass 'no container gh-runner-3'; else fail 'container gh-runner-3 exists'; fi
  if refresh_runners; then
    if grep -q "^$PREFIX-3-" <<<"$RUNNER_LIST"; then fail "a $PREFIX-3-* runner is registered on the smoke repository"; else pass "no $PREFIX-3-* runner on the smoke repository"; fi
  else
    fail 'could not list the runners of the smoke repository'
  fi
  local total
  if total=$(gh_user api "repos/$OWNER/$PUBLIC_REPO/actions/runners" --jq .total_count 2>/dev/null); then
    if [[ $total == 0 ]]; then pass "no runners registered on $PUBLIC_REPO"; else fail "$total runners registered on $PUBLIC_REPO"; fi
  else
    note "(could not list runners on $PUBLIC_REPO with your gh login; not a failure)"
  fi
  note 'journal of slot 3 since the restart (which step refused it):'
  journal_since gh-runner@3.service "$since"

  restore_slot3
  if wait_until "$LISTEN_TIMEOUT" 3 slot_ready 3; then
    pass "slot 3 restored, listening as $READY_NAME"
  else
    fail 'slot 3 did not come back after the restore (check /etc/gh-runners/slot-3.env, then reset-failed and start)'
  fi
}

summary() {
  section 'Summary'
  printf '%d passed, %d failed\n' "$PASS" "$FAIL"
  printf 'report: %s\n' "$REPORT"
  printf 'other files in %s: check-phase3.txt (if 4b ran), jobs.json (keep local)\n' "$OUT_DIR"
}

main() {
  trap cleanup EXIT
  trap 'exit 130' INT TERM
  printf 'gh-runners Phase 3 acceptance, %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'checkout: %s (%s)\n' "$REPO_DIR" "$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo 'no git')"
  if ! preflight; then
    summary
    return 1
  fi
  local s
  for s in "${SCENARIOS[@]}"; do
    case $s in
      4b) scenario_4b ;;
      4c) scenario_4c ;;
      4d) scenario_4d ;;
    esac
  done
  summary
  ((FAIL == 0))
}

if [[ $EUID -ne 0 ]]; then
  echo 'error: run it through sudo inside gh-runners: sudo scripts/accept-phase3.sh' >&2
  exit 1
fi
SCENARIOS=("$@")
((${#SCENARIOS[@]} > 0)) || SCENARIOS=(4b 4c 4d)
for s in "${SCENARIOS[@]}"; do
  [[ $s == 4b || $s == 4c || $s == 4d ]] || {
    echo "error: unknown scenario '$s' (4b, 4c or 4d)" >&2
    exit 2
  }
done
GH_USER=${SUDO_USER:-}
[[ -f $RUNNERS_ENV ]] && OWNER=$(setting 1 GITHUB_OWNER)
(umask 077 && mkdir -p "$OUT_DIR")

# Tee through a pipe so the report file is complete when the script exits.
main 2>&1 | mask | tee "$REPORT"
exit "${PIPESTATUS[0]}"
