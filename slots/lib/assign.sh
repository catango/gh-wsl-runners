#!/usr/bin/env bash
# Phase 6 slot claim (docs/design/dynamic-assignment.md), used by slot-run.sh in dynamic mode.
# Usage: assign.sh claim SLOT       waits until a repository wants a runner, prints its name on stdout
#                                   and records the claim; the only thing on stdout
#        assign.sh registered SLOT  marks the claim as registered (the JIT runner exists)
# slot-cleanup.sh deletes the claim when the slot stops, so a claim never outlives its slot's life.
#
# Under an exclusive flock the claim step reads the dispatcher's snapshot ($run_dir/demand.json)
# and the other slots' claims ($run_dir/claims/slot-N, one line "REPO CLAIMED_AT REGISTERED_AT|-"),
# and for every repository in RUNNER_REPOS (every repository of the snapshot with RUNNER_REPOS=*) computes
#   unmet = queued - idle_runners - live claims
# A claim is live from the moment it is written until a snapshot generated after the slot's
# registration exists (the runner then counts as idle_runners, or is busy with its job), or until
# CLAIM_TTL_SEC for a slot that died before registering. The repository with unmet > 0 and the
# oldest queued job wins; with none the slot waits ASSIGN_WAIT_SEC and looks again. A snapshot that
# is missing, unreadable or older than ASSIGN_MAX_AGE_SEC is not trusted (the dispatcher is down or
# the API is failing): the slot idles with a warning at most once a minute. Waiting costs no
# container, no registration and no API call.
#
# This only picks a repository. repo-guard.sh still checks that it is private before every
# registration, and the claim never contains anything but a repository name and two timestamps.
#
# Env: RUNNER_REPOS (required; a comma separated list of names, or * for any repository in the snapshot), optional ASSIGN_MAX_AGE_SEC (60) CLAIM_TTL_SEC (90)
#      ASSIGN_WAIT_SEC (5) GH_RUNNERS_RUN_DIR; for tests ASSIGN_ATTEMPTS (0 = wait for ever, N = give up
#      with exit 1 after N looks)
# Exit codes: 0 ok, 1 nothing to claim (only with ASSIGN_ATTEMPTS), 78 configuration (bad slot, bad settings).
set -euo pipefail
SCRIPT_NAME='assign'
LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
# shellcheck source-path=SCRIPTDIR
. "$LIB/common.sh"

mode=${1:?usage: assign.sh claim|registered SLOT}
slot=${2:?usage: assign.sh claim|registered SLOT}
[[ $slot =~ ^[0-9]+$ ]] || die_config "slot must be a number, got: $slot"
SCRIPT_NAME="assign[$slot]"

run_dir=${GH_RUNNERS_RUN_DIR:-/run/gh-runners}
umask 077
install -d -m 0700 "$run_dir" "$run_dir/claims"
claim=$run_dir/claims/slot-$slot
claim_tmp=$run_dir/claims/.slot-$slot.tmp
lock=$run_dir/claims.lock
snapshot=$run_dir/demand.json

trap 'exit 143' TERM INT

registered() {
  local repo claimed now
  if ! read -r repo claimed _ <"$claim" 2>/dev/null; then
    log 'no claim to mark as registered'
    return 0
  fi
  now=$(date +%s)
  printf '%s %s %s\n' "$repo" "$claimed" "$now" >"$claim_tmp"
  mv -f "$claim_tmp" "$claim"
}

if [[ $mode == registered ]]; then
  registered
  exit 0
fi
[[ $mode == claim ]] || die_config "unknown mode: $mode"

require_env RUNNER_REPOS
max_age=$(num ASSIGN_MAX_AGE_SEC 60 1)
claim_ttl=$(num CLAIM_TTL_SEC 90 1)
wait_sec=$(num ASSIGN_WAIT_SEC 5 0)
attempts=$(num ASSIGN_ATTEMPTS 0 0)
declare -a raw=()
want='[]'
any_repo=0
if repos_any "$RUNNER_REPOS"; then
  # Any-repository mode: whatever the dispatcher put in the snapshot (it only lists the private
  # repositories of the installation); repo-guard.sh still checks before every registration.
  any_repo=1
