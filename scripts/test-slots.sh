#!/usr/bin/env bash
# Tests for slots/lib/*.sh. No network and no Docker: `curl` and `docker` are stubs placed first on
# PATH; openssl, jq and bash are real. The only key used is a throwaway RSA key generated here in a
# temp dir and deleted on exit. Run: scripts/test-slots.sh   (also part of scripts/lint.sh all)
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LIB=$ROOT/slots/lib
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

for tool in jq openssl curl; do
  command -v "$tool" >/dev/null || {
    echo "error: $tool not found" >&2
    exit 2
  }
done

STUBS=$T/bin RESP=$T/resp LOG=$T/log RUN=$T/run
mkdir -p "$STUBS" "$RESP" "$LOG" "$RUN"
export PATH="$STUBS:$PATH"
export STUB_RESP=$RESP STUB_LOG=$LOG
export GH_RUNNERS_RUN_DIR=$RUN
export FAILURE_BACKOFF_SEC=0

# --- stubs ------------------------------------------------------------------------------------
cat >"$STUBS/curl" <<'EOF'
#!/usr/bin/env bash
# Records argv and stdin (the Authorization header arrives on stdin), serves canned responses
# from $STUB_RESP/<METHOD>_<path with / as _>.{status,body,headers,fail}.
printf '%s\n' "$*" >>"$STUB_LOG/curl.args"
cat >>"$STUB_LOG/curl.stdin"
method=GET hdr='' url=''
while (($#)); do
  case $1 in
    -X) method=$2; shift ;;
    -D) hdr=$2; shift ;;
    --data-raw) printf '%s\n' "$2" >>"$STUB_LOG/curl.body"; shift ;;
    -*) ;;
    *) url=$1 ;;
  esac
  shift
