#!/usr/bin/env bash
# One life of a runner slot: guard, register a JIT runner, then exec `docker run` for one job.
# Usage: slot-run.sh SLOT        (started by gh-runner@SLOT.service)
#
# Env comes from /etc/gh-runners/runners.env then slot-SLOT.env (systemd EnvironmentFile):
#   GITHUB_OWNER GITHUB_REPO GITHUB_APP_ID GITHUB_APP_INSTALLATION_ID GITHUB_APP_KEY_FILE
#   RUNNER_LABELS RUNNER_NAME_PREFIX RUNNER_IMAGE SLOT_CPUS SLOT_MEMORY   (RUNNER_GROUP_ID optional)
# Optional, Phase 7 caching proxy: PROXY_ENABLED PROXY_ADDR PROXY_NO_PROXY (see proxy.sh)
#
# The container is --privileged because it runs its own dockerd (DinD); /var/lib/docker is an
# anonymous volume (a real filesystem for overlayfs), removed together with the container (--rm).
set -euo pipefail
SCRIPT_NAME='slot-run'
LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
# shellcheck source-path=SCRIPTDIR
. "$LIB/common.sh"
# shellcheck source=proxy.sh
# shellcheck source-path=SCRIPTDIR
. "$LIB/proxy.sh"

slot=${1:?usage: slot-run.sh SLOT}
[[ $slot =~ ^[0-9]+$ ]] || die_config "slot must be a number, got: $slot"
SCRIPT_NAME="slot-run[$slot]"

require_env GITHUB_OWNER GITHUB_REPO GITHUB_APP_ID GITHUB_APP_INSTALLATION_ID GITHUB_APP_KEY_FILE \
  RUNNER_LABELS RUNNER_NAME_PREFIX RUNNER_IMAGE SLOT_CPUS SLOT_MEMORY
valid_name "$GITHUB_OWNER" || die_config 'GITHUB_OWNER has an invalid name'
valid_name "$GITHUB_REPO" || die_config 'GITHUB_REPO has an invalid name'
# The host runs exactly the image it pinned: a tag alone could change underneath it.
[[ $RUNNER_IMAGE =~ @sha256:[0-9a-f]{64}$ ]] \
  || die_config 'RUNNER_IMAGE must be pinned by digest (...@sha256:<64 hex>)'

run_dir=${GH_RUNNERS_RUN_DIR:-/run/gh-runners}
install -d -m 0700 "$run_dir"
umask 077
env_file="$run_dir/slot-$slot.jit"
id_file="$run_dir/slot-$slot.id"
container="gh-runner-$slot"
RUNNER_NAME="$RUNNER_NAME_PREFIX-$slot-$(date +%s)"
export RUNNER_NAME

# A leftover container from a crashed run would hold the name; stale files must not be reused.
docker rm -f "$container" >/dev/null 2>&1 || true
rm -f "$env_file" "$id_file"

repo="$GITHUB_OWNER/$GITHUB_REPO"
log "starting slot $slot for $repo"

# Not exported: the token reaches the helper scripts through stdin only.
token=$("$LIB/app-token.sh")
printf '%s' "$token" | "$LIB/repo-guard.sh"
printf '%s' "$token" | "$LIB/jitconfig.sh" "$env_file" "$id_file"
unset token

# `docker run` reads the env file while creating the container. Delete it as soon as the container
# exists, so the JIT config does not sit on disk while the job runs. slot-cleanup.sh also removes it.
(
  for _ in $(seq 1 100); do
    if docker inspect "$container" >/dev/null 2>&1; then break; fi
    sleep 0.2
  done
  rm -f "$env_file"
) &

proxy_setup
cleanup_workdir
log "running $container ($RUNNER_IMAGE)"
exec docker run --rm \
  --name "$container" \
  --label "gh-runners.slot=$slot" \
  --privileged \
  -v /var/lib/docker \
  --cpus "$SLOT_CPUS" \
  --memory "$SLOT_MEMORY" \
  --env-file "$env_file" \
  "${proxy_opts[@]}" \
  "$RUNNER_IMAGE"
