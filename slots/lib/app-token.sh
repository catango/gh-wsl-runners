#!/usr/bin/env bash
# Prints a GitHub App installation token on stdout (and nothing else there).
# Signs a short-lived RS256 JWT with the App key, then exchanges it for an installation token,
# narrowed to TOKEN_REPOSITORIES (several repositories) or else GITHUB_REPO (one) when set, and to
# TOKEN_PERMISSIONS when that is set.
#
# Env: GITHUB_APP_ID, GITHUB_APP_INSTALLATION_ID, GITHUB_APP_KEY_FILE, optional GITHUB_REPO,
# TOKEN_REPOSITORIES (comma separated repository names; wins over GITHUB_REPO) and
# TOKEN_PERMISSIONS (comma separated name:level pairs such as actions:read,administration:read; the
# token then carries only those permissions, which must be a subset of the App's own).
# The key file must be readable and not accessible to group/others.
set -euo pipefail
SCRIPT_NAME='app-token'
# shellcheck source=common.sh
# shellcheck source-path=SCRIPTDIR
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"

require_env GITHUB_APP_ID GITHUB_APP_INSTALLATION_ID GITHUB_APP_KEY_FILE
[[ $GITHUB_APP_INSTALLATION_ID =~ ^[0-9]+$ ]] || die_config 'GITHUB_APP_INSTALLATION_ID must be a number'
[[ -f $GITHUB_APP_KEY_FILE && -r $GITHUB_APP_KEY_FILE ]] \
  || die_config "GITHUB_APP_KEY_FILE is not a readable file: $GITHUB_APP_KEY_FILE"
[[ $(stat -c %a "$GITHUB_APP_KEY_FILE") =~ ^[0-7]00$ ]] \
  || die_config "$GITHUB_APP_KEY_FILE must not be accessible to group or others (chmod 600)"

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

now=$(date +%s)
header='{"alg":"RS256","typ":"JWT"}'
# iat is backdated by 60 s for clock drift; exp stays well within GitHub's 10 minute maximum.
payload=$(jq -cn --argjson iat "$((now - 60))" --argjson exp "$((now + 540))" --arg iss "$GITHUB_APP_ID" \
  '{iat: $iat, exp: $exp, iss: $iss}')
unsigned="$(printf '%s' "$header" | b64url).$(printf '%s' "$payload" | b64url)"
signature=$(printf '%s' "$unsigned" | openssl dgst -sha256 -sign "$GITHUB_APP_KEY_FILE" -binary | b64url) \
  || die_config 'could not sign the JWT: is GITHUB_APP_KEY_FILE a valid RSA private key?'

API_AUTH="$unsigned.$signature"
body='{}'
if [[ -n ${TOKEN_REPOSITORIES:-} ]]; then
  repo_list=()
  IFS=, read -ra repo_list <<<"$TOKEN_REPOSITORIES"
  for repo_name in "${repo_list[@]}"; do
    valid_name "$repo_name" || die_config 'TOKEN_REPOSITORIES has an invalid name'
  done
  [[ $TOKEN_REPOSITORIES != *, && $TOKEN_REPOSITORIES != ,* && $TOKEN_REPOSITORIES != *,,* ]] \
    || die_config 'TOKEN_REPOSITORIES has an empty entry'
  body=$(jq -c --arg r "$TOKEN_REPOSITORIES" '. + {repositories: ($r | split(","))}' <<<"$body")
elif [[ -n ${GITHUB_REPO:-} ]]; then
  valid_name "$GITHUB_REPO" || die_config 'GITHUB_REPO has an invalid name'
  body=$(jq -c --arg repo "$GITHUB_REPO" '. + {repositories: [$repo]}' <<<"$body")
fi
if [[ -n ${TOKEN_PERMISSIONS:-} ]]; then
  [[ $TOKEN_PERMISSIONS =~ ^[a-z_]+:(read|write)(,[a-z_]+:(read|write))*$ ]] \
    || die_config 'TOKEN_PERMISSIONS must look like actions:read,administration:read'
  body=$(jq -c --arg p "$TOKEN_PERMISSIONS" \
    '. + {permissions: ($p | split(",") | map(split(":") | {(.[0]): .[1]}) | add)}' <<<"$body")
fi
[[ $body != '{}' ]] || body=''
api POST "/app/installations/$GITHUB_APP_INSTALLATION_ID/access_tokens" "$body"
api_expect 'installation token request' 201

token=$(jq -r '.token // empty' <<<"$HTTP_BODY")
[[ -n $token ]] || die_transient 'installation token response had no token'
printf '%s\n' "$token"
