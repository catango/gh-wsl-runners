#!/usr/bin/env bash
# Phase 6 demand dispatcher (docs/design/dynamic-assignment.md): polls the eligible private
# repositories for queued jobs that our runners could take and writes a demand snapshot that slots
# in dynamic mode read. Long-running (runners-dispatcher.service); it never registers a runner and
# never sees a JIT config.
#
# Eligible: listed in RUNNER_REPOS (or any, with RUNNER_REPOS=*), installed for the App, private.
# Re-checked every hour, so a repository the App is newly installed on is picked up within the hour
# in any-repository mode.
# A polling token that GitHub refuses (HTTP 401) before its lifetime is up is replaced at once, once
# per cycle; any other refusal drops the repository until the next eligibility check.
# Each cycle (ASSIGN_POLL_SEC), per eligible repository, with conditional requests (a 304 is free):
#   runs with status queued and in_progress, plus the not completed ones among the 30 newest runs
#   (the status-filtered list can miss a queued run) -> their jobs -> queued jobs without a runner
#   (runner_id null or 0) whose labels are a non-empty subset of RUNNER_LABELS; and the runners:
#   ours (<RUNNER_NAME_PREFIX>-<slot>-<epoch>), not busy, online or registered within
#   RUNNER_IDLE_TIMEOUT_SEC + 60 s (a fresh JIT runner is offline until its container connects).
# Output: $GH_RUNNERS_RUN_DIR/demand.json, written atomically, 0600, names and counts only:
#   {"generated_at": <epoch>, "repos": {"<name>": {"queued": N, "oldest_queued_at": <epoch|null>,
#                                                  "idle_runners": N}}}
# It is removed when the dispatcher stops, so a missing or old snapshot means "do not trust".
#
# Tokens (shell variables only, never exported or logged):
#   eligibility: permissions metadata:read, no repository list, used for GET /installation/repositories
#   polling:     actions, administration and metadata read, narrowed to the eligible repositories
#
# Env (runners.env): GITHUB_OWNER GITHUB_APP_ID GITHUB_APP_INSTALLATION_ID GITHUB_APP_KEY_FILE
#   RUNNER_LABELS RUNNER_NAME_PREFIX RUNNER_REPOS (comma separated names under GITHUB_OWNER, or * for
#   every private repository the App is installed on)
# Optional: ASSIGN_POLL_SEC (15) ASSIGN_MAX_AGE_SEC (60: how long a repository's last good result is
#   reused when its poll fails) ASSIGN_MAX_RUNS (20: runs looked at per list and repository)
#   RUNNER_IDLE_TIMEOUT_SEC (120) FAILURE_BACKOFF_SEC (30)
# Tuning and testing: DISPATCHER_TOKEN_TTL_SEC (3000) DISPATCHER_ELIGIBILITY_SEC (3600)
#   DISPATCHER_CYCLES (0 = run forever; N = stop after N cycles and keep the snapshot)
#
# Exit codes: 78 for configuration trouble (bad settings, bad credentials, the installation cannot
# be read): the unit does not restart it. Transient API trouble never ends the process: it backs off
# and tries again, and the snapshot ages until it is no longer trusted.
set -euo pipefail
SCRIPT_NAME='dispatcher'
LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
# shellcheck source-path=SCRIPTDIR
. "$LIB/common.sh"

require_env GITHUB_OWNER GITHUB_APP_ID GITHUB_APP_INSTALLATION_ID GITHUB_APP_KEY_FILE \
  RUNNER_LABELS RUNNER_NAME_PREFIX RUNNER_REPOS
valid_name "$GITHUB_OWNER" || die_config 'GITHUB_OWNER has an invalid name'
valid_name "$RUNNER_NAME_PREFIX" || die_config 'RUNNER_NAME_PREFIX has an invalid name'

poll=$(num ASSIGN_POLL_SEC 15 0)
max_age=$(num ASSIGN_MAX_AGE_SEC 60 1)
max_runs=$(num ASSIGN_MAX_RUNS 20 1)
recent_runs=30   # newest runs read without a status filter (see poll_repo)
idle_timeout=$(num RUNNER_IDLE_TIMEOUT_SEC 120 0)
token_ttl=$(num DISPATCHER_TOKEN_TTL_SEC 3000 0)
elig_every=$(num DISPATCHER_ELIGIBILITY_SEC 3600 0)
cycles=$(num DISPATCHER_CYCLES 0 0)

owner=$GITHUB_OWNER
owner_lc=${owner,,}
prefix=$RUNNER_NAME_PREFIX
mine=$(jq -cn --arg l "$RUNNER_LABELS" '$l | split(",") | map(gsub("^\\s+|\\s+$"; "") | ascii_downcase) | map(select(length > 0))')