done
path=${url#https://api.github.com}
key="${method}_${path//\//_}"
echo "$key" >>"$STUB_LOG/curl.keys"
# The n-th request for the same key prefers $key.<n>.{status,body,headers} (see resp_n in the tests).
n=$(($(cat "$STUB_LOG/n.$key" 2>/dev/null || echo 0) + 1))
echo "$n" >"$STUB_LOG/n.$key"
pick() { if [[ -f $STUB_RESP/$key.$n.$1 ]]; then echo "$STUB_RESP/$key.$n.$1"; else echo "$STUB_RESP/$key.$1"; fi; }
[[ ! -f $STUB_RESP/$key.fail ]] || exit 7
[[ -z $hdr ]] || { [[ -f $(pick headers) ]] && cp "$(pick headers)" "$hdr" || : >"$hdr"; }
body=''
[[ ! -f $(pick body) ]] || body=$(<"$(pick body)")
status=599
[[ ! -f $(pick status) ]] || status=$(<"$(pick status)")
printf '%s\n%s' "$body" "$status"
EOF
cat >"$STUBS/docker" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_LOG/docker.calls"
case ${1:-} in
  inspect) [[ -f $STUB_LOG/container-created ]] ;;
  image)
    # image inspect: prints the label value $STUB_IMAGE_LABEL; with STUB_PULL_NEEDED=1 the image is
    # only "local" after a pull, and STUB_PULL_FAILS=1 makes the pull fail.
    [[ ${2:-} == inspect ]] || exit 0
    if [[ ${STUB_PULL_NEEDED:-0} == 1 && ! -f $STUB_LOG/image-pulled ]]; then exit 1; fi
    printf '%s\n' "${STUB_IMAGE_LABEL:-}"
    ;;
  pull)
    [[ ${STUB_PULL_FAILS:-0} != 1 ]] || exit 1
    touch "$STUB_LOG/image-pulled"
    ;;
  run)
    printf '%s\n' "$@" >"$STUB_LOG/docker.run.argv"
    env >"$STUB_LOG/docker.run.env"
    while (($#)); do
      if [[ $1 == --env-file ]]; then
        cp "$2" "$STUB_LOG/docker.run.envfile"
        stat -c %a "$2" >"$STUB_LOG/docker.run.envfile.mode"
      fi
      shift
    done
    touch "$STUB_LOG/container-created"
    exit "${DOCKER_RUN_RC:-0}"
    ;;
  *) exit 0 ;;
esac
EOF
cat >"$STUBS/nsenter" <<'EOF'
#!/usr/bin/env bash
# Stands for the probe inside the runners namespace: records argv, succeeds unless NSENTER_RC says otherwise.
printf '%s\n' "$*" >>"$STUB_LOG/nsenter.calls"
exit "${NSENTER_RC:-0}"
EOF
cat >"$STUBS/gh" <<'EOF'
#!/usr/bin/env bash
# Stands for the gh CLI: only `gh auth token` is used, and it answers with a fake credential.
[[ ${1:-} == auth && ${2:-} == token ]] || exit 1
[[ ${GH_STUB_LOGGED_OUT:-0} != 1 ]] || exit 1
echo ghp_fakeusertoken
EOF
chmod +x "$STUBS/curl" "$STUBS/docker" "$STUBS/nsenter" "$STUBS/gh"

openssl genrsa -out "$T/app.pem" 2048 2>/dev/null
chmod 600 "$T/app.pem"
openssl rsa -in "$T/app.pem" -pubout -out "$T/app.pub" 2>/dev/null

# --- harness ----------------------------------------------------------------------------------
PASS=0 FAIL=0 rc=0 out='' err=''
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
check() { # check DESCRIPTION CONDITION...   (CONDITION is a command)
  local desc=$1
  shift
  if "$@"; then pass "$desc"; else fail "$desc"; fi
}
has() { grep -qF -- "$2" "$1"; }          # has FILE TEXT
lacks() { ! grep -qF -- "$2" "$1" 2>/dev/null; }
rc_is() { [[ $rc == "$1" ]]; }

# run CMD...: captures rc/out/err without tripping set -e.
run() {
  rc=0
  out=$("$@" 2>"$T/err") || rc=$?
  err=$(<"$T/err")
}
# resp METHOD PATH STATUS [BODY] [HEADERS]
resp() {
  local key="${1}_${2//\//_}"
  rm -f "$RESP/$key".*
  printf '%s' "$3" >"$RESP/$key.status"
  printf '%s' "${4:-}" >"$RESP/$key.body"
  [[ -z ${5:-} ]] || printf '%s\r\n' "$5" >"$RESP/$key.headers"
}
# resp_n METHOD PATH N STATUS [BODY] [HEADERS]: the answer to the N-th request for that key only
resp_n() {
  local key="${1}_${2//\//_}"
  printf '%s' "$4" >"$RESP/$key.$3.status"
  printf '%s' "${5:-}" >"$RESP/$key.$3.body"
  [[ -z ${6:-} ]] || printf '%s\r\n' "$6" >"$RESP/$key.$3.headers"
}
reset() {
  rm -rf "$RESP" "$LOG" "$RUN"
  mkdir -p "$RESP" "$LOG" "$RUN"
  chmod 700 "$RUN"
}
# Normal environment of a slot, as systemd would provide it.
set_env() {
  export GITHUB_OWNER=o GITHUB_REPO=r GITHUB_APP_ID=12345 GITHUB_APP_INSTALLATION_ID=42
  export GITHUB_APP_KEY_FILE=$T/app.pem RUNNER_LABELS=self-hosted,linux,x64,wsl-ubuntu-26.04
  export RUNNER_NAME_PREFIX=wsl SLOT_CPUS=4 SLOT_MEMORY=5g
  RUNNER_IMAGE=ghcr.io/o/runner-ubuntu-26.04:2026.12.15@sha256:$(printf "%064d" 1)
  export RUNNER_IMAGE
  unset RUNNER_GROUP_ID DOCKER_RUN_RC
}
happy_api() {
  resp POST /app/installations/42/access_tokens 201 '{"token":"ghs_testtoken123"}'
  resp GET /repos/o/r 200 '{"private":true}'
  resp POST /repos/o/r/actions/runners/generate-jitconfig 201 '{"runner":{"id":7},"encoded_jit_config":"SECRETJITVALUE"}'
  resp DELETE /repos/o/r/actions/runners/7 204
}
SECRET1=ghs_testtoken123 SECRET2=SECRETJITVALUE
no_secrets_in() { # no_secrets_in FILE...   (a missing file counts as a failure: the setup is broken)
  local f
  for f in "$@"; do
    [[ -e $f ]] || return 1
    if grep -qF "$SECRET1" "$f" || grep -qF "$SECRET2" "$f"; then return 1; fi
  done
}

# --- app-token.sh -----------------------------------------------------------------------------
echo 'app-token.sh'
reset; set_env; happy_api
run "$LIB/app-token.sh"
check 'prints the installation token and nothing else' test "$out" = ghs_testtoken123
check 'narrows the token to the slot repository' has "$LOG/curl.body" '{"repositories":["r"]}'
check 'credentials never appear on the curl command line' lacks "$LOG/curl.args" 'Bearer'
jwt=$(sed -n 's/^Authorization: Bearer //p' "$LOG/curl.stdin" | head -1)
check 'the JWT goes to curl on stdin' test -n "$jwt"
IFS=. read -r jh jp js <<<"$jwt"
b64d() { local p=${1//-/+}; p=${p//_//}; while ((${#p} % 4)); do p+='='; done; printf '%s' "$p" | openssl base64 -d -A; }
payload=$(b64d "$jp")
check 'JWT header is RS256' test "$(b64d "$jh" | jq -r '.alg + " " + .typ')" = 'RS256 JWT'
check 'JWT issuer is the App ID' test "$(jq -r .iss <<<"$payload")" = 12345
check 'JWT lifetime is at most 10 minutes, iat backdated' \
  test "$(jq -r '(.exp - .iat) <= 600 and (.iat < now)' <<<"$payload")" = true
b64d "$js" >"$T/sig.bin"
check 'JWT signature verifies with the public key' \
  bash -c "printf '%s' '$jh.$jp' | openssl dgst -sha256 -verify '$T/app.pub' -signature '$T/sig.bin' >/dev/null"

reset; set_env; happy_api; resp POST /app/installations/42/access_tokens 401 '{"message":"Bad credentials"}'
run "$LIB/app-token.sh"
check '401 is a configuration error (78)' rc_is 78
check 'the error names the HTTP status' has <(printf '%s' "$err") 'HTTP 401'

reset; set_env; resp POST /app/installations/42/access_tokens 500
run "$LIB/app-token.sh"
check '500 is transient (1)' rc_is 1
reset; set_env; resp POST /app/installations/42/access_tokens 429 '' 'retry-after: 0'
run "$LIB/app-token.sh"
check '429 is transient (1)' rc_is 1
reset; set_env; resp POST /app/installations/42/access_tokens 403 '{"message":"Resource not accessible"}'
run "$LIB/app-token.sh"
check 'plain 403 is a configuration error (78)' rc_is 78
reset; set_env; resp POST /app/installations/42/access_tokens 403 '{}' 'x-ratelimit-remaining: 0'
run "$LIB/app-token.sh"
check '403 with an exhausted rate limit is transient (1)' rc_is 1
reset; set_env; touch "$RESP/POST__app_installations_42_access_tokens.fail"
run "$LIB/app-token.sh"
check 'a network failure is transient (1)' rc_is 1

reset; set_env; happy_api; cp "$T/app.pem" "$T/loose.pem"; chmod 644 "$T/loose.pem"
GITHUB_APP_KEY_FILE=$T/loose.pem run "$LIB/app-token.sh"
check 'a key file readable by others is refused (78)' rc_is 78
check 'and nothing was sent to GitHub' test ! -e "$LOG/curl.keys"
reset; set_env; unset GITHUB_APP_ID
run "$LIB/app-token.sh"
check 'a missing setting is refused (78)' rc_is 78

reset; set_env; happy_api; TOKEN_PERMISSIONS=actions:read,administration:read run "$LIB/app-token.sh"
check 'TOKEN_PERMISSIONS narrows the token to those permissions' \
  test "$(jq -cS . "$LOG/curl.body")" = '{"permissions":{"actions":"read","administration":"read"},"repositories":["r"]}'
reset; set_env; happy_api; unset GITHUB_REPO; TOKEN_PERMISSIONS=metadata:read run "$LIB/app-token.sh"
check 'permissions alone leave the repository list out' \
  test "$(jq -cS . "$LOG/curl.body")" = '{"permissions":{"metadata":"read"}}'
reset; set_env; happy_api; unset GITHUB_REPO
run "$LIB/app-token.sh"
check 'no repository and no permissions: the request has no body' test ! -e "$LOG/curl.body"
reset; set_env; happy_api; TOKEN_REPOSITORIES=a,b-c,d.e TOKEN_PERMISSIONS=metadata:read run "$LIB/app-token.sh"
check 'TOKEN_REPOSITORIES narrows the token to several repositories and wins over GITHUB_REPO' \
  test "$(jq -cS . "$LOG/curl.body")" = '{"permissions":{"metadata":"read"},"repositories":["a","b-c","d.e"]}'
for bad in 'a,,b' ',a' 'a,' 'a b' 'a/b' '..' 'a,..'; do
  reset; set_env; happy_api; TOKEN_REPOSITORIES=$bad run "$LIB/app-token.sh"
  check "TOKEN_REPOSITORIES '$bad' is refused (78) before anything is sent" bash -c "[[ $rc == 78 && ! -e '$LOG/curl.keys' ]]"
done
for bad in 'actions' 'actions:admin' 'Actions:read' 'actions:read,' 'actions:read;x:read'; do
  reset; set_env; happy_api; TOKEN_PERMISSIONS=$bad run "$LIB/app-token.sh"
  check "TOKEN_PERMISSIONS '$bad' is refused (78) before anything is sent" bash -c "[[ $rc == 78 && ! -e '$LOG/curl.keys' ]]"
done

# --- common.sh: conditional requests ----------------------------------------------------------
echo 'common.sh (conditional requests)'
cond() { # cond PATH: one api call with the caller's API_IF_NONE_MATCH; prints the result variables
  bash -c '. "$1"; API_AUTH=tok; api GET "$2"; printf "%s|%s|%s|%s|%s\n" "$HTTP_STATUS" "$API_CLASS" "$HTTP_ETAG" "$HTTP_RATE_REMAINING" "$HTTP_BODY"' _ "$LIB/common.sh" "$1"
}
reset; resp GET /x 200 'payload' 'etag: "abc123"'
API_IF_NONE_MATCH='' run cond /x
check 'an ETag header is returned in HTTP_ETAG' test "$out" = '200|ok|"abc123"||payload'
check 'without API_IF_NONE_MATCH no conditional header is sent' lacks "$LOG/curl.args" 'If-None-Match'
reset; resp GET /x 200 'p' 'ETag: W/"weak-1"'
API_IF_NONE_MATCH='' run cond /x
check 'a weak ETag and a mixed-case header name are read too' test "$out" = '200|ok|W/"weak-1"||p'
reset; resp GET /x 304 '' 'etag: "abc123"'
API_IF_NONE_MATCH='"abc123"' run cond /x
check 'the ETag goes out as If-None-Match' has "$LOG/curl.args" 'If-None-Match: "abc123"'
check 'a 304 is class notmodified with an empty body' test "$out" = '304|notmodified|"abc123"||'
reset; resp GET /x 200 'p' 'x-ratelimit-remaining: 4999'
API_IF_NONE_MATCH='' run cond /x
check 'the remaining rate limit is read from the headers' test "$out" = '200|ok||4999|p'
for bad in 'abc' '"a b"' '"a"'$'\n''X-Evil: 1' '"a" X' '""'; do
  reset; resp GET /x 200 'p'
  API_IF_NONE_MATCH=$bad run cond /x
  check "a value that is not an ETag is not sent: $(printf '%q' "$bad")" lacks "$LOG/curl.args" 'If-None-Match'
done
reset; resp GET /x 304 ''
run bash -c '. "$1"; API_AUTH=tok; api GET /x; api_expect "context" 200' _ "$LIB/common.sh"
check 'api_expect treats an unexpected 304 as a configuration error (78)' rc_is 78

# --- probe-queue.sh ---------------------------------------------------------------------------
echo 'probe-queue.sh'
PROBE=$ROOT/scripts/probe-queue.sh
RUNS_Q='/repos/o/r/actions/runs?status=queued&per_page=100'
RUNS_P='/repos/o/r/actions/runs?status=in_progress&per_page=100'
# The probe asks for the queued list 7 times: once for the runs, then three pairs of (plain,
# conditional). q_pairs C_STATUS C_ETAG P1 C1 P2 C2 P3 C3 sets the answers of the pairs: the plain
# request answers 200 with ETag "e1" and remaining Pn; the conditional one answers C_STATUS (with ETag
# C_ETAG when it is a 200, and remaining Cn).
q_pairs() {
  local cs=$1 ce=$2 n=2 pair p c body='{"total_count":1,"workflow_runs":[{"id":101}]}'
  shift 2
  for pair in "$1 $2" "$3 $4" "$5 $6"; do
    read -r p c <<<"$pair"
    resp_n GET "$RUNS_Q" "$n" 200 "$body" $'etag: "e1"\r\nx-ratelimit-remaining: '"$p"
    n=$((n + 1))
    if [[ $cs == 304 ]]; then
      resp_n GET "$RUNS_Q" "$n" 304 '' $'etag: "e1"\r\nx-ratelimit-remaining: '"$c"
    else
      resp_n GET "$RUNS_Q" "$n" "$cs" "$body" "etag: $ce"$'\r\nx-ratelimit-remaining: '"$c"
    fi
    n=$((n + 1))
  done
}
probe_api() {
  resp GET /repos/o/r 200 '{"private":true}'
  resp_n GET "$RUNS_Q" 1 200 '{"total_count":1,"workflow_runs":[{"id":101}]}' $'etag: "e1"\r\nx-ratelimit-remaining: 100'
  q_pairs 304 '' 99 99 98 98 97 97
  resp GET "$RUNS_P" 200 '{"total_count":1,"workflow_runs":[{"id":102}]}' 'x-ratelimit-remaining: 100'
  resp GET /repos/o/r/actions/runs/101/jobs?per_page=100 200 \
    '{"jobs":[{"status":"in_progress","runner_id":55,"runner_name":"wsl-3-1","labels":["self-hosted","wsl-ubuntu-26.04"]},
     {"status":"queued","runner_id":null,"name":"SECRETJOBNAME","labels":["self-hosted","wsl-ubuntu-26.04"]}]}'
  resp GET /repos/o/r/actions/runs/102/jobs?per_page=100 200 \
    '{"jobs":[{"status":"in_progress","runner_id":3,"labels":["ubuntu-latest"]},
              {"status":"queued","runner_id":null,"labels":["self-hosted","probe-queue"]},
              {"status":"queued","runner_id":0,"runner_name":"","labels":["self-hosted","probe-queue"]},
              {"status":"queued","runner_id":9,"labels":["Self-Hosted","wsl-ubuntu-26.04"]}]}'
  resp GET /repos/o/r/actions/runners?per_page=100 200 \
    '{"runners":[{"name":"wsl-1-1766000000","status":"online","busy":false},
                 {"name":"wsl-2-1766000001","status":"offline","busy":false},
                 {"name":"other-runner","status":"online","busy":true}]}'
}
probe_env() {
  set_env
  export PROBE_REPORT_DIR=$T/rep RUNNER_LABELS=self-hosted,linux,x64,wsl-ubuntu-26.04
  rm -rf "$T/rep" && mkdir -p "$T/rep"
}
reset; probe_env; probe_api
run "$PROBE" o/r
check 'the probe runs through (0)' rc_is 0
check 'it uses the gh credential, sent to curl on stdin only' bash -c "grep -qF ghp_fakeusertoken '$LOG/curl.stdin' && ! grep -qF ghp_fakeusertoken '$LOG/curl.args'"
check 'it sends the ETag back as If-None-Match' has "$LOG/curl.args" 'If-None-Match: "e1"'
check 'queued jobs in in_progress runs are counted and reported as confirmed' has <(printf '%s' "$out") 'queued jobs inside in_progress runs: 3  -> CONFIRMED'
check 'queued jobs are counted, with the ones matching our labels (case-insensitive)' has <(printf '%s' "$out") 'queued jobs: 4, of which 2 match our labels'
check 'the runner_id of queued jobs is counted by kind (null, 0, a real id)' has <(printf '%s' "$out") 'runner_id of queued jobs: null on 2, 0 on 1, a real id on 1'
check '0 is explained as no runner yet' has <(printf '%s' "$out") '0 (with an empty runner_name) is what GitHub returns for a job that has no runner yet'
check 'a queued job with a real runner id is called out' has <(printf '%s' "$out") 'a queued job with a real runner id: the dispatcher must not count it'
check 'a run listed as queued with a job in progress is reported' has <(printf '%s' "$out") 'runs listed as queued that already have a job in progress: 1 job(s)'
check 'the statuses seen are listed' has <(printf '%s' "$out") 'job statuses seen: in_progress, queued'
check 'a job group line shows run status, job status and label set' has <(printf '%s' "$out") 'run=in_progress job=queued assigned=false matches_ours=false labels=[self-hosted,probe-queue] x2'
check 'the 304 that cost nothing is confirmed' has <(printf '%s' "$out") 'a 304 did not use up the rate limit, a plain request did: CONFIRMED'
check 'only our runners are counted, by status and busy' bash -c "grep -qF 'online busy=false x1' <<<\"\$1\" && grep -qF 'offline busy=false x1' <<<\"\$1\" && ! grep -qF 'other-runner' <<<\"\$1\"" _ "$out"
check 'job names are not printed' lacks <(printf '%s' "$out") SECRETJOBNAME
check 'no token reaches the output or the report' bash -c "! grep -rqF ghp_fakeusertoken '$T/rep' && ! grep -qF ghp_fakeusertoken <<<\"\$1\"" _ "$out"
check 'the report file is private' bash -c "[[ \$(stat -c %a '$T/rep'/probe-queue-*.txt) == 600 ]]"

