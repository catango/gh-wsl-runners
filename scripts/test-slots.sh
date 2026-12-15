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
[[ ! -f $STUB_RESP/$key.fail ]] || exit 7
[[ -z $hdr ]] || { [[ -f $STUB_RESP/$key.headers ]] && cp "$STUB_RESP/$key.headers" "$hdr" || : >"$hdr"; }
body=''
[[ ! -f $STUB_RESP/$key.body ]] || body=$(<"$STUB_RESP/$key.body")
status=599
[[ ! -f $STUB_RESP/$key.status ]] || status=$(<"$STUB_RESP/$key.status")
printf '%s\n%s' "$body" "$status"
EOF
cat >"$STUBS/docker" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_LOG/docker.calls"
case ${1:-} in
  inspect) [[ -f $STUB_LOG/container-created ]] ;;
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
chmod +x "$STUBS/curl" "$STUBS/docker"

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