declare -a wanted=() raw_repos=()
any_repo=0
if repos_any "$RUNNER_REPOS"; then
  # Any-repository mode: every private repository of the installation under GITHUB_OWNER.
  any_repo=1
  wanted_json='[]'
else
  IFS=, read -ra raw_repos <<<"$RUNNER_REPOS"
  for r in "${raw_repos[@]}"; do
    r=${r#"${r%%[![:space:]]*}"}
    r=${r%"${r##*[![:space:]]}"}
    [[ -n $r ]] || continue
    valid_name "$r" || die_config "RUNNER_REPOS has an invalid name: $r"
    wanted+=("${r,,}")
  done
  ((${#wanted[@]} > 0)) || die_config 'RUNNER_REPOS lists no repository'
  wanted_json=$(printf '%s\n' "${wanted[@]}" | jq -Rcs 'split("\n") | map(select(length > 0)) | unique')
fi

umask 077
ensure_workdir
cache=$WORKDIR/cache
mkdir -p "$cache"
run_dir=${GH_RUNNERS_RUN_DIR:-/run/gh-runners}
install -d -m 0700 "$run_dir"
snapshot=$run_dir/demand.json
rm -f "$snapshot"
on_exit() {
  cleanup_workdir
  # A stopped dispatcher must not leave a snapshot that looks alive (kept only when testing).
  if ((cycles == 0)); then rm -f "$snapshot"; fi
}
trap on_exit EXIT
trap 'exit 143' TERM INT

declare -a eligible=()
declare -A dropped=() last_json=() last_at=() warned=()
MINT_TOKEN=''
CBODY=''
REPO_JSON=''

# mint PERMISSIONS REPOSITORIES: an installation token with only those permissions (and only
# those repositories when given) in MINT_TOKEN. Returns app-token.sh's exit code. GITHUB_REPO (the
# static default) is removed from its environment: it would narrow the token to one repository, and
# its own back-off is switched off: the main loop backs off once.
mint() {
  local rc=0
  MINT_TOKEN=$(env -u GITHUB_REPO FAILURE_BACKOFF_SEC=0 TOKEN_PERMISSIONS="$1" TOKEN_REPOSITORIES="$2" "$LIB/app-token.sh") || rc=$?
  return "$rc"
}

# cached_get PATH: conditional GET with a per-path cache. The body is left in CBODY. Returns 0 for
# a 200 or a 304, 1 for a transient failure, 2 for a refusal (HTTP 4xx other than rate limits).
cached_get() {
  local key f
  key=$(printf '%s' "$1" | sha256sum | cut -c1-24)
  f=$cache/$key
  API_IF_NONE_MATCH=''
  if [[ -s $f.etag && -f $f.body ]]; then API_IF_NONE_MATCH=$(<"$f.etag"); fi
  api GET "$1"
  API_IF_NONE_MATCH=''
  case $API_CLASS in
    ok)
      printf '%s' "$HTTP_BODY" >"$f.body"
      if [[ -n $HTTP_ETAG ]]; then printf '%s' "$HTTP_ETAG" >"$f.etag"; else rm -f "$f.etag"; fi
      CBODY=$HTTP_BODY
      ;;
    notmodified)
      if [[ -f $f.body ]]; then
        touch "$f.body"
        CBODY=$(<"$f.body")
      else
        rm -f "$f.etag"
        return 1
      fi
      ;;
    transient) return 1 ;;
    *) return 2 ;;
  esac
}

# mint_poll_token: a polling token (read access to the eligible repositories) in poll_token, its
# birth in token_at. Returns app-token.sh's exit code; call it directly, not in a subshell.
mint_poll_token() {
  local rc=0
  mint 'actions:read,administration:read,metadata:read' "$(IFS=,; printf '%s' "${eligible[*]}")" || rc=$?
  if ((rc == 0)); then
    poll_token=$MINT_TOKEN
    MINT_TOKEN=''
    token_at=$now
    need_token=0
  fi
  return "$rc"
}