check 'each attempt is listed with what it saw' has <(printf '%s' "$out") 'attempt 2: plain remaining 98; with If-None-Match HTTP 304, remaining 98: 304, remaining unchanged'

reset; probe_env; probe_api; q_pairs 200 '"e1"' 99 98 97 96 95 94
run "$PROBE" o/r
check 'a 200 with an unchanged ETag means the conditional header is ignored' has <(printf '%s' "$out") 'HTTP 200 although the ETag had not changed'

reset; probe_env; probe_api; q_pairs 200 '"e2"' 99 98 97 96 95 94
run "$PROBE" o/r
check 'a 200 with a new ETag every time is NOT DECIDED, not a failure' has <(printf '%s' "$out") 'ETag changed every time: the run list kept changing under the probe, so this is NOT DECIDED'
check 'and the attempts say the list changed in between' has <(printf '%s' "$out") '200, the ETag changed (the list changed in between)'

reset; probe_env; probe_api; q_pairs 304 '' 99 98 97 96 95 94
run "$PROBE" o/r
check 'a 304 that costs a request is reported as such' has <(printf '%s' "$out") 'a 304 DID use up the rate limit'

reset; probe_env; probe_api; q_pairs 304 '' 99 99 99 99 99 99
run "$PROBE" o/r
check 'a free-looking 304 without a decreasing control is not called confirmed' lacks <(printf '%s' "$out") 'a plain request did: CONFIRMED'
check 'but is called probably free' has <(printf '%s' "$out") 'probably free, run it again'

