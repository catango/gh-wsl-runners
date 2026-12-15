#!/usr/bin/env bash
# Fails (exit 78) unless GITHUB_OWNER/GITHUB_REPO is a PRIVATE repository the GitHub App can reach.
# Runs before every registration: this is what keeps the runners off public repositories.
# Reads the installation token on stdin (not argv, not the environment).
#
# Env: GITHUB_OWNER, GITHUB_REPO.
set -euo pipefail
SCRIPT_NAME='repo-guard'
# shellcheck source=common.sh
# shellcheck source-path=SCRIPTDIR
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"

require_env GITHUB_OWNER GITHUB_REPO
valid_name "$GITHUB_OWNER" || die_config 'GITHUB_OWNER has an invalid name'
valid_name "$GITHUB_REPO" || die_config 'GITHUB_REPO has an invalid name'
repo="$GITHUB_OWNER/$GITHUB_REPO"

IFS= read -r API_AUTH || true
[[ -n $API_AUTH ]] || die_config 'no token on stdin'

api GET "/repos/$repo"
case $HTTP_STATUS in
  200) ;;
  404) die_config "refusing $repo: not found, or the GitHub App is not installed on it" ;;
  301 | 302 | 307 | 308) die_config "refusing $repo: the repository was renamed or moved; update GITHUB_REPO" ;;
  *) api_expect "repository lookup for $repo" 200 ;;
esac

private=$(jq -r '.private' <<<"$HTTP_BODY")
if [[ $private != true ]]; then
  die_config "refusing $repo: the repository is not private (private=${private}); runners are for private repositories only"
fi
log "$repo is private"