last_missing='' last_public=''
# refresh_eligibility: sets the array `eligible` (canonical names). Returns 0, 1 (transient) or 78.
refresh_eligibility() {
  local rc=0 page=1 n all='[]' res missing public
  mint 'metadata:read' '' || rc=$?
  ((rc == 0)) || return "$rc"
  API_AUTH=$MINT_TOKEN
  MINT_TOKEN=''
  while :; do
    api GET "/installation/repositories?per_page=100&page=$page"
    case $API_CLASS in
      ok) ;;
      transient) return 1 ;;
      *)
        log "error: listing the installation's repositories: HTTP $HTTP_STATUS"
        return 78
        ;;
    esac
    n=$(jq -r '.repositories | length' <<<"$HTTP_BODY")
    all=$(jq -c --argjson prev "$all" '$prev + [.repositories[] | {name, private, owner: .owner.login}]' <<<"$HTTP_BODY")
    ((n >= 100 && page < 10)) || break
    page=$((page + 1))
  done
  API_AUTH=''
  res=$(jq -c --argjson want "$wanted_json" --argjson any "$any_repo" --arg owner "$owner_lc" '
    [.[] | select((.owner | ascii_downcase) == $owner)] as $inst
    | [$inst[] | select($any == 1 or ((.name | ascii_downcase) as $n | any($want[]; . == $n)))] as $hit
    | {eligible: [$hit[] | select(.private == true) | .name],
       public: [$hit[] | select(.private != true) | .name],
       missing: [$want[] | select(. as $w | any($inst[]; (.name | ascii_downcase) == $w) | not)]}' <<<"$all")
  mapfile -t eligible < <(jq -r '.eligible[]' <<<"$res")
  missing=$(jq -r '.missing | join(", ")' <<<"$res")
  public=$(jq -r '.public | join(", ")' <<<"$res")
  if [[ $missing != "$last_missing" ]]; then
    last_missing=$missing
    [[ -z $missing ]] || log "not served: not installed for the App: $missing"
  fi
  if [[ $public != "$last_public" ]]; then
    last_public=$public
    [[ -z $public ]] || log "not served: not private: $public"
  fi
  dropped=()
  find "$cache" -type f -mmin +120 -delete 2>/dev/null || true
  return 0
}