reset; probe_env; probe_api
run "$PROBE" o/r
check 'without --wait the in-progress list is asked for once' test "$(grep -c 'status=in_progress' "$LOG/curl.keys")" = 1

reset; probe_env; probe_api
resp_n GET "$RUNS_P" 1 200 '{"total_count":0,"workflow_runs":[]}'
resp_n GET "$RUNS_P" 2 200 '{"total_count":1,"workflow_runs":[{"id":102}]}'
PROBE_POLL_SEC=0 run "$PROBE" --wait=3 o/r
check '--wait goes on once an in_progress run exists' has <(printf '%s' "$out") 'found one'
check 'and stopped asking then: two waiting requests plus the normal one' test "$(grep -c 'status=in_progress' "$LOG/curl.keys")" = 3

reset; probe_env; probe_api
resp GET "$RUNS_P" 200 '{"total_count":0,"workflow_runs":[]}'
PROBE_POLL_SEC=0 run "$PROBE" --wait=3 o/r
check '--wait gives up after the time and the probe goes on (0)' rc_is 0
check 'and says what to look at' has <(printf '%s' "$out") 'none appeared: does a runner take the "running" job of the probe workflow?'
check 'after three attempts plus the normal request' test "$(grep -c 'status=in_progress' "$LOG/curl.keys")" = 4
reset; probe_env; probe_api
run "$PROBE" --wait=abc o/r
check 'a --wait value that is not a number is a usage error (2)' rc_is 2

