#!/usr/bin/env bash
# Tests for slots/lib/dispatcher.sh (Phase 6). No network: `curl` is a stub that behaves like the
# GitHub server for the parts the dispatcher uses (canned answers per method and path, ETags with
# 304 for a matching If-None-Match, per-request answer sequences). jq, openssl and bash are real.
# The only key used is a throwaway RSA key generated in a temp dir and deleted on exit.
# Run: scripts/test-dispatcher.sh   (also part of scripts/lint.sh all)
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

for tool in jq openssl; do
  command -v "$tool" >/dev/null || {
    echo "error: $tool not found" >&2
    exit 2
  }
done

STUBS=$T/bin RESP=$T/resp LOG=$T/log RUN=$T/run
mkdir -p "$STUBS" "$RESP" "$LOG" "$RUN"
export PATH="$STUBS:$PATH"
STUB_REAL_SLEEP=$(command -v sleep)
export STUB_REAL_SLEEP
export STUB_RESP=$RESP STUB_LOG=$LOG
export GH_RUNNERS_RUN_DIR=$RUN
export FAILURE_BACKOFF_SEC=0

cat >"$STUBS/curl" <<'EOF'
#!/usr/bin/env bash
# Records argv and stdin (the Authorization header arrives on stdin). Serves canned answers from
# $STUB_RESP/<METHOD>_<path with / as _>.{status,body,etag,fail}; the n-th request for a key prefers
# $key.<n>.{status,body}. A GET whose If-None-Match equals the key's etag gets a 304.
printf '%s\n' "$*" >>"$STUB_LOG/curl.args"
cat >>"$STUB_LOG/curl.stdin"
method=GET hdr='' url='' inm=''
while (($#)); do
  case $1 in
    -X) method=$2; shift ;;
    -D) hdr=$2; shift ;;
    -H) case $2 in 'If-None-Match: '*) inm=${2#If-None-Match: } ;; esac; shift ;;
    --data-raw) printf '%s\n' "$2" >>"$STUB_LOG/curl.body"; shift ;;
    -*) ;;
    *) url=$1 ;;
  esac
  shift
