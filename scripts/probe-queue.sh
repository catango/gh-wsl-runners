#!/usr/bin/env bash
# Phase 6, step 1 (docs/design/dynamic-assignment.md): read-only probe of the GitHub behaviour the
# demand-based dispatcher will rely on. It lists the queued and in-progress workflow runs of ONE
# repository, their jobs, and our runners, then reports what it saw:
#   - are there queued jobs inside runs that are already in_progress?
#   - what status does a job that waits on `needs` have, and is it listed at all?
#   - what do `labels` and `runner_id` look like on a queued job, and does it match our labels?
#   - does a conditional request (If-None-Match) come back 304 without using up the rate limit?
#   - (--app) does the App's installation token carry Actions: read?
# It never registers a runner, changes a setting or prints a token. Job names are not printed;
# the report holds the repository name, numeric run ids, statuses, label sets and counts.
#
# Usage:  scripts/probe-queue.sh [--app] [--wait[=SECONDS]] OWNER/REPO
#   default  uses your own gh login (run it in the dev distro); needs a repository you can read
#   --app    uses the GitHub App like the dispatcher will: run as root inside gh-runners
#            (sudo scripts/probe-queue.sh --app OWNER/REPO); reads /etc/gh-runners/runners.env
#            and asks for a token limited to Actions, Administration and Metadata read
#   --wait   first wait (default 300 s) until the repository has a run with status in_progress,
#            which the probe-queue workflow only has once its `running` job has a runner
# Environment: RUNNER_LABELS (default: self-hosted,linux,x64,wsl-ubuntu-26.04), RUNNER_NAME_PREFIX
#   (default: wsl), RUNNERS_ENV (default: /etc/gh-runners/runners.env), PROBE_MAX_RUNS (default 20),
#   PROBE_REPORT_DIR (default: /tmp), PROBE_POLL_SEC (--wait poll interval, default 10)
#
# To produce something to observe, dispatch the `probe-queue` workflow of examples/runner-smoke in
# your private repository first (it leaves jobs queued on purpose), run this script with --wait,
# then cancel the run.
# Exit codes: 0 report written, 1 transient API trouble, 2 usage, 78 configuration (no access, no
# Actions permission, bad credentials).
set -euo pipefail
SCRIPT_NAME='probe-queue'
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FAILURE_BACKOFF_SEC=0
# shellcheck source=slots/lib/common.sh
# shellcheck source-path=SCRIPTDIR/..
. "$ROOT/slots/lib/common.sh"

usage() {
  sed -n '/^# Usage:/,/^# Environment:/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

app_mode=0
wait_sec=0
repo=''
for arg in "$@"; do
  case $arg in
    --app) app_mode=1 ;;
    --wait) wait_sec=300 ;;
    --wait=*)
      wait_sec=${arg#--wait=}
      [[ $wait_sec =~ ^[0-9]+$ ]] || usage
      ;;
    -h | --help) usage ;;
    -*) usage ;;
    *) [[ -z $repo ]] || usage; repo=$arg ;;
  esac