reset; probe_env; probe_api
resp GET "$RUNS_Q" 200 '{"total_count":0,"workflow_runs":[]}'
resp GET "$RUNS_P" 200 '{"total_count":0,"workflow_runs":[]}'
run "$PROBE" o/r
check 'with nothing queued the report says the questions are not answered' has <(printf '%s' "$out") 'NOT ANSWERED'
check 'and tells what to do' has <(printf '%s' "$out") 'dispatch the probe-queue workflow'

reset; probe_env; probe_api
resp GET /repos/o/r/actions/runs/101/jobs?per_page=100 200 '{"jobs":[]}'
resp GET /repos/o/r/actions/runs/102/jobs?per_page=100 200 '{"jobs":[{"status":"queued","runner_id":null,"labels":["self-hosted","wsl-ubuntu-26.04"]}]}'
PROBE_MAX_RUNS=1 run "$PROBE" o/r
check 'PROBE_MAX_RUNS limits the runs looked at' bash -c "grep -qF '1 newest non-completed' <<<\"\$1\" && ! grep -qF 'actions/runs/102' '$LOG/curl.keys'" _ "$out"

reset; probe_env; probe_api
GH_STUB_LOGGED_OUT=1 run "$PROBE" o/r
check 'a gh that is not logged in is a configuration error (78)' rc_is 78
reset; probe_env; probe_api
run "$PROBE" not-a-repo
check 'a bad repository argument is a usage error (2)' rc_is 2
check 'and nothing is sent' test ! -e "$LOG/curl.keys"
reset; probe_env; probe_api
run "$PROBE" --app o/r
check 'without a readable runners.env, --app is refused (78)' rc_is 78

reset; probe_env; probe_api; happy_api
printf 'GITHUB_APP_ID=12345\nGITHUB_APP_INSTALLATION_ID=42\nGITHUB_APP_KEY_FILE=%s\nRUNNER_LABELS=self-hosted,linux,x64,wsl-ubuntu-26.04\nRUNNER_NAME_PREFIX=wsl\n' "$T/app.pem" >"$T/probe.env"
unset GITHUB_APP_ID GITHUB_APP_INSTALLATION_ID GITHUB_APP_KEY_FILE
RUNNERS_ENV=$T/probe.env run "$PROBE" --app o/r
check '--app works with the installation token' rc_is 0
check 'its token is limited to read access for actions, administration and metadata, and to the repository' \
  test "$(jq -cS . "$LOG/curl.body")" = '{"permissions":{"actions":"read","administration":"read","metadata":"read"},"repositories":["r"]}'
check '--app does not use the gh credential' lacks "$LOG/curl.stdin" ghp_fakeusertoken
check '--app reports that the App token worked' has <(printf '%s' "$out") 'App token: Actions read and Administration read worked'

reset; probe_env; probe_api; happy_api
resp POST /app/installations/42/access_tokens 422 '{"message":"The permissions requested are not granted to this installation."}'
RUNNERS_ENV=$T/probe.env run "$PROBE" --app o/r
check 'a 422 at the token request (permission not accepted yet) stops the probe (78)' rc_is 78
check 'the message from GitHub is shown' has <(printf '%s' "$err") 'not granted to this installation'
check 'and so is a hint about Actions: read and where to read more' bash -c "grep -qF 'needs Actions: read' <<<\"\$1\" && grep -qF 'Adding Actions read' <<<\"\$1\"" _ "$err"
check 'nothing was asked of the repository API' lacks "$LOG/curl.keys" 'GET__repos_o_r'

reset; probe_env; probe_api; happy_api
resp GET "$RUNS_Q" 403 '{"message":"Resource not accessible by integration"}'
RUNNERS_ENV=$T/probe.env run "$PROBE" --app o/r
check 'a 403 on the run list names the missing Actions permission (78)' bash -c "[[ $rc == 78 ]] && grep -qF 'Actions: read' <<<\"\$1\"" _ "$out"

# --- repo-guard.sh ----------------------------------------------------------------------------
echo 'repo-guard.sh'
guard() { printf '%s' ghs_testtoken123 | "$LIB/repo-guard.sh"; }
reset; set_env; resp GET /repos/o/r 200 '{"private":true}'
run guard
check 'a private repository passes' rc_is 0
reset; set_env; resp GET /repos/o/r 200 '{"private":false}'
run guard
check 'a public repository is refused (78)' rc_is 78
check 'with a message that says why' has <(printf '%s' "$err") 'is not private'
reset; set_env; resp GET /repos/o/r 404 '{"message":"Not Found"}'
run guard
check 'a repository the App cannot see is refused (78)' rc_is 78
reset; set_env; resp GET /repos/o/r 301 '{}'
run guard
check 'a moved repository is refused (78)' rc_is 78
reset; set_env; resp GET /repos/o/r 503
run guard
check 'a server error is transient (1), not a refusal' rc_is 1
reset; set_env; resp GET /repos/o/r 200 '{}'
run guard
check 'a response without private=true is refused (78)' rc_is 78
reset; set_env; GITHUB_REPO='../x' run guard
check 'a path-like repository name is refused (78)' rc_is 78
check 'before any request' test ! -e "$LOG/curl.keys"
reset; set_env
run bash -c "'$LIB/repo-guard.sh' </dev/null"
check 'no token on stdin is refused (78)' rc_is 78

