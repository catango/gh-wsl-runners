#!/usr/bin/env bash
# Shared helpers for the slot scripts. Source it; do not execute it.
# shellcheck shell=bash
#
# Exit code conventions (see gh-runner@.service):
#   0   success
#   1   transient failure (network, 5xx, rate limit): sleeps FAILURE_BACKOFF_SEC first, systemd restarts
#   78  configuration or policy failure (EX_CONFIG): the repository is not private, the App cannot
#       reach it, bad credentials or settings. RestartPreventExitStatus=78 stops the slot.
#
# Secrets: tokens and JIT configs live only in shell variables and files under the 0700 runtime
# directory. They are never exported, put on a command line, or logged. curl receives the
# Authorization header on stdin (-H @-), so it does not show up in `ps`.

API_BASE='https://api.github.com'
EX_CONFIG=78
FAILURE_BACKOFF_SEC=${FAILURE_BACKOFF_SEC:-30}

WORKDIR=''
cleanup_workdir() {
  [[ -z $WORKDIR ]] || rm -rf "$WORKDIR"
  WORKDIR=''
}

log() { printf '%s: %s\n' "${SCRIPT_NAME:-slot}" "$*" >&2; }

die_config() {
  log "error: $*"
  exit "$EX_CONFIG"
}

# Waits before a transient failure exits, so systemd never restarts into a tight loop.
# Honours Retry-After from the last API response (capped at 5 minutes).
backoff() {
  local s=$FAILURE_BACKOFF_SEC
  if [[ ${HTTP_RETRY_AFTER:-} =~ ^[0-9]+$ ]] && ((HTTP_RETRY_AFTER > s)); then
    s=$((HTTP_RETRY_AFTER > 300 ? 300 : HTTP_RETRY_AFTER))
  fi
  if ((s > 0)); then
    log "backing off ${s}s before exiting"
    sleep "$s"
  fi
}

die_transient() {
  log "error: $*"
  backoff
  exit 1
}

require_env() {
  local name
  for name in "$@"; do
    [[ -n ${!name:-} ]] || die_config "$name is not set (see /etc/gh-runners/runners.env)"
  done
}

# Owner and repository names end up in URL paths: accept GitHub's character set only.
valid_name() {
  [[ $1 =~ ^[A-Za-z0-9._-]+$ && $1 != . && $1 != .. ]]
}

# repos_any VALUE: true when RUNNER_REPOS is the single wildcard `*`: every private repository the
# App is installed on (Phase 6, any-repository mode). Anything else is a list of names.
repos_any() {
  [[ $1 =~ ^[[:space:]]*\*[[:space:]]*$ ]]
}

# Sets WORKDIR (a private temp dir for response headers). Call it directly, never in $(...):
# a subshell would run the cleanup trap on exit and delete the directory again.
ensure_workdir() {
  if [[ -z $WORKDIR ]]; then
    WORKDIR=$(mktemp -d)
    trap cleanup_workdir EXIT
  fi
}

# api METHOD PATH [JSON_BODY]
# Bearer credential comes from the shell variable API_AUTH (never exported). Sets HTTP_STATUS,
# HTTP_BODY, HTTP_RETRY_AFTER, HTTP_RATE_REMAINING, HTTP_ETAG and API_CLASS
# (ok|notmodified|transient|config).
# Conditional requests: when the shell variable API_IF_NONE_MATCH holds an ETag (as returned in
# HTTP_ETAG by an earlier call), it is sent as If-None-Match and a 304 comes back as API_CLASS
# notmodified with an empty body. Anything that does not look like an ETag is not sent. A caller that
# does not use conditional requests never sees notmodified: api_expect treats it as a failure.
# No redirects are followed: a moved repository is a configuration problem, not something to chase.
api() {
  local method=$1 path=$2 body=${3:-} hdr resp rc=0
  local -a args=(-sS --proto '=https' --tlsv1.2 --connect-timeout 10 --max-time 30
    -X "$method" -H @-
    -H 'Accept: application/vnd.github+json'
    -H 'X-GitHub-Api-Version: 2022-11-28'
    -H 'User-Agent: gh-wsl-runners')
  [[ -z $body ]] || args+=(-H 'Content-Type: application/json' --data-raw "$body")
  if [[ ${API_IF_NONE_MATCH:-} =~ ^(W\/)?\"[A-Za-z0-9._:+=\/-]+\"$ ]]; then
    args+=(-H "If-None-Match: $API_IF_NONE_MATCH")
  fi
  ensure_workdir
  hdr="$WORKDIR/headers"
  : >"$hdr"
  resp=$(printf 'Authorization: Bearer %s\n' "${API_AUTH:?}" \
    | curl "${args[@]}" -D "$hdr" -w '\n%{http_code}' "$API_BASE$path") || rc=$?
  if ((rc != 0)); then
    HTTP_STATUS=000
    HTTP_BODY=''
  else
    HTTP_STATUS=${resp##*$'\n'}
    HTTP_BODY=${resp%$'\n'*}
  fi
  HTTP_RETRY_AFTER=$(awk 'tolower($1) == "retry-after:" { gsub(/\r/, "", $2); v = $2 } END { print v }' "$hdr")
  HTTP_RATE_REMAINING=$(awk 'tolower($1) == "x-ratelimit-remaining:" { gsub(/\r/, "", $2); v = $2 } END { print v }' "$hdr")
  # shellcheck disable=SC2034 # read by the callers that make conditional requests
  HTTP_ETAG=$(awk 'tolower($1) == "etag:" { gsub(/\r/, ""); sub(/^[^:]*:[ \t]*/, ""); v = $0 } END { print v }' "$hdr")
  case $HTTP_STATUS in
    2??) API_CLASS=ok ;;
    304) API_CLASS=notmodified ;;
    000 | 408 | 429 | 5??) API_CLASS=transient ;;
    403)
      # 403 is both "not allowed" and the secondary rate limit.
      if [[ $HTTP_RATE_REMAINING == 0 || -n $HTTP_RETRY_AFTER ]]; then
        API_CLASS=transient
      else
        API_CLASS=config
      fi
      ;;
    *) API_CLASS=config ;;
  esac
}

# api_expect CONTEXT STATUS: returns when the last response had that status, otherwise exits with
# the right code. Only GitHub's short "message" is logged, never the body.
api_expect() {
  local context=$1 want=$2 msg=''
  [[ $HTTP_STATUS == "$want" ]] && return 0
  if [[ -n $HTTP_BODY ]]; then
    msg=$(jq -r '.message // empty' <<<"$HTTP_BODY" 2>/dev/null | head -c 200 || true)
  fi
  local text="$context: HTTP $HTTP_STATUS${msg:+ ($msg)}"
  if [[ $API_CLASS == transient ]]; then
    die_transient "$text"
  fi
  die_config "$text"
}

# num NAME DEFAULT MIN: prints the setting's value (or the default); it has to be a number of at
# least MIN, otherwise the script exits with the configuration code. Call it in $(...).
num() {
  local v=${!1:-$2}
  if [[ $v =~ ^[0-9]+$ ]] && ((v >= $3)); then
    printf '%s' "$v"
  else
    die_config "$1 must be a number of at least $3"
  fi
}
