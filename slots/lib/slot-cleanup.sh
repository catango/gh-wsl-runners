#!/usr/bin/env bash
# Runs after every stop of gh-runner@SLOT.service (ExecStopPost): removes the container, the JIT
# env file and the runner registration. Best effort: GitHub drops offline ephemeral runners after
# a day anyway, so a failure here must not fail the stop. Always exits 0.
# Usage: slot-cleanup.sh SLOT
set -euo pipefail
SCRIPT_NAME='slot-cleanup'
LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# Never sleep in cleanup: the stop must not hang on a rate limit.
export FAILURE_BACKOFF_SEC=0
# shellcheck source=common.sh
# shellcheck source-path=SCRIPTDIR
. "$LIB/common.sh"

slot=${1:?usage: slot-cleanup.sh SLOT}
[[ $slot =~ ^[0-9]+$ ]] || {
  log "slot must be a number, got: $slot"
  exit 0
}
SCRIPT_NAME="slot-cleanup[$slot]"

run_dir=${GH_RUNNERS_RUN_DIR:-/run/gh-runners}
env_file="$run_dir/slot-$slot.jit"
id_file="$run_dir/slot-$slot.id"

docker rm -f "gh-runner-$slot" >/dev/null 2>&1 || true
rm -f "$env_file"
# Phase 6: the claim of a dynamic slot ends with its life (assign.sh counts it until then).
rm -f "$run_dir/claims/slot-$slot" "$run_dir/claims/.slot-$slot.tmp"

[[ -f $id_file ]] || exit 0
read -r repo runner_id <"$id_file" || true
rm -f "$id_file"
if [[ ! $repo =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ || ! $runner_id =~ ^[0-9]+$ ]]; then
  log 'ignoring a malformed id file'
  exit 0
fi

# Each step runs in a subshell: the helper scripts exit non-zero on API trouble, and a failure
# here only means the runner list is tidied up later (or by GitHub).
(
  API_AUTH=$(GITHUB_REPO=${repo#*/} "$LIB/app-token.sh") || exit 0
  api DELETE "/repos/$repo/actions/runners/$runner_id"
  case $HTTP_STATUS in
    204) log "removed runner $runner_id from $repo" ;;
    404) log "runner $runner_id is already gone from $repo" ;;
    *) log "could not remove runner $runner_id from $repo: HTTP $HTTP_STATUS" ;;
  esac
) || true
exit 0