# --- jitconfig.sh -----------------------------------------------------------------------------
echo 'jitconfig.sh'
reset; set_env; happy_api; export RUNNER_NAME=wsl-1-1000
run bash -c "printf ghs_testtoken123 | '$LIB/jitconfig.sh' '$RUN/e.jit' '$RUN/e.id'"
check 'succeeds' rc_is 0
check 'env file is JITCONFIG=<value>' test "$(<"$RUN/e.jit")" = JITCONFIG=SECRETJITVALUE
check 'env file is mode 0600' test "$(stat -c %a "$RUN/e.jit")" = 600
check 'id file records repository and runner id' test "$(<"$RUN/e.id")" = 'o/r 7'
check 'id file is mode 0600' test "$(stat -c %a "$RUN/e.id")" = 600
check 'request body has name, labels, group and work folder' \
  test "$(jq -c '[.name, .runner_group_id, .labels, .work_folder]' "$LOG/curl.body")" \
  = '["wsl-1-1000",1,["self-hosted","linux","x64","wsl-ubuntu-26.04"],"_work"]'
check 'nothing secret on stdout or stderr' bash -c "! grep -q SECRETJITVALUE <<<'$out$err'"
reset; set_env; happy_api; resp POST /repos/o/r/actions/runners/generate-jitconfig 409 '{"message":"Already exists"}'
run bash -c "printf ghs_testtoken123 | '$LIB/jitconfig.sh' '$RUN/e.jit' '$RUN/e.id'"
check 'a 409 is a configuration error (78)' rc_is 78
check 'and leaves no files behind' test ! -e "$RUN/e.jit" -a ! -e "$RUN/e.id"
unset RUNNER_NAME

# --- slot-run.sh ------------------------------------------------------------------------------
echo 'slot-run.sh'
settle() { local _; for _ in $(seq 1 50); do [[ ! -e $RUN/slot-1.jit ]] && return 0; sleep 0.1; done; return 1; }
reset; set_env; happy_api
run "$LIB/slot-run.sh" 1
check 'runs to docker run and returns its exit code' rc_is 0
argv=$LOG/docker.run.argv
for want in --rm --privileged '--name' gh-runner-1 '--cpus' 4 '--memory' 5g '--env-file' '-v' /var/lib/docker "$RUNNER_IMAGE"; do
  check "docker run argument: $want" has "$argv" "$want"
done
check 'the env file held the JIT config at start' test "$(<"$LOG/docker.run.envfile")" = JITCONFIG=SECRETJITVALUE
check 'and was mode 0600' test "$(<"$LOG/docker.run.envfile.mode")" = 600
check 'the env file is deleted once the container exists' settle
check 'the id file for cleanup is written' test "$(<"$RUN/slot-1.id")" = 'o/r 7'
check 'no secret in docker argv or environment' no_secrets_in "$argv" "$LOG/docker.run.env"
check 'the runner name is prefix-slot-epoch' grep -q '"name":"wsl-1-[0-9]*"' "$LOG/curl.body"
check 'a leftover container is removed first' has "$LOG/docker.calls" 'rm -f gh-runner-1'
check 'order: token, guard, JIT' test "$(tr '\n' ' ' <"$LOG/curl.keys")" \
  = 'POST__app_installations_42_access_tokens GET__repos_o_r POST__repos_o_r_actions_runners_generate-jitconfig '

reset; set_env; happy_api; DOCKER_RUN_RC=3 run "$LIB/slot-run.sh" 1
check 'the container exit code becomes the slot exit code' rc_is 3

reset; set_env; happy_api; resp GET /repos/o/r 200 '{"private":false}'
run "$LIB/slot-run.sh" 2
check 'a public repository stops the slot (78)' rc_is 78
registers_nothing() { ! grep -qs generate-jitconfig "$LOG/curl.keys"; }
check 'registers nothing' registers_nothing
check 'and never starts a container' lacks "$LOG/docker.calls" 'run '
check 'and leaves no JIT files' test ! -e "$RUN/slot-2.jit" -a ! -e "$RUN/slot-2.id"

reset; set_env; happy_api; RUNNER_IMAGE=ghcr.io/o/runner-ubuntu-26.04:2026.12.15 run "$LIB/slot-run.sh" 1
check 'an image without a digest is refused (78)' rc_is 78
check 'before any request' test ! -e "$LOG/curl.keys"
reset; set_env; happy_api; run "$LIB/slot-run.sh" 'x/../y'
check 'a non-numeric slot is refused (78)' rc_is 78
reset; set_env; happy_api; resp POST /app/installations/42/access_tokens 502
run "$LIB/slot-run.sh" 1
check 'an API outage exits 1 so systemd backs off' rc_is 1
check 'and starts no container' lacks "$LOG/docker.calls" 'run '


# --- slot-run.sh: caching proxy (Phase 7) -----------------------------------------------------
echo 'slot-run.sh, proxy wiring'
hasline() { grep -qxF -- "$2" "$1"; }       # hasline FILE LINE
lacksline() { ! grep -qxF -- "$2" "$1" 2>/dev/null; }
TRUST=$T/proxy-ca/trust
mkdir -p "$TRUST"
printf 'x\n' >"$TRUST/aaaaaaaaaaaa.crt"
proxy_env() { # a host with the proxy switched on, the image labelled, a trust certificate present
  set_env; happy_api
  export PROXY_ENABLED=true PROXY_ADDR=172.31.0.1:3128 PROXY_CA_BASE=$T/proxy-ca
  export PROXY_NO_PROXY=github.com,.github.com,ghcr.io RUNNERS_NETNS=/run/netns/test STUB_IMAGE_LABEL=1
  unset NSENTER_RC STUB_PULL_NEEDED STUB_PULL_FAILS
}
proxy_clear() {
  unset PROXY_ENABLED PROXY_ADDR PROXY_CA_BASE PROXY_NO_PROXY RUNNERS_NETNS STUB_IMAGE_LABEL \
    NSENTER_RC STUB_PULL_NEEDED STUB_PULL_FAILS
}
no_proxy_args() { lacks "$argv" HTTPS_PROXY && lacks "$argv" proxy-trust && lacks "$argv" /run/proxy-trust && lacks "$argv" SSL_CERT_FILE; }
degraded_ok() { # the job still starts, with no proxy arguments and a warning naming the reason
  rc_is 0 && no_proxy_args && has "$argv" "$RUNNER_IMAGE" && grep -q 'caching proxy not used' <<<"$err" && grep -qF -- "$1" <<<"$err"
}