# poll_repo NAME: REPO_JSON gets {queued, oldest_queued_at, idle_runners}. Returns 0, 1 or 2 as cached_get.
poll_repo() {
  local r=$1 st id p total jobs_all='[]' demand idle
  local -a ids=()
  local -A seen=()
  # Three lists, their run ids combined: the two status filters (they reach back past the newest
  # runs) and the newest runs without a filter, of which the ones not completed count. GitHub's
  # status-filtered list was seen to leave out a run that the run itself and the unfiltered list
  # showed as queued (2026-12-23), so no job of that run was ever counted.
  for st in queued in_progress recent; do
    if [[ $st == recent ]]; then
      p="/repos/$owner/$r/actions/runs?per_page=$recent_runs"
    else
      p="/repos/$owner/$r/actions/runs?status=$st&per_page=100"
    fi
    cached_get "$p" || return $?
    total=$(jq -r '.total_count // 0' <<<"$CBODY")
    [[ $st != recent ]] || total=0
    while IFS= read -r id; do
      [[ $id =~ ^[0-9]+$ ]] || continue
      [[ -z ${seen[$id]:-} ]] || continue
      seen[$id]=1
      ids+=("$id")
    done < <(jq -r --argjson m "$max_runs" --arg st "$st" \
      '[.workflow_runs[]? | select($st != "recent" or .status != "completed") | .id][:$m][]' <<<"$CBODY")
    if ((total > max_runs)) && [[ -z ${warned[$r/$st]:-} ]]; then
      warned[$r/$st]=1
      log "$r has $total runs with status $st; only the newest $max_runs are looked at (ASSIGN_MAX_RUNS)"
    fi
  done
  for id in "${ids[@]}"; do
    cached_get "/repos/$owner/$r/actions/runs/$id/jobs?per_page=100" || return $?
    jobs_all=$(jq -c --argjson prev "$jobs_all" '$prev + [.jobs[]? | {status, runner_id, labels, created_at}]' <<<"$CBODY")
  done
  demand=$(jq -c --argjson mine "$mine" '
    [.[] | select(.status == "queued" and ((.runner_id // 0) == 0))
         | select((.labels // [] | map(ascii_downcase)) as $l
                  | ($l | length) > 0 and ($l | all(. as $x | any($mine[]; . == $x))))] as $q
    | {queued: ($q | length), oldest_queued_at: ([$q[].created_at | fromdateiso8601?] | min)}' <<<"$jobs_all")
  cached_get "/repos/$owner/$r/actions/runners?per_page=100" || return $?
  idle=$(jq -r --arg p "$prefix" --argjson now "$(date +%s)" --argjson win "$((idle_timeout + 60))" '
    [.runners[]?
     | select(.name | startswith($p + "-") and (ltrimstr($p + "-") | test("^[0-9]+-[0-9]+$")))
     | select(.busy == false)
     | select(.status == "online" or ((.name | capture("-(?<e>[0-9]+)$").e | tonumber) >= ($now - $win)))]
    | length' <<<"$CBODY")
  REPO_JSON=$(jq -cn --argjson d "$demand" --argjson i "$idle" '$d + {idle_runners: $i}')
}

# write_snapshot NOW: the snapshot from the repositories' last good results that are young enough.
write_snapshot() {
  local now=$1 r entries='{}' tmp summary
  for r in "${eligible[@]}"; do
    [[ -z ${dropped[$r]:-} && -n ${last_json[$r]:-} ]] || continue
    ((now - ${last_at[$r]} < max_age)) || continue
    entries=$(jq -c --arg r "$r" --argjson e "${last_json[$r]}" '. + {($r): $e}' <<<"$entries")
  done
  tmp=$(mktemp "$run_dir/.demand.XXXXXX")
  jq -cn --argjson now "$now" --argjson repos "$entries" '{generated_at: $now, repos: $repos}' >"$tmp"
  mv -f "$tmp" "$snapshot"
  summary=$(jq -r 'if (.repos | length) == 0 then "no repositories"
    else .repos | to_entries | map("\(.key) queued=\(.value.queued) idle=\(.value.idle_runners)") | join(", ") end' "$snapshot")
  if [[ $summary != "${last_summary:-}" ]]; then
    last_summary=$summary
    log "demand: $summary"
  fi
}

last_summary=''
elig_at=-1
token_at=-1
need_token=1
poll_token=''
cycle=0
if ((any_repo)); then
  log "started: every private repository of the installation (RUNNER_REPOS=*), poll every ${poll}s"
else
  log "started: ${#wanted[@]} repository name(s) in RUNNER_REPOS, poll every ${poll}s"
fi
while :; do
  cycle=$((cycle + 1))
  now=$(date +%s)
  transient=0

  if ((elig_at < 0 || now - elig_at >= elig_every)); then
    rc=0
    refresh_eligibility || rc=$?
    case $rc in
      0)
        elig_at=$now
        need_token=1
        ;;
      78) exit "$EX_CONFIG" ;;
      *)
        log 'could not refresh the eligible repositories; will retry'
        transient=1
        ;;
    esac
  fi

  if ((!transient && ${#eligible[@]} > 0)) && ((need_token || now - token_at >= token_ttl)); then
    rc=0
    mint_poll_token || rc=$?
    case $rc in
      0) ;;
      78) exit "$EX_CONFIG" ;;
      *)
        log 'could not get a polling token; will retry'
        transient=1
        ;;
    esac
  fi

  if ((!transient)); then
    API_AUTH=$poll_token
    reminted=0
    for r in "${eligible[@]}"; do
      [[ -z ${dropped[$r]:-} ]] || continue
      rc=0
      poll_repo "$r" || rc=$?
      if ((rc == 2)) && [[ $HTTP_STATUS == 401 ]] && ((!reminted)); then
        # A 401 means the polling token is no longer valid although its lifetime has not run out
        # (installation tokens last an hour; a clock that lagged behind, for example after the host
        # slept, makes the dispatcher think it is younger). Mint a new one, once per cycle, and ask
        # again: dropping the repository would leave it unserved until the next eligibility check.
        reminted=1
        need_token=1
        log 'the polling token was refused (HTTP 401): minting a new one'
        rc=0
        mint_poll_token || rc=$?
        case $rc in
          0)
            API_AUTH=$poll_token
            rc=0
            poll_repo "$r" || rc=$?
            ;;
          78) exit "$EX_CONFIG" ;;
          *)
            log 'could not get a polling token; will retry'
            transient=1
            break
            ;;
        esac
      fi
      case $rc in
        0)
          last_json[$r]=$REPO_JSON
          last_at[$r]=$now
          ;;
        1)
          log "polling $r failed (transient)"
          transient=1
          ;;
        *)
          log "polling $r was refused (HTTP $HTTP_STATUS): not served until the next eligibility check"
          dropped[$r]=1
          unset "last_json[$r]"
          ;;
      esac
    done
    API_AUTH=''
    write_snapshot "$now"
    if [[ ${HTTP_RATE_REMAINING:-} =~ ^[0-9]+$ ]] && ((HTTP_RATE_REMAINING < 200)); then
      log "warning: only $HTTP_RATE_REMAINING API requests left in this rate-limit window"
    fi
  fi

  if ((transient)); then backoff; fi
  if ((cycles > 0 && cycle >= cycles)); then break; fi
  sleep "$poll" &
  wait $!
done
