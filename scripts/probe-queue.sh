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
# Usage:  scripts/probe-queue.sh [--app] OWNER/REPO
#   default  uses your own gh login (run it in the dev distro); needs a repository you can read
#   --app    uses the GitHub App like the dispatcher will: run as root inside gh-runners
#            (sudo scripts/probe-queue.sh --app OWNER/REPO); reads /etc/gh-runners/runners.env
#            and asks for a token limited to Actions, Administration and Metadata read
# Environment: RUNNER_LABELS (default: self-hosted,linux,x64,wsl-ubuntu-26.04), RUNNER_NAME_PREFIX
#   (default: wsl), RUNNERS_ENV (default: /etc/gh-runners/runners.env), PROBE_MAX_RUNS (default 20),
#   PROBE_REPORT_DIR (default: /tmp)
#
# To produce something to observe, dispatch the `probe-queue` workflow of examples/runner-smoke in
# your private repository first (it leaves jobs queued on purpose), run this script while they wait,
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
repo=''
for arg in "$@"; do
  case $arg in
    --app) app_mode=1 ;;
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
    "$ROOT/slots/lib/app-token.sh") || exit $?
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

# --- runs --------------------------------------------------------------------------------------
runs_file=$WORKDIR/runs.jsonl
: >"$runs_file"
etag='' rem_pre='' rem_b='' rem_c='' status_b=''
for st in queued in_progress; do
  get "/repos/$repo/actions/runs?status=$st&per_page=100"
  total=$(jq -r '.total_count' <<<"$HTTP_BODY")
  listed=$(jq -r '.workflow_runs | length' <<<"$HTTP_BODY")
  say "runs with status=$st: $total$( ((total > listed)) && echo " (only the newest $listed are looked at)")"
  jq -c --arg st "$st" '.workflow_runs[] | {id, st: $st}' <<<"$HTTP_BODY" >>"$runs_file"
  if [[ $st == queued ]]; then
    etag=$HTTP_ETAG
  fi
done

# Conditional request on the first list: same ETag, expect 304; then the same request without it.
# rem_pre is what the previous request left over: a free 304 leaves it unchanged, and the plain
# repeat afterwards (the control) takes one off.
if [[ -n $etag ]]; then
  rem_pre=$HTTP_RATE_REMAINING
  API_IF_NONE_MATCH=$etag api GET "/repos/$repo/actions/runs?status=queued&per_page=100"
  status_b=$HTTP_STATUS
  rem_b=$HTTP_RATE_REMAINING
  api GET "/repos/$repo/actions/runs?status=queued&per_page=100"
  rem_c=$HTTP_RATE_REMAINING
fi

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
    | {rs: $rs, st: .status, assigned: (.runner_id != null), labels: $l,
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
queued_assigned=$(jq -s '[.[] | select(.st == "queued" and .assigned)] | length' "$jobs_file")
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
    say '  queued jobs inside in_progress runs: 0  -> not observed (wait until the hosted job of the probe workflow is running, so the run is in_progress, then run this again)'
  fi
  if ((queued_assigned == 0)); then
    say '  runner_id of queued jobs: always null'
  else
    say "  runner_id of queued jobs: set on $queued_assigned of them  -> the dispatcher must not count those"
  fi
fi
if [[ -z $etag ]]; then
  say '  conditional request: no ETag on the run list, not tested'
else
  say "  conditional request: remaining before ${rem_pre:-?}, with If-None-Match HTTP $status_b (remaining ${rem_b:-?}), plain repeat (remaining ${rem_c:-?})"
  if [[ $status_b == 304 && $rem_pre =~ ^[0-9]+$ && $rem_b == "$rem_pre" && $rem_c == "$((rem_pre - 1))" ]]; then
    say '    -> a 304 did not use up the rate limit, a plain request did: CONFIRMED'
  elif [[ $status_b == 304 && $rem_pre =~ ^[0-9]+$ && $rem_b == "$((rem_pre - 1))" ]]; then
    say '    -> a 304 DID use up the rate limit like a plain request (unless other requests used this credential at that moment): the poll budget must count it'
  elif [[ $status_b == 304 ]]; then
    say '    -> 304 received; the rate-limit numbers do not show a clean result (other requests with this credential in the meantime?): run it again'
  else
    say "    -> HTTP $status_b instead of 304: conditional requests do not work as assumed"
  fi
fi
if ((app_mode)); then
  say '  App token: Actions read and Administration read worked for this repository'
fi
say ''
say "report saved to $report (no tokens in it)"