reset; set_env; happy_api; proxy_clear
run "$LIB/slot-run.sh" 1
check 'proxy off by default: no proxy arguments' no_proxy_args
check 'proxy off by default: no probe, no image inspection, no warning' bash -c "test ! -e '$LOG/nsenter.calls' && ! grep -q 'image inspect' '$LOG/docker.calls' && ! grep -q 'proxy' <<<\"\$2\"" _ "$err"
for v in false yes TRUE 1; do
  reset; proxy_env; PROXY_ENABLED=$v run "$LIB/slot-run.sh" 1
  check "PROXY_ENABLED=$v is not proxied mode" no_proxy_args
done

reset; proxy_env
run "$LIB/slot-run.sh" 1
check 'proxied mode: the job starts' rc_is 0
check 'the trust directory is mounted read-only' hasline "$argv" "$TRUST:/run/proxy-trust:ro"
for want in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy; do
  check "$want points at the proxy" hasline "$argv" "$want=http://172.31.0.1:3128"
done
check 'NO_PROXY comes from PROXY_NO_PROXY' hasline "$argv" 'NO_PROXY=github.com,.github.com,ghcr.io'
check 'no_proxy too' hasline "$argv" 'no_proxy=github.com,.github.com,ghcr.io'
for want in SSL_CERT_FILE REQUESTS_CA_BUNDLE PIP_CERT CARGO_HTTP_CAINFO; do
  check "$want is the system bundle" hasline "$argv" "$want=/etc/ssl/certs/ca-certificates.crt"
done
check 'NODE_EXTRA_CA_CERTS is the bundle of the mounted certificates' hasline "$argv" 'NODE_EXTRA_CA_CERTS=/etc/ssl/gh-runners-proxy-ca.pem'
check 'the image is still the last argument' test "$(tail -n 1 "$argv")" = "$RUNNER_IMAGE"
check 'the probe runs in the runners namespace' has "$LOG/nsenter.calls" '--net=/run/netns/test'
check 'and connects to the proxy host and port' has "$LOG/nsenter.calls" '172.31.0.1 3128'
check 'the image label was read' has "$LOG/docker.calls" 'gh-runners.proxy-trust'
check 'the journal says the proxy is in use' grep -q 'caching proxy in use at 172.31.0.1:3128' <<<"$err"
check 'proxy settings are arguments, not part of the slot environment' lacks "$LOG/docker.run.env" 'HTTPS_PROXY'
check 'nothing secret in the arguments' no_secrets_in "$argv"
check 'privileged DinD flags are unchanged' bash -c "grep -qx -- --privileged '$argv' && grep -qx /var/lib/docker '$argv'"

reset; proxy_env; PROXY_ADDR=172.31.0.1:3129 run "$LIB/slot-run.sh" 1
check 'PROXY_ADDR is used for the proxy variables' hasline "$argv" 'HTTPS_PROXY=http://172.31.0.1:3129'
check 'and for the probe' has "$LOG/nsenter.calls" '172.31.0.1 3129'

reset; proxy_env; NSENTER_RC=1 run "$LIB/slot-run.sh" 1
check 'a proxy that does not answer: degraded mode' degraded_ok 'no proxy answers at 172.31.0.1:3128'
reset; proxy_env; STUB_IMAGE_LABEL='' run "$LIB/slot-run.sh" 1
check 'an image without the label: degraded mode' degraded_ok 'gh-runners.proxy-trust=1'
check 'and the proxy is not even probed' test ! -e "$LOG/nsenter.calls"
reset; proxy_env; STUB_IMAGE_LABEL=0 run "$LIB/slot-run.sh" 1
check 'a label with another value: degraded mode' degraded_ok 'gh-runners.proxy-trust=1'
reset; proxy_env; rm -f "$TRUST/aaaaaaaaaaaa.crt"; run "$LIB/slot-run.sh" 1
check 'no certificate to trust: degraded mode' degraded_ok 'no CA certificate'
printf 'x\n' >"$TRUST/aaaaaaaaaaaa.crt"
reset; proxy_env; PROXY_CA_BASE=$T/missing run "$LIB/slot-run.sh" 1
check 'a missing trust directory: degraded mode' degraded_ok 'no CA certificate'
# shellcheck disable=SC2016  # the command substitution must stay literal: it is the hostile value
for bad in 172.31.0.1 ':3128' '172.31.0.1:' 'a b:1' '$(id):1' '172.31.0.1:3128;x'; do
  reset; proxy_env; PROXY_ADDR=$bad run "$LIB/slot-run.sh" 1
  check "PROXY_ADDR '$bad' is not accepted: degraded mode" degraded_ok 'PROXY_ADDR is not host:port'
done
check 'and a bad address is never probed' test ! -e "$LOG/nsenter.calls"

reset; proxy_env; STUB_PULL_NEEDED=1 run "$LIB/slot-run.sh" 1
check 'an image that is not local yet is pulled before its label is read' has "$LOG/docker.calls" 'pull --quiet'
check 'and then proxied mode applies' hasline "$argv" 'HTTPS_PROXY=http://172.31.0.1:3128'
reset; proxy_env; STUB_PULL_NEEDED=1 STUB_PULL_FAILS=1 run "$LIB/slot-run.sh" 1
check 'an image that cannot be pulled: degraded mode, the docker run decides' degraded_ok 'gh-runners.proxy-trust=1'

reset; proxy_env; NSENTER_RC=1 DOCKER_RUN_RC=3 run "$LIB/slot-run.sh" 1
check 'degraded mode keeps the exit code of the container' rc_is 3
reset; proxy_env; resp GET /repos/o/r 200 '{"private":false}'; run "$LIB/slot-run.sh" 1
check 'the private-repo guard still comes first with the proxy on (78)' rc_is 78
check 'and nothing proxy-related ran' test ! -e "$LOG/nsenter.calls"
proxy_clear