done
[[ $repo =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || usage
owner=${repo%%/*}
name=${repo#*/}
valid_name "$owner" || usage
valid_name "$name" || usage

for tool in jq curl; do
  command -v "$tool" >/dev/null || {
    echo "error: $tool not found" >&2
    exit 2
  }
done

# Reads KEY=VALUE lines of a systemd environment file without executing anything in it.
load_env() {
  local k v
  while IFS='=' read -r k v; do
    [[ $k =~ ^[A-Z_][A-Z0-9_]*$ ]] || continue
    v=${v#\"}
    v=${v%\"}
    export "$k=$v"
  done <"$1"
}

if ((app_mode)); then
  env_file=${RUNNERS_ENV:-/etc/gh-runners/runners.env}
  [[ -r $env_file ]] || die_config "cannot read $env_file (run as root inside gh-runners)"
  load_env "$env_file"
  # The token is limited to what the dispatcher will need, and to this repository.
  API_AUTH=$(GITHUB_REPO=$name TOKEN_PERMISSIONS=actions:read,administration:read,metadata:read \
    "$ROOT/slots/lib/app-token.sh") || {
    rc=$?
    log 'hint: if the message above says the permissions are not granted to this installation, the App'
    log '      needs Actions: read, and the installation has to accept it (docs/github-app-setup.md,'
    log '      "Adding Actions read")'
    exit "$rc"
  }
  token_kind='GitHub App installation token (actions, administration, metadata: read)'
else
  command -v gh >/dev/null || die_config 'gh not found (or use --app inside gh-runners)'
  API_AUTH=$(gh auth token 2>/dev/null) || die_config 'gh is not logged in'
  token_kind='your gh login'
fi
[[ -n $API_AUTH ]] || die_config 'no credential'

labels=${RUNNER_LABELS:-self-hosted,linux,x64,wsl-ubuntu-26.04}
prefix=${RUNNER_NAME_PREFIX:-wsl}
max_runs=${PROBE_MAX_RUNS:-20}
[[ $max_runs =~ ^[0-9]+$ ]] || die_config 'PROBE_MAX_RUNS must be a number'
mine=$(jq -cn --arg l "$labels" '$l | split(",") | map(gsub("^\\s+|\\s+$"; "") | ascii_downcase) | map(select(length > 0))')

umask 077
ensure_workdir
report=${PROBE_REPORT_DIR:-/tmp}/probe-queue-$(date +%Y%m%d-%H%M%S).txt
: >"$report"
say() { printf '%s\n' "$*" | tee -a "$report"; }

# get PATH: one request that must succeed. The Actions permission gets a message of its own.
get() {
  api GET "$1"
  if [[ $HTTP_STATUS == 403 && $API_CLASS == config ]]; then
    msg=$(jq -r '.message // empty' <<<"$HTTP_BODY" 2>/dev/null | head -c 200 || true)
    say "FAIL: HTTP 403 for $1 (${msg:-no message})"
    if ((app_mode)); then
      say '      The App probably lacks the permission "Actions: read", or the installation has not'
      say '      accepted it yet: see docs/github-app-setup.md.'
    fi
    exit "$EX_CONFIG"
  fi
  api_expect "GET $1" 200
}

say "probe-queue: $repo, credential: $token_kind"
say "our labels: $mine"

get "/repos/$repo"
private=$(jq -r '.private' <<<"$HTTP_BODY")
say "repository private: $private"

# --- waiting for an in_progress run (--wait) -----------------------------------------------------
if ((wait_sec > 0)); then
  poll=${PROBE_POLL_SEC:-10}
  [[ $poll =~ ^[0-9]+$ ]] || die_config 'PROBE_POLL_SEC must be a number'
  attempts=$((wait_sec / (poll > 0 ? poll : 1)))
  ((attempts > 0)) || attempts=1
  say "waiting up to ${wait_sec}s for a run with status in_progress ..."
  waited=none
  for ((i = 1; i <= attempts; i++)); do
    get "/repos/$repo/actions/runs?status=in_progress&per_page=100"
    if (($(jq -r '.total_count' <<<"$HTTP_BODY") > 0)); then
      waited=found
      break
    fi
    ((i == attempts)) || sleep "$poll"
  done
  if [[ $waited == found ]]; then
    say '  found one'
  else
    say '  none appeared: does a runner take the "running" job of the probe workflow? (see the Actions tab: it needs a runner with the slot labels); going on without'
  fi
fi

# --- runs --------------------------------------------------------------------------------------
runs_file=$WORKDIR/runs.jsonl
: >"$runs_file"
for st in queued in_progress; do
  get "/repos/$repo/actions/runs?status=$st&per_page=100"
  total=$(jq -r '.total_count' <<<"$HTTP_BODY")
  listed=$(jq -r '.workflow_runs | length' <<<"$HTTP_BODY")
  say "runs with status=$st: $total$( ((total > listed)) && echo " (only the newest $listed are looked at)")"
  jq -c --arg st "$st" '.workflow_runs[] | {id, st: $st}' <<<"$HTTP_BODY" >>"$runs_file"
done

# Conditional requests, three attempts: a plain list, then at once the same list with the ETag it
# returned. A free 304 leaves the remaining rate limit as the plain request left it; the next plain
# request taking one off the previous request's number is the control. A 200 whose ETag differs from
# the one sent means the list changed in between (not a failure of conditional requests); a 200 with
# the same ETag means the conditional header was ignored.
list="/repos/$repo/actions/runs?status=queued&per_page=100"
cond_lines=()
n304=0 n304_free=0 n304_cost=0 n200_changed=0 n200_same=0 control_ok=0 etag_missing=0 prev_c=''
for attempt in 1 2 3; do
  API_IF_NONE_MATCH=''
  get "$list"
  p_etag=$HTTP_ETAG p_rem=$HTTP_RATE_REMAINING
  if [[ -z $p_etag ]]; then
    etag_missing=1
    break
  fi
  if [[ $prev_c =~ ^[0-9]+$ && $p_rem == "$((prev_c - 1))" ]]; then
    control_ok=1
  fi
  API_IF_NONE_MATCH=$p_etag api GET "$list"
  API_IF_NONE_MATCH=''
  c_status=$HTTP_STATUS c_rem=$HTTP_RATE_REMAINING c_etag=$HTTP_ETAG
  prev_c=$c_rem
  case $c_status in
    304)
      n304=$((n304 + 1))
      if [[ $c_rem == "$p_rem" ]]; then
        n304_free=$((n304_free + 1))
        note='304, remaining unchanged'
      elif [[ $p_rem =~ ^[0-9]+$ && $c_rem == "$((p_rem - 1))" ]]; then
        n304_cost=$((n304_cost + 1))
        note='304, remaining went down by one'
      else
        note='304, remaining changed in some other way'
      fi
      ;;
    200)
      if [[ $c_etag == "$p_etag" ]]; then
        n200_same=$((n200_same + 1))
        note='200 although the ETag is unchanged (conditional header ignored)'
      else
        n200_changed=$((n200_changed + 1))
        note='200, the ETag changed (the list changed in between)'
      fi
      ;;
    *) note="HTTP $c_status" ;;
  esac
  cond_lines+=("attempt $attempt: plain remaining ${p_rem:-?}; with If-None-Match HTTP $c_status, remaining ${c_rem:-?}: $note")
done

# --- jobs --------------------------------------------------------------------------------------
jobs_file=$WORKDIR/jobs.jsonl
: >"$jobs_file"
n_runs=0
declare -a per_run=()
while IFS= read -r line; do
  ((n_runs < max_runs)) || break
  n_runs=$((n_runs + 1))
  run_id=$(jq -r '.id' <<<"$line")
  run_st=$(jq -r '.st' <<<"$line")
  [[ $run_id =~ ^[0-9]+$ ]] || continue
  get "/repos/$repo/actions/runs/$run_id/jobs?per_page=100"
  per_run+=("run $run_id (${run_st}): $(jq -r '.jobs | length' <<<"$HTTP_BODY") jobs listed")
  jq -c --arg rs "$run_st" --argjson mine "$mine" '
    .jobs[]? | (.labels // [] | map(ascii_downcase)) as $l
    | {rs: $rs, st: .status, assigned: (.runner_id != null and .runner_id != 0),
       rid: (if .runner_id == null then "null" elif .runner_id == 0 then "zero" else "id" end), labels: $l,
       match: (($l | length) > 0 and ($l | all(. as $x | any($mine[]; . == $x))))}' \
    <<<"$HTTP_BODY" >>"$jobs_file"
done <"$runs_file"

say ''
say "jobs of the ${n_runs} newest non-completed run(s):"
if ((${#per_run[@]} > 0)); then
  printf '  %s\n' "${per_run[@]}" | tee -a "$report"
else
  say '  none: dispatch the probe-queue workflow of examples/runner-smoke first, then run this again.'
fi
say 'job groups (run status, job status, runner assigned, labels match ours, label set, count):'
jq -rs '
  group_by([.rs, .st, .assigned, .match, (.labels | join(","))])
  | .[] | "  run=\(.[0].rs) job=\(.[0].st) assigned=\(.[0].assigned) matches_ours=\(.[0].match) labels=[\(.[0].labels | join(","))] x\(length)"' \
  "$jobs_file" | tee -a "$report"

# --- runners -----------------------------------------------------------------------------------
get "/repos/$repo/actions/runners?per_page=100"
say ''
say 'our runners (names starting with the prefix and ending in -<slot>-<epoch>): status, busy, count'
jq -r --arg p "$prefix" '
  [.runners[] | select(.name | test("^" + $p + "-[0-9]+-[0-9]+$"))]
  | if length == 0 then "  none" else (group_by([.status, .busy]) | .[] | "  \(.[0].status) busy=\(.[0].busy) x\(length)") end' \
  <<<"$HTTP_BODY" | tee -a "$report"

# --- findings ----------------------------------------------------------------------------------
queued_in_progress=$(jq -s '[.[] | select(.rs == "in_progress" and .st == "queued")] | length' "$jobs_file")
queued_all=$(jq -s '[.[] | select(.st == "queued")] | length' "$jobs_file")
q_null=$(jq -s '[.[] | select(.st == "queued" and .rid == "null")] | length' "$jobs_file")
q_zero=$(jq -s '[.[] | select(.st == "queued" and .rid == "zero")] | length' "$jobs_file")
q_id=$(jq -s '[.[] | select(.st == "queued" and .rid == "id")] | length' "$jobs_file")
running_in_queued=$(jq -s '[.[] | select(.rs == "queued" and .st == "in_progress")] | length' "$jobs_file")
queued_match=$(jq -s '[.[] | select(.st == "queued" and .match)] | length' "$jobs_file")
statuses=$(jq -rs '[.[].st] | unique | join(", ")' "$jobs_file")

say ''
say 'findings:'
say "  job statuses seen: ${statuses:-none}"
if ((queued_all == 0)); then
  say '  queued jobs: none seen, so the questions about queued jobs are NOT ANSWERED by this run'
else
  say "  queued jobs: $queued_all, of which $queued_match match our labels"
  if ((queued_in_progress > 0)); then
    say "  queued jobs inside in_progress runs: $queued_in_progress  -> CONFIRMED: scanning status=queued runs alone misses them"
  else
    say '  queued jobs inside in_progress runs: 0  -> not observed (run this again with --wait while the "running" job of the probe workflow has a runner, so that the run is in_progress)'
  fi
  say "  runner_id of queued jobs: null on $q_null, 0 on $q_zero, a real id on $q_id"
  if ((q_zero > 0)); then
    say '    -> 0 (with an empty runner_name) is what GitHub returns for a job that has no runner yet: treat it like null'
  fi
  if ((q_id > 0)); then
    say '    -> a queued job with a real runner id: the dispatcher must not count it'
  fi
  if ((running_in_queued > 0)); then
    say "  runs listed as queued that already have a job in progress: $running_in_queued job(s)  -> the run status stays queued while other jobs wait"
  fi
fi
if ((etag_missing)); then
  say '  conditional request: no ETag on the run list, not tested'
else
  say '  conditional requests:'
  printf '    %s\n' "${cond_lines[@]}" | tee -a "$report"
  if ((n304_free > 0 && control_ok)); then
    say '    -> a 304 did not use up the rate limit, a plain request did: CONFIRMED'
  elif ((n304_free > 0)); then
    say '    -> a 304 left the number unchanged, but no plain request showed the decrease as a control: probably free, run it again'
  elif ((n304_cost > 0)); then
    say '    -> a 304 DID use up the rate limit like a plain request (unless other requests used this credential at that moment): the poll budget must count it'
  elif ((n304 > 0)); then
    say '    -> 304 received; the rate-limit numbers do not show a clean result (other requests with this credential in the meantime?): run it again'
  elif ((n200_same > 0)); then
    say '    -> HTTP 200 although the ETag had not changed: conditional requests do not work as assumed for this endpoint'
  else
    say '    -> no 304 in any attempt, and the ETag changed every time: the run list kept changing under the probe, so this is NOT DECIDED; run it again when nothing is moving'
  fi
fi
if ((app_mode)); then
  say '  App token: Actions read and Administration read worked for this repository'
fi
say ''
say "report saved to $report (no tokens in it)"
