#!/usr/bin/env bash
# Requests a repository-level JIT runner config and stores it for `docker run --env-file`.
# Usage: jitconfig.sh ENV_FILE ID_FILE      (installation token on stdin)
#   ENV_FILE  gets the single line JITCONFIG=<value>, mode 0600
#   ID_FILE   gets "OWNER/REPO RUNNER_ID", for slot-cleanup.sh
# Nothing secret is printed.
#
# Env: GITHUB_OWNER, GITHUB_REPO, RUNNER_NAME, RUNNER_LABELS (comma separated),
#      optional RUNNER_GROUP_ID (default 1, the only group on a personal account).
set -euo pipefail
SCRIPT_NAME='jitconfig'
# shellcheck source=common.sh
# shellcheck source-path=SCRIPTDIR
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"

env_file=${1:?usage: jitconfig.sh ENV_FILE ID_FILE}
id_file=${2:?usage: jitconfig.sh ENV_FILE ID_FILE}
require_env GITHUB_OWNER GITHUB_REPO RUNNER_NAME RUNNER_LABELS
valid_name "$GITHUB_OWNER" || die_config 'GITHUB_OWNER has an invalid name'
valid_name "$GITHUB_REPO" || die_config 'GITHUB_REPO has an invalid name'
group_id=${RUNNER_GROUP_ID:-1}
[[ $group_id =~ ^[0-9]+$ ]] || die_config 'RUNNER_GROUP_ID must be a number'
repo="$GITHUB_OWNER/$GITHUB_REPO"

IFS= read -r API_AUTH || true
[[ -n $API_AUTH ]] || die_config 'no token on stdin'

body=$(jq -cn --arg name "$RUNNER_NAME" --arg labels "$RUNNER_LABELS" --argjson group "$group_id" \
  '{name: $name, runner_group_id: $group, labels: ($labels | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))), work_folder: "_work"}')
api POST "/repos/$repo/actions/runners/generate-jitconfig" "$body"
api_expect "JIT config request for $repo" 201

runner_id=$(jq -r '.runner.id // empty' <<<"$HTTP_BODY")
jit=$(jq -r '.encoded_jit_config // empty' <<<"$HTTP_BODY")
[[ $runner_id =~ ^[0-9]+$ && -n $jit ]] || die_transient 'JIT config response was incomplete'

umask 077
# The id file first: if anything below fails, cleanup still knows which runner to delete.
printf '%s %s\n' "$repo" "$runner_id" >"$id_file"
printf 'JITCONFIG=%s\n' "$jit" >"$env_file"
log "registered runner $RUNNER_NAME (id $runner_id) on $repo"