# --- slot-cleanup.sh --------------------------------------------------------------------------
echo 'slot-cleanup.sh'
reset; set_env; happy_api; printf 'o/r 7\n' >"$RUN/slot-1.id"; printf 'JITCONFIG=x\n' >"$RUN/slot-1.jit"
run "$LIB/slot-cleanup.sh" 1
check 'exits 0' rc_is 0
check 'removes the container' has "$LOG/docker.calls" 'rm -f gh-runner-1'
check 'deletes the runner registration' has "$LOG/curl.keys" DELETE__repos_o_r_actions_runners_7
check 'removes the id file and the env file' test ! -e "$RUN/slot-1.id" -a ! -e "$RUN/slot-1.jit"
check 'narrows the token to the repository' has "$LOG/curl.body" '{"repositories":["r"]}'

reset; set_env; happy_api; resp DELETE /repos/o/r/actions/runners/7 404; printf 'o/r 7\n' >"$RUN/slot-1.id"
run "$LIB/slot-cleanup.sh" 1
check 'an already removed runner (404) is fine' rc_is 0
reset; set_env; happy_api; resp POST /app/installations/42/access_tokens 500; printf 'o/r 7\n' >"$RUN/slot-1.id"
run "$LIB/slot-cleanup.sh" 1
check 'an API failure never fails the stop' rc_is 0
check 'and still clears the id file' test ! -e "$RUN/slot-1.id"
reset; set_env; happy_api
run "$LIB/slot-cleanup.sh" 1
check 'without an id file there are no API calls' test ! -e "$LOG/curl.keys"
reset; set_env; happy_api; printf 'garbage ../../x\n' >"$RUN/slot-1.id"
run "$LIB/slot-cleanup.sh" 1
check 'a malformed id file is ignored, with no API calls' test ! -e "$LOG/curl.keys"


# --- install.sh configure_slots ---------------------------------------------------------------
echo 'install.sh (configure_slots, with a stub systemctl)'
cat >"$STUBS/systemctl" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_LOG/systemctl.calls"
case ${1:-} in
  is-active) cat "$STUB_LOG/state.${2:-}" 2>/dev/null || echo inactive; [[ -f $STUB_LOG/state.${2:-} ]] ;;
  list-unit-files) cat "$STUB_LOG/enabled.list" 2>/dev/null || true ;;
  *) exit 0 ;;
esac
EOS
chmod +x "$STUBS/systemctl"
# conf [LINE...]: a runners.env with all required settings plus the given extra lines.
conf() {
  : >"$T/runners.env"
  local line
  for line in GITHUB_OWNER=o GITHUB_REPO=r GITHUB_APP_ID=1 GITHUB_APP_INSTALLATION_ID=2 \
    "GITHUB_APP_KEY_FILE=$T/app.pem" RUNNER_LABELS=self-hosted RUNNER_NAME_PREFIX=wsl \
    "RUNNER_IMAGE=ghcr.io/o/i:1@sha256:$(printf '%064d' 1)" SLOT_CPUS=4 SLOT_MEMORY=5g "$@"; do
    printf '%s\n' "$line" >>"$T/runners.env"
  done
}
cfg() { ( . "$ROOT/install.sh"; RUNNERS_ENV=$T/runners.env SLOT_UNIT_CHANGED=0; configure_slots ); }
started() { grep -qx "start gh-runner@$1.service" "$LOG/systemctl.calls" 2>/dev/null; }
untouched() { [[ ! -e $LOG/systemctl.calls ]] || ! grep -qE '^(enable|start|disable)' "$LOG/systemctl.calls"; }

reset; rm -f "$T/runners.env"
run cfg
check 'without runners.env nothing is enabled or started' untouched
check 'and it says why' has <(printf '%s' "$out") 'slots stay disabled'
reset; conf; sed -i '/^RUNNER_IMAGE=/d' "$T/runners.env"
run cfg
check 'a missing setting blocks the start' untouched
check 'and names the setting' has <(printf '%s' "$out") 'RUNNER_IMAGE'
reset; conf; sed -i 's/^RUNNER_IMAGE=.*/RUNNER_IMAGE=ghcr.io\/o\/i:1/' "$T/runners.env"
run cfg
check 'an image without a digest blocks the start' untouched
reset; conf "GITHUB_APP_KEY_FILE=$T/missing.pem"
run cfg
check 'a missing App key file blocks the start' untouched
reset; conf; cp "$T/app.pem" "$T/loose.pem"; chmod 644 "$T/loose.pem"; sed -i "s|^GITHUB_APP_KEY_FILE=.*|GITHUB_APP_KEY_FILE=$T/loose.pem|" "$T/runners.env"
run cfg
check 'an App key file readable by others blocks the start' untouched
check 'and the message says to chmod it' has <(printf '%s' "$out") 'chmod 600'
reset; conf SLOT_COUNT=abc
run cfg
check 'a non-numeric SLOT_COUNT is an error' rc_is 1
reset; conf
run cfg
check 'SLOT_COUNT defaults to 3 slots' bash -c "grep -qx 'start gh-runner@3.service' '$LOG/systemctl.calls' && ! grep -qx 'start gh-runner@4.service' '$LOG/systemctl.calls'"
reset; conf SLOT_COUNT=2
run cfg
check 'slots 1..SLOT_COUNT are enabled and started' bash -c "started() { grep -qx \"start gh-runner@\$1.service\" '$LOG/systemctl.calls'; }; started 1 && started 2 && ! started 3"
reset; conf SLOT_COUNT=2; echo active >"$LOG/state.gh-runner@1.service"
run cfg
check 'a running slot is never restarted' bash -c "! grep -qx 'start gh-runner@1.service' '$LOG/systemctl.calls' && grep -qx 'start gh-runner@2.service' '$LOG/systemctl.calls'"
reset; conf SLOT_COUNT=2; printf 'gh-runner@.service static -\ngh-runner@1.service enabled enabled\ngh-runner@3.service enabled enabled\n' >"$LOG/enabled.list"
run cfg
check 'slots above a lowered SLOT_COUNT are disabled' has "$LOG/systemctl.calls" 'disable --now gh-runner@3.service'
check 'and slots within the count are not' lacks "$LOG/systemctl.calls" 'disable --now gh-runner@1.service'
reset; conf; printf 'GITHUB_REPO="quoted"\n' >>"$T/runners.env"
check 'env_value takes the last value and strips quotes' test "$( . "$ROOT/install.sh"; RUNNERS_ENV=$T/runners.env; env_value GITHUB_REPO)" = quoted
echo
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
((FAIL == 0))