else
  IFS=, read -ra raw <<<"$RUNNER_REPOS"
  for r in "${raw[@]}"; do
    r=${r#"${r%%[![:space:]]*}"}
    r=${r%"${r##*[![:space:]]}"}
    [[ -n $r ]] || continue
    valid_name "$r" || die_config "RUNNER_REPOS has an invalid name: $r"
    want=$(jq -c --arg r "${r,,}" '. + [$r]' <<<"$want")
  done
  [[ $want != '[]' ]] || die_config 'RUNNER_REPOS lists no repository'
fi

CLAIMED=''
WHY=''
# try_claim: returns 0 with the repository in CLAIMED and the claim written, or 1 with WHY set when
# the snapshot cannot be trusted (empty WHY: it is fine, nothing is wanted). The redirection on the
# definition opens the lock file on fd 9 for each call, so the lock is released when it returns.
try_claim() {
  local now gen claims repo
  CLAIMED=''
  WHY=''
  if ! flock -w 30 9; then
    WHY='could not take the claim lock'
    return 1
  fi
  rm -f "$claim"
  if [[ ! -s $snapshot ]]; then
    WHY='no demand snapshot (is runners-dispatcher running?)'
    return 1
  fi
  now=$(date +%s)
  gen=$(jq -r 'if (.generated_at | type) == "number" then (.generated_at | floor) else empty end' "$snapshot" 2>/dev/null) || gen=''
  if [[ ! $gen =~ ^[0-9]+$ ]]; then
    WHY='demand snapshot is unreadable'
    return 1
  fi
  if ((now - gen > max_age || gen - now > 60)); then
    WHY="demand snapshot is not current (generated $((now - gen)) s ago, limit ${max_age} s): is runners-dispatcher running?"
    return 1
  fi
  claims=$(find "$run_dir/claims" -maxdepth 1 -type f -name 'slot-*' -exec cat {} + 2>/dev/null \
    | jq -Rsc '[split("\n")[] | select(length > 0) | split(" ") | select(length == 3)
                | select(.[1] | test("^[0-9]+$"))
                | {repo: .[0], claimed_at: (.[1] | tonumber),
                   registered_at: (if (.[2] | test("^[0-9]+$")) then (.[2] | tonumber) else null end)}]') || {
    # Fail closed: not knowing the other claims could hand one job to two slots.
    WHY='the claims of the other slots are unreadable'
    return 1
  }
  repo=$(jq -r --argjson claims "$claims" --argjson want "$want" --argjson any "$any_repo" --argjson now "$now" --argjson ttl "$claim_ttl" '
    .generated_at as $g
    | [.repos | to_entries[]
       | select($any == 1 or ((.key | ascii_downcase) as $k | any($want[]; . == $k)))
       | . as $e
       | ([$claims[] | select(.repo == $e.key and ($now - .claimed_at) < $ttl
                              and (.registered_at == null or .registered_at >= $g))] | length) as $live
       | {repo: $e.key, unmet: ((($e.value.queued // 0) - ($e.value.idle_runners // 0)) - $live),
          oldest: ($e.value.oldest_queued_at // 9999999999)}]
    | map(select(.unmet > 0)) | sort_by([.oldest, .repo]) | (.[0].repo // empty)' "$snapshot") || repo=''
  [[ -n $repo ]] || return 1
  printf '%s %s -\n' "$repo" "$now" >"$claim_tmp"
  mv -f "$claim_tmp" "$claim"
  CLAIMED=$repo
} 9>"$lock"

last_warn=0
n=0
while :; do
  n=$((n + 1))
  rc=0
  try_claim || rc=$?
  if ((rc == 0)); then
    log "claimed $CLAIMED"
    printf '%s\n' "$CLAIMED"
    exit 0
  fi
  if [[ -n $WHY ]]; then
    now=$(date +%s)
    if ((now - last_warn >= 60)); then
      log "warning: $WHY"
      last_warn=$now
    fi
  fi
  if ((attempts > 0 && n >= attempts)); then
    log 'nothing to claim'
    exit 1
  fi
  sleep "$wait_sec" &
  wait $!
done