done
path=${url#https://api.github.com}
key="${method}_${path//\//_}"
echo "$key" >>"$STUB_LOG/curl.keys"
printf '%s\n' "$inm" >>"$STUB_LOG/curl.inm"
n=$(($(cat "$STUB_LOG/n.$key" 2>/dev/null || echo 0) + 1))
echo "$n" >"$STUB_LOG/n.$key"
pick() { if [[ -f $STUB_RESP/$key.$n.$1 ]]; then echo "$STUB_RESP/$key.$n.$1"; else echo "$STUB_RESP/$key.$1"; fi; }
[[ ! -f $STUB_RESP/$key.fail ]] || exit 7
body=''
[[ ! -f $(pick body) ]] || body=$(<"$(pick body)")
status=599
[[ ! -f $(pick status) ]] || status=$(<"$(pick status)")
etag=''
[[ ! -f $STUB_RESP/$key.etag ]] || etag=$(<"$STUB_RESP/$key.etag")
if [[ $status == 200 && -n $etag && $inm == "$etag" ]]; then
  status=304
  body=''
fi
if [[ -n $hdr ]]; then
  {
    printf 'x-ratelimit-remaining: 4000\r\n'
    [[ -z $etag ]] || printf 'etag: %s\r\n' "$etag"
  } >"$hdr"
fi
printf '%s\n%s' "$body" "$status"
EOF
cat >"$STUBS/sleep" <<'EOF'
#!/usr/bin/env bash
# Records the request; sleeps for real only when STUB_SLEEP_REAL=1.
printf '%s\n' "$*" >>"$STUB_LOG/sleep.calls"
[[ ${STUB_SLEEP_REAL:-0} != 1 ]] || exec "$STUB_REAL_SLEEP" "$@"
EOF
chmod +x "$STUBS/sleep"
chmod +x "$STUBS/curl"

openssl genrsa -out "$T/app.pem" 2048 2>/dev/null
chmod 600 "$T/app.pem"

# --- harness ----------------------------------------------------------------------------------
PASS=0 FAIL=0 rc=0
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
check() {
  local desc=$1
  shift
  if "$@"; then pass "$desc"; else fail "$desc"; fi
}
has() { grep -qF -- "$2" "$1"; }
lacks() { ! grep -qF -- "$2" "$1" 2>/dev/null; }
rc_is() { [[ $rc == "$1" ]]; }
run() {
  rc=0
  "$@" >"$T/out" 2>"$T/err" || rc=$?
}
reset() {
  rm -rf "$RESP" "$LOG" "$RUN"
  mkdir -p "$RESP" "$LOG" "$RUN"
  chmod 700 "$RUN"
}
# resp METHOD PATH STATUS [BODY]
resp() {
  local key="${1}_${2//\//_}"
  rm -f "$RESP/$key".*
  printf '%s' "$3" >"$RESP/$key.status"
  printf '%s' "${4:-}" >"$RESP/$key.body"
}
# resp_n METHOD PATH N STATUS [BODY]: the answer to the N-th request for that key only
resp_n() {
  local key="${1}_${2//\//_}"
  printf '%s' "$4" >"$RESP/$key.$3.status"
  printf '%s' "${5:-}" >"$RESP/$key.$3.body"
}
# getj PATH BODY [STATUS]: a GET answer with a stable ETag
getj() {
  local key="GET_${1//\//_}"
  resp GET "$1" "${3:-200}" "$2"
  printf '"etag-%s"' "$(printf '%s' "$1" | cksum | cut -d' ' -f1)" >"$RESP/$key.etag"
}
count_keys() { grep -c -- "$1" "$LOG/curl.keys" 2>/dev/null || true; }

NOW=$(date +%s)
epoch() { date -u -d "$1" +%s; }
OLDEST=$(epoch 2026-12-18T10:00:05Z)

set_env() {
  export GITHUB_OWNER=o GITHUB_REPO=static-default GITHUB_APP_ID=12345 GITHUB_APP_INSTALLATION_ID=42
  export GITHUB_APP_KEY_FILE=$T/app.pem RUNNER_LABELS=self-hosted,linux,x64,wsl-ubuntu-26.04
  export RUNNER_NAME_PREFIX=wsl RUNNER_REPOS='R1, r2,r3,r4,r5'
  export ASSIGN_POLL_SEC=0 DISPATCHER_CYCLES=1
  unset ASSIGN_MAX_AGE_SEC ASSIGN_MAX_RUNS RUNNER_IDLE_TIMEOUT_SEC DISPATCHER_TOKEN_TTL_SEC DISPATCHER_ELIGIBILITY_SEC
}
tokens() {
  resp_n POST /app/installations/42/access_tokens 1 201 '{"token":"ghs_elig1"}'
  resp_n POST /app/installations/42/access_tokens 2 201 '{"token":"ghs_poll2"}'
  resp_n POST /app/installations/42/access_tokens 3 201 '{"token":"ghs_elig3"}'
  resp_n POST /app/installations/42/access_tokens 4 201 '{"token":"ghs_poll4"}'
}
# The installation: r1 (listed in the settings as R1) and r2 private, r3 public, r4 owned by
# someone else, r6 private but not in RUNNER_REPOS; r5 is not installed at all.
fixture_installation() {
  getj '/installation/repositories?per_page=100&page=1' '{"total_count":5,"repositories":[
    {"name":"r1","private":true,"owner":{"login":"o"}},
    {"name":"r2","private":true,"owner":{"login":"O"}},
    {"name":"r3","private":false,"owner":{"login":"o"}},
    {"name":"r4","private":true,"owner":{"login":"other"}},
    {"name":"r6","private":true,"owner":{"login":"o"}}]}'
}
job() { # job STATUS RUNNER_ID LABELS_JSON CREATED   (runner id: null, 0 or a number)
  printf '{"name":"SECRETJOBNAME","status":"%s","runner_id":%s,"labels":%s,"created_at":"%s"}' "$1" "$2" "$3" "$4"
}
fixture_repos() {
  local d=/repos/o/r1/actions
  getj "$d/runs?status=queued&per_page=100" '{"total_count":2,"workflow_runs":[{"id":101},{"id":103}]}'
  getj "$d/runs?status=in_progress&per_page=100" '{"total_count":2,"workflow_runs":[{"id":102},{"id":101}]}'
  getj "$d/runs?per_page=30" '{"total_count":40,"workflow_runs":[{"id":104,"status":"completed"},{"id":103,"status":"queued"},{"id":102,"status":"in_progress"},{"id":101,"status":"queued"},{"id":100,"status":"queued"}]}'
  getj "$d/runs/100/jobs?per_page=100" '{"jobs":[]}'
  getj "$d/runs/101/jobs?per_page=100" "{\"jobs\":[
    $(job queued null '["self-hosted","wsl-ubuntu-26.04"]' 2026-12-18T10:00:10Z),
    $(job queued 0 '["Self-Hosted","LINUX"]' 2026-12-18T10:00:05Z),
    $(job queued 55 '["self-hosted"]' 2026-12-18T09:00:00Z),
    $(job queued null '["ubuntu-latest"]' 2026-12-18T09:00:00Z),
    $(job queued null '[]' 2026-12-18T09:00:00Z),
    $(job in_progress 9 '["self-hosted"]' 2026-12-18T09:00:00Z),
    $(job completed 3 '["self-hosted"]' 2026-12-18T09:00:00Z),
    $(job waiting null '["self-hosted"]' 2026-12-18T09:00:00Z)]}"
  getj "$d/runs/102/jobs?per_page=100" "{\"jobs\":[$(job queued 0 '["self-hosted"]' 2026-12-18T10:01:00Z)]}"
  getj "$d/runs/103/jobs?per_page=100" '{"jobs":[]}'
  getj "$d/runners?per_page=100" "{\"runners\":[
    {\"name\":\"wsl-1-$((NOW - 30))\",\"status\":\"online\",\"busy\":false},
    {\"name\":\"wsl-2-$((NOW - 30))\",\"status\":\"offline\",\"busy\":false},
    {\"name\":\"wsl-3-$((NOW - 1000))\",\"status\":\"offline\",\"busy\":false},
    {\"name\":\"wsl-1-$((NOW - 10))\",\"status\":\"online\",\"busy\":true},
    {\"name\":\"other-1-$((NOW - 10))\",\"status\":\"online\",\"busy\":false},
    {\"name\":\"wsl-x-123\",\"status\":\"online\",\"busy\":false},
    {\"name\":\"wsl-1-5-6\",\"status\":\"online\",\"busy\":false},
    {\"name\":\"wsl-ubuntu-box\",\"status\":\"online\",\"busy\":false},
    {\"name\":\"1-2\",\"status\":\"online\",\"busy\":false}]}"
  d=/repos/o/r2/actions
  getj "$d/runs?status=queued&per_page=100" '{"total_count":0,"workflow_runs":[]}'
  getj "$d/runs?status=in_progress&per_page=100" '{"total_count":0,"workflow_runs":[]}'
  getj "$d/runs?per_page=30" '{"total_count":3,"workflow_runs":[{"id":201,"status":"completed"}]}'
  getj "$d/runners?per_page=100" '{"runners":[]}'
}
setup() { reset; set_env; tokens; fixture_installation; fixture_repos; }
D=$ROOT/slots/lib/dispatcher.sh
SNAP=$RUN/demand.json
EXPECTED=$(jq -S -c -n --argjson o "$OLDEST" '{r1: {queued: 3, oldest_queued_at: $o, idle_runners: 2}, r2: {queued: 0, oldest_queued_at: null, idle_runners: 0}}')
repos_of() { jq -S -c '.repos' "$SNAP"; }

# --- demand ------------------------------------------------------------------------------------
echo 'demand snapshot'
setup
run "$D"
check 'a cycle succeeds' rc_is 0
check 'the snapshot counts queued jobs, the oldest and our idle runners per repository' test "$(repos_of)" = "$EXPECTED"
check 'generated_at is the current time' test "$(jq -r '(.generated_at - '"$NOW"') | if . >= 0 and . < 60 then "ok" else "bad" end' "$SNAP")" = ok
check 'the snapshot is mode 0600' test "$(stat -c %a "$SNAP")" = 600
check 'no temp files are left in the run directory' test "$(find "$RUN" -mindepth 1 | wc -l)" = 1
check 'a run listed as queued and in progress is looked at once' test "$(count_keys 'runs_101_jobs')" = 1
check 'a run that is in the unfiltered list as well is still looked at once' test "$(count_keys 'runs_102_jobs')" = 1
check 'a run older than the others is found in the unfiltered list too' test "$(count_keys 'runs_100_jobs')" = 1
check 'a completed run of the unfiltered list is never looked at' test "$(count_keys 'runs_104_jobs')" = 0
check 'the unfiltered list is asked for the newest 30 runs' has "$LOG/curl.keys" 'GET__repos_o_r1_actions_runs?per_page=30'
check 'a repository that is public, foreign, not installed or not listed is never polled' \
  bash -c "! grep -E '_repos_o_(r3|r4|r5|r6)_' '$LOG/curl.keys'"
check 'no job name reaches the snapshot or the journal' bash -c "! grep -q SECRETJOBNAME '$SNAP' && ! grep -q SECRETJOBNAME '$T/err'"
check 'the journal says what is not served' has "$T/err" 'not installed for the App: r4, r5'
check 'and that a repository is not private' has "$T/err" 'not private: r3'

echo 'tokens'
check 'the eligibility token asks for metadata only, no repositories, and ignores GITHUB_REPO' \
  test "$(sed -n 1p "$LOG/curl.body" | jq -S -c .)" = '{"permissions":{"metadata":"read"}}'
check 'the polling token is narrowed to the eligible repositories with read permissions' \
  test "$(sed -n 2p "$LOG/curl.body" | jq -S -c .)" = '{"permissions":{"actions":"read","administration":"read","metadata":"read"},"repositories":["r1","r2"]}'
paste -d' ' "$LOG/curl.keys" "$LOG/curl.stdin" >"$T/pairs"
check 'the installation list is read with the eligibility token' bash -c "grep '^GET__installation' '$T/pairs' | grep -q 'ghs_elig1'"
check 'and nothing else uses it' bash -c "! grep -v '^GET__installation' '$T/pairs' | grep -q ghs_elig1"
check 'all repository requests use the polling token' bash -c "grep '_repos_o_' '$T/pairs' | grep -qv ghs_poll2 && exit 1 || exit 0"
check 'no token reaches the snapshot, the journal or the curl command line' \
  bash -c "! grep -q ghs_ '$SNAP' '$T/err' '$LOG/curl.args'"

echo 'conditional requests'
setup
export DISPATCHER_CYCLES=2
run "$D"
check 'two cycles succeed' rc_is 0
check 'the second cycle gives the same demand from 304 answers' test "$(repos_of)" = "$EXPECTED"
check 'every repository request of the second cycle was conditional' test "$(grep -c . <(grep -v '^$' "$LOG/curl.inm"))" = 12
check 'tokens and eligibility are not renewed inside their lifetime' \
  bash -c "[[ \$(grep -c '^POST' '$LOG/curl.keys') == 2 && \$(grep -c '^GET__installation' '$LOG/curl.keys') == 1 ]]"
setup
export DISPATCHER_CYCLES=2 DISPATCHER_TOKEN_TTL_SEC=0 DISPATCHER_ELIGIBILITY_SEC=0
run "$D"
check 'with zero lifetimes the eligibility is read and the tokens minted again every cycle' \
  bash -c "[[ \$(grep -c '^POST' '$LOG/curl.keys') == 4 && \$(grep -c '^GET__installation' '$LOG/curl.keys') == 2 ]]"
check 'and the demand is still right' test "$(repos_of)" = "$EXPECTED"

echo 'failures'
setup
export DISPATCHER_CYCLES=2 ASSIGN_POLL_SEC=0
resp_n GET /repos/o/r1/actions/runners?per_page=100 2 500
run "$D"
check 'a failed poll reuses the repository last good result' test "$(repos_of)" = "$EXPECTED"
setup
export STUB_SLEEP_REAL=1
export DISPATCHER_CYCLES=2 ASSIGN_POLL_SEC=2 ASSIGN_MAX_AGE_SEC=1
resp_n GET /repos/o/r1/actions/runners?per_page=100 2 500
run "$D"
unset STUB_SLEEP_REAL
check 'an old result is dropped, other repositories stay' test "$(repos_of)" = "$(jq -S -c -n '{r2: {queued: 0, oldest_queued_at: null, idle_runners: 0}}')"
setup
export DISPATCHER_CYCLES=2
resp GET '/repos/o/r2/actions/runs?status=queued&per_page=100' 404 '{"message":"Not Found"}'
run "$D"
check 'a refused repository is dropped, the others are served' test "$(repos_of)" = "$(jq -S -c -n --argjson o "$OLDEST" '{r1: {queued: 3, oldest_queued_at: $o, idle_runners: 2}}')"
check 'it is not polled again until the next eligibility check' test "$(count_keys '_repos_o_r2_actions_runs?status=queued')" = 1
check 'and the journal says so' has "$T/err" 'polling r2 was refused (HTTP 404)'
echo 'a run that the status-filtered lists leave out'
# GitHub answered the run itself and the unfiltered list with status queued while the lists filtered by
# status were empty (2026-12-23): its jobs were never counted.
setup
getj '/repos/o/r1/actions/runs?status=queued&per_page=100' '{"total_count":0,"workflow_runs":[]}'
getj '/repos/o/r1/actions/runs?status=in_progress&per_page=100' '{"total_count":0,"workflow_runs":[]}'
getj '/repos/o/r1/actions/runs?per_page=30' '{"total_count":1,"workflow_runs":[{"id":101,"status":"queued"}]}'
run "$D"
check 'a cycle succeeds' rc_is 0
check 'its queued jobs are counted from the unfiltered list alone' \
  test "$(repos_of | jq -S -c '.r1 | {queued, oldest_queued_at}')" = "$(jq -S -c -n --argjson o "$OLDEST" '{queued: 2, oldest_queued_at: $o}')"
check 'and the other runs are not looked at' test "$(count_keys 'runs_102_jobs')$(count_keys 'runs_103_jobs')$(count_keys 'runs_100_jobs')" = 000
setup
export DISPATCHER_CYCLES=2
resp_n GET '/repos/o/r1/actions/runs?per_page=30' 2 500
run "$D"
check 'a failed unfiltered list reuses the last good result like any failed poll' test "$(repos_of)" = "$EXPECTED"
setup
resp GET '/repos/o/r1/actions/runs?per_page=30' 404 '{"message":"Not Found"}'
run "$D"
check 'a refusal of the unfiltered list drops the repository like any refusal' test "$(repos_of | jq -S -c 'keys')" = '["r2"]'

echo 'a polling token that GitHub refuses'
Q1='/repos/o/r1/actions/runs?status=queued&per_page=100'
Q2='/repos/o/r2/actions/runs?status=queued&per_page=100'
setup
resp_n POST /app/installations/42/access_tokens 3 201 '{"token":"ghs_poll3"}'
resp_n GET "$Q1" 1 401 '{"message":"Bad credentials"}'
run "$D"
check 'a 401 inside the token lifetime does not fail the cycle' rc_is 0
check 'the repository is served in the same cycle, not dropped until the next eligibility check' test "$(repos_of)" = "$EXPECTED"
check 'a new polling token was minted (and no new eligibility token)' \
  bash -c "[[ \$(grep -c '^POST' '$LOG/curl.keys') == 3 && \$(grep -c '^GET__installation' '$LOG/curl.keys') == 1 ]]"
check 'the new token is narrowed like the first one' \
  test "$(sed -n 3p "$LOG/curl.body" | jq -S -c .)" = '{"permissions":{"actions":"read","administration":"read","metadata":"read"},"repositories":["r1","r2"]}'
paste -d' ' "$LOG/curl.keys" "$LOG/curl.stdin" >"$T/pairs"
check 'the request is repeated with the new token' bash -c "grep -F 'GET__repos_o_r1_actions_runs?status=queued' '$T/pairs' | sed -n 2p | grep -q ghs_poll3"
check 'and the other repository is polled with it too' bash -c "grep '_repos_o_r2_' '$T/pairs' | grep -q ghs_poll3 && ! grep '_repos_o_r2_' '$T/pairs' | grep -q ghs_poll2"
check 'the journal says so' has "$T/err" 'the polling token was refused (HTTP 401): minting a new one'
check 'no token reaches the journal' bash -c "! grep -q ghs_ '$T/err'"
setup
resp_n POST /app/installations/42/access_tokens 3 201 '{"token":"ghs_poll3"}'
resp_n GET "$Q1" 1 401 '{"message":"Bad credentials"}'
resp_n GET "$Q2" 1 401 '{"message":"Bad credentials"}'
run "$D"
check 'a second 401 in the same cycle does not mint again: that repository is dropped' \
  bash -c "[[ $rc == 0 && \$(grep -c '^POST' '$LOG/curl.keys') == 3 ]]"
check 'and the journal names it' has "$T/err" 'polling r2 was refused (HTTP 401)'
check 'while the first repository is served' test "$(repos_of | jq -S -c 'keys')" = '["r1"]'
setup
export DISPATCHER_CYCLES=2
resp_n POST /app/installations/42/access_tokens 3 500
resp_n POST /app/installations/42/access_tokens 4 201 '{"token":"ghs_poll4"}'
resp_n GET "$Q1" 1 401 '{"message":"Bad credentials"}'
run "$D"
check 'a transient failure of the new token ends no cycle in an error' rc_is 0
check 'it is retried in the next cycle' bash -c "[[ \$(grep -c '^POST' '$LOG/curl.keys') == 4 ]]"
check 'and the repository is served again' test "$(repos_of)" = "$EXPECTED"
check 'the journal says that the token could not be minted' has "$T/err" 'could not get a polling token; will retry'
setup
resp_n POST /app/installations/42/access_tokens 3 401 '{"message":"Bad credentials"}'
resp_n GET "$Q1" 1 401 '{"message":"Bad credentials"}'
run "$D"
check 'bad credentials when the new token is minted stop it with 78' rc_is 78
setup
resp_n POST /app/installations/42/access_tokens 3 201 '{"token":"ghs_poll3"}'
resp GET "$Q1" 401 '{"message":"Bad credentials"}'
run "$D"
check 'a repository that keeps answering 401 with a new token is dropped, not retried for ever' \
  bash -c "[[ $rc == 0 && \$(grep -c '^POST' '$LOG/curl.keys') == 3 && \$(grep -cF 'GET__repos_o_r1_actions_runs?status=queued' '$LOG/curl.keys') == 2 ]]"
check 'and the others are still served' test "$(repos_of | jq -S -c 'keys')" = '["r2"]'
setup
echo old >"$SNAP"
resp_n POST /app/installations/42/access_tokens 1 500
run "$D"
check 'a transient token failure ends no cycle in an error' rc_is 0
check 'but leaves no snapshot, a stale one is removed at start' test ! -e "$SNAP"
setup
resp_n POST /app/installations/42/access_tokens 1 401 '{"message":"Bad credentials"}'
run "$D"
check 'bad credentials stop the dispatcher with 78' rc_is 78
setup
export FAILURE_BACKOFF_SEC=7
resp_n POST /app/installations/42/access_tokens 1 500
run "$D"
check 'a failed cycle backs off once, not once in app-token.sh and again in the loop' test "$(grep -cx 7 "$LOG/sleep.calls")" = 1
export FAILURE_BACKOFF_SEC=0
setup
resp_n POST /app/installations/42/access_tokens 2 401 '{"message":"Bad credentials"}'
run "$D"
check 'a refused polling token stops it with 78 too' rc_is 78
setup
resp GET '/installation/repositories?per_page=100&page=1' 403 '{"message":"nope"}'
run "$D"
check 'an installation that cannot be read stops it with 78' rc_is 78
setup
resp GET '/installation/repositories?per_page=100&page=1' 500
run "$D"
check 'a transient error listing the installation leaves no snapshot' bash -c "[[ ! -e '$SNAP' ]]"
check 'and no repository is polled' bash -c "! grep -q '_repos_' '$LOG/curl.keys'"

echo 'pagination'
setup
page1=$(jq -c -n '{repositories: [range(100) | {name: "x\(.)", private: true, owner: {login: "o"}}]}')
getj '/installation/repositories?per_page=100&page=1' "$page1"
getj '/installation/repositories?per_page=100&page=2' '{"repositories":[{"name":"r1","private":true,"owner":{"login":"o"}},{"name":"r2","private":true,"owner":{"login":"o"}}]}'
run "$D"
check 'the second page of the installation is read' test "$(count_keys 'installation_repositories?per_page=100&page=2')" = 1
check 'and its repositories are served' test "$(repos_of)" = "$EXPECTED"

echo 'any repository (RUNNER_REPOS=*)'
setup
export RUNNER_REPOS=' * '
d=/repos/o/r6/actions
getj "$d/runs?status=queued&per_page=100" '{"total_count":0,"workflow_runs":[]}'
getj "$d/runs?status=in_progress&per_page=100" '{"total_count":0,"workflow_runs":[]}'
getj "$d/runs?per_page=30" '{"total_count":0,"workflow_runs":[]}'
getj "$d/runners?per_page=100" '{"runners":[]}'
run "$D"
check 'a cycle succeeds' rc_is 0
check 'every private repository of the owner is served, listed or not' \
  test "$(jq -S -c '.repos | keys' "$SNAP")" = '["r1","r2","r6"]'
check 'the counts are those of the explicit list' test "$(jq -S -c '.repos.r1' "$SNAP")" = "$(jq -S -c .r1 <<<"$EXPECTED")"
check 'a public or foreign repository is never polled' bash -c "! grep -E '_repos_o_(r3|r4|r5)_' '$LOG/curl.keys'"
check 'the polling token is narrowed to the private repositories of the installation' \
  test "$(sed -n 2p "$LOG/curl.body" | jq -S -c .repositories)" = '["r1","r2","r6"]'
check 'the journal says that it serves every repository' has "$T/err" 'RUNNER_REPOS=*'
check 'a repository that is not private is still reported' has "$T/err" 'not private: r3'
check '"not installed" is never reported (nothing is named)' bash -c "! grep -q 'not installed for the App' '$T/err'"

echo 'configuration'
for bad in '' ',,' 'a b' 'a/b' '..' 'r1,..' '*,r1' 'r1,*' '**' 'r*'; do
  setup
  export RUNNER_REPOS=$bad
  run "$D"
  check "RUNNER_REPOS='$bad' is refused with 78 before anything is sent" bash -c "[[ $rc == 78 && ! -e '$LOG/curl.keys' ]]"
done
for var in GITHUB_OWNER GITHUB_APP_ID GITHUB_APP_INSTALLATION_ID GITHUB_APP_KEY_FILE RUNNER_LABELS RUNNER_NAME_PREFIX RUNNER_REPOS; do
  setup
  unset "$var"
  run "$D"
  check "a missing $var is refused with 78" bash -c "[[ $rc == 78 && ! -e '$LOG/curl.keys' ]]"
done
for kv in ASSIGN_POLL_SEC=abc ASSIGN_MAX_AGE_SEC=0 ASSIGN_MAX_RUNS=0 RUNNER_IDLE_TIMEOUT_SEC=-1; do
  setup
  export "${kv%%=*}=${kv#*=}"
  run "$D"
  check "$kv is refused with 78" bash -c "[[ $rc == 78 && ! -e '$LOG/curl.keys' ]]"
done

echo 'idle window and limits'
setup
export RUNNER_IDLE_TIMEOUT_SEC=0 ASSIGN_MAX_RUNS=1
run "$D"
check 'with no idle timeout an offline runner only counts for the 60 s of slack' test "$(jq -r '.repos.r1.idle_runners' "$SNAP")" = 2
check 'only the newest runs of each list are looked at (ASSIGN_MAX_RUNS)' test "$(count_keys 'runs_100_jobs')" = 0
check 'the newest active run of the unfiltered list still is' test "$(count_keys 'runs_103_jobs')" = 1
check 'and the journal says so' has "$T/err" 'only the newest 1 are looked at'

echo 'stopping'
setup
export DISPATCHER_CYCLES=0 ASSIGN_POLL_SEC=1 STUB_SLEEP_REAL=1
"$D" 2>"$T/err" &
pid=$!
for _ in $(seq 1 100); do [[ -e $SNAP ]] && break; sleep 0.1; done
check 'a running dispatcher keeps a snapshot' test -e "$SNAP"
kill -TERM "$pid"
rc=0
wait "$pid" || rc=$?
check 'SIGTERM stops it with 143' rc_is 143
check 'and removes the snapshot, so nobody trusts a stale one' test ! -e "$SNAP"

echo
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
((FAIL == 0))
