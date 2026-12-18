#!/usr/bin/env bash
# Phase 6 idle timeout for a dynamic slot (docs/design/dynamic-assignment.md), started in the
# background by slot-run.sh right before `exec docker run`.
# Usage: idle-watchdog.sh SLOT
#
# A runner was registered for demand that may have gone away (the job was taken by another runner,
# or cancelled). After RUNNER_IDLE_TIMEOUT_SEC it asks GitHub about the runner (id file of the slot):
#   404 (an ephemeral runner removes itself after its job) or busy: do nothing, the job runs to its end
#   idle: look once more after RUNNER_IDLE_RECHECK_SEC, then `docker stop` the container; the runner
#         exits, slot-cleanup.sh removes the registration, systemd restarts the slot, which claims again
#   unknown (API trouble): ask again, up to three times, and give up without stopping anything
# Residual race: a job assigned between the second read and the stop is lost with the runner and
# GitHub requeues or fails it after its own timeout. The window is milliseconds and only exists for
# a runner whose job has gone away, so it is accepted.
#
# The token is narrowed to the one repository and to read permissions, kept in a shell variable only.
# Env: GITHUB_APP_ID GITHUB_APP_INSTALLATION_ID GITHUB_APP_KEY_FILE (for app-token.sh),
#      optional RUNNER_IDLE_TIMEOUT_SEC (120) RUNNER_IDLE_RECHECK_SEC (5) GH_RUNNERS_RUN_DIR
set -euo pipefail
SCRIPT_NAME='idle-watchdog'
LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
# shellcheck source-path=SCRIPTDIR
. "$LIB/common.sh"

slot=${1:?usage: idle-watchdog.sh SLOT}
[[ $slot =~ ^[0-9]+$ ]] || die_config "slot must be a number, got: $slot"
SCRIPT_NAME="idle-watchdog[$slot]"
timeout=$(num RUNNER_IDLE_TIMEOUT_SEC 120 0)
recheck=$(num RUNNER_IDLE_RECHECK_SEC 5 0)
run_dir=${GH_RUNNERS_RUN_DIR:-/run/gh-runners}
id_file=$run_dir/slot-$slot.id

sleep "$timeout"

repo='' runner_id=''
if [[ -f $id_file ]]; then read -r repo runner_id <"$id_file" || true; fi
if [[ ! $repo =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ || ! $runner_id =~ ^[0-9]+$ ]]; then
  log 'no usable id file, nothing to watch'
  exit 0
fi

STATE=''
# runner_state: STATE becomes gone, busy, idle or unknown. Called directly (not in $(...)).
runner_state() {
  local tok
  STATE=unknown
  tok=$(env FAILURE_BACKOFF_SEC=0 GITHUB_REPO="${repo#*/}" TOKEN_PERMISSIONS=administration:read,metadata:read \
    "$LIB/app-token.sh") || return 0
  API_AUTH=$tok
  tok=''
  api GET "/repos/$repo/actions/runners/$runner_id"
  API_AUTH=''
  case $HTTP_STATUS in
    404) STATE=gone ;;
    200) STATE=$(jq -r 'if .busy == true then "busy" else "idle" end' <<<"$HTTP_BODY" 2>/dev/null) || STATE=unknown ;;
  esac
}

for attempt in 1 2 3; do
  runner_state
  if [[ $STATE != unknown ]]; then break; fi
  log "could not read runner $runner_id of $repo (attempt $attempt)"
  if ((attempt < 3)); then sleep "$recheck"; fi
done
case $STATE in
  idle) ;;
  gone | busy)
    log "runner $runner_id is $STATE: leaving it alone"
    exit 0
    ;;
  *)
    log 'giving up: the runner state is unknown, not stopping anything'
    exit 0
    ;;
esac

sleep "$recheck"
runner_state
if [[ $STATE != idle ]]; then
  log "runner $runner_id is $STATE on the second look: leaving it alone"
  exit 0
fi
log "runner $runner_id of $repo took no job in ${timeout}s: stopping its container"
docker stop "gh-runner-$slot" >/dev/null 2>&1 || log 'docker stop failed (the container may be gone already)'
