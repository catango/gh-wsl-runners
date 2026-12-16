#!/usr/bin/env bash
# Tests for the proxy trust handling in image/entrypoint.sh (Phase 7, step 4). The entrypoint is
# sourced, so only its functions run: no root, no dockerd. `openssl` is real, `update-ca-certificates`
# and `dockerd` are stubs, and the certificates are throwaway ones made in a temp dir.
# Run: scripts/test-image-entrypoint.sh   (also part of scripts/lint.sh all)
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
command -v openssl >/dev/null || {
  echo 'error: openssl not found' >&2
  exit 2
}

STUBS=$T/bin LOG=$T/log
mkdir -p "$STUBS" "$LOG"
export PATH="$STUBS:$PATH"
export STUB_LOG=$LOG
cat >"$STUBS/update-ca-certificates" <<'EOF'
#!/usr/bin/env bash
echo run >>"$STUB_LOG/update-ca-certificates.calls"
[[ ${UPDATE_CA_FAILS:-0} != 1 ]]
EOF
cat >"$STUBS/dockerd" <<'EOF'
#!/usr/bin/env bash
env >"$STUB_LOG/dockerd.env"
sleep 1
EOF
chmod +x "$STUBS/update-ca-certificates" "$STUBS/dockerd"

PASS=0 FAIL=0
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
check() {
  local desc=$1
  shift
  if "$@"; then pass "$desc"; else fail "$desc"; fi
}

mkcert() { # mkcert FILE CN
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$2" -keyout "$T/key.tmp" -out "$1" 2>/dev/null
  rm -f "$T/key.tmp"
}

# Everything the entrypoint reads from the environment points into the temp dir.
fresh() {
  rm -rf "$T/trust" "$T/store" "$LOG"
  mkdir -p "$T/trust" "$T/store" "$LOG"
  export PROXY_TRUST_DIR=$T/trust PROXY_CA_BUNDLE=$T/bundle.pem CA_STORE_DIR=$T/store
  rm -f "$T/bundle.pem"
  unset UPDATE_CA_FAILS
  export HTTPS_PROXY=http://172.31.0.1:3128 HTTP_PROXY=http://172.31.0.1:3128
  export https_proxy=http://172.31.0.1:3128 http_proxy=http://172.31.0.1:3128
  export NO_PROXY=github.com no_proxy=github.com SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
  export REQUESTS_CA_BUNDLE=x PIP_CERT=x CARGO_HTTP_CAINFO=x NODE_EXTRA_CA_CERTS=$T/bundle.pem
}
proxy_vars_gone() {
  local v
  for v in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy NO_PROXY no_proxy SSL_CERT_FILE \
    REQUESTS_CA_BUNDLE PIP_CERT CARGO_HTTP_CAINFO NODE_EXTRA_CA_CERTS; do
    [[ -z ${!v+x} ]] || return 1
  done
}
proxy_vars_kept() { [[ ${HTTPS_PROXY:-} == http://172.31.0.1:3128 && -n ${NODE_EXTRA_CA_CERTS:-} ]]; }
count() { grep -c 'BEGIN CERTIFICATE' "$1" || true; }

# shellcheck source=../image/entrypoint.sh
# shellcheck source-path=SCRIPTDIR
. "$ROOT/image/entrypoint.sh"
log() { printf '%s\n' "$*" >>"$LOG/log.txt"; }

mkcert "$T/a.pem" 'test proxy CA a'
mkcert "$T/b.pem" 'test proxy CA b'

echo 'image/entrypoint.sh, proxy trust'
check 'sourcing the entrypoint only defines functions' declare -F setup_proxy >/dev/null

fresh
cp "$T/a.pem" "$T/trust/aaaaaaaaaaaa.crt"
setup_proxy
check 'one certificate: copied into the CA store' test -s "$T/store/gh-runners-proxy-aaaaaaaaaaaa.crt"
check 'the stored file is that certificate' cmp -s "$T/store/gh-runners-proxy-aaaaaaaaaaaa.crt" "$T/a.pem"
check 'the bundle for Node holds it' test "$(count "$T/bundle.pem")" = 1
check 'update-ca-certificates ran once' test "$(wc -l <"$LOG/update-ca-certificates.calls")" = 1
check 'the proxy variables stay set' proxy_vars_kept

fresh
cp "$T/a.pem" "$T/trust/aaaaaaaaaaaa.crt"
cp "$T/b.pem" "$T/trust/bbbbbbbbbbbb.crt"
setup_proxy
check 'during a rotation both certificates are trusted' test "$(find "$T/store" -type f | wc -l)" = 2
check 'and both are in the bundle' test "$(count "$T/bundle.pem")" = 2
check 'the proxy variables stay set (rotation)' proxy_vars_kept

fresh
setup_proxy
check 'no trust directory content: proxy variables removed (degraded)' proxy_vars_gone
check 'and a warning is logged' grep -q 'running without the proxy' "$LOG/log.txt"

fresh
rm -rf "$T/trust"
setup_proxy
check 'no trust directory at all: nothing changes (manual runs, no proxy)' proxy_vars_kept
check 'and nothing is installed' test ! -e "$LOG/update-ca-certificates.calls"

fresh
printf 'this is not a certificate\n' >"$T/trust/aaaaaaaaaaaa.crt"
cp "$T/b.pem" "$T/trust/bbbbbbbbbbbb.crt"
setup_proxy
check 'a file that is not a certificate: degraded, variables removed' proxy_vars_gone
check 'and nothing from the directory reaches the CA store' test -z "$(find "$T/store" -name "*aaaaaaaaaaaa*")"
check 'update-ca-certificates did not run on a bad set' test ! -e "$LOG/update-ca-certificates.calls"

fresh
cp "$T/a.pem" "$T/trust/aaaaaaaaaaaa.crt"
UPDATE_CA_FAILS=1 setup_proxy
check 'a failing update-ca-certificates: degraded, variables removed' proxy_vars_gone

fresh
cp "$T/a.pem" "$T/trust/a b.crt"
setup_proxy
check 'a file name with a space is refused: degraded' proxy_vars_gone
check 'and is not copied' test -z "$(find "$T/store" -type f)"

fresh
cp "$T/a.pem" "$T/trust/aaaaaaaaaaaa.crt"
printf 'ignored\n' >"$T/trust/README"
setup_proxy
check 'files that are not *.crt are ignored' proxy_vars_kept

echo 'image/entrypoint.sh, dockerd environment'
fresh
export JITCONFIG=SECRETJIT
# shellcheck disable=SC2034  # read by start_dockerd, from the sourced file
DOCKERD_LOG=$T/dockerd.log DOCKERD_TIMEOUT=1
docker() { return 0; }
start_dockerd >/dev/null 2>&1 || true
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s $LOG/dockerd.env ]] && break; sleep 0.3; done
check 'dockerd was started' test -s "$LOG/dockerd.env"
for v in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy NO_PROXY no_proxy NODE_EXTRA_CA_CERTS; do
  check "dockerd does not inherit $v" bash -c "! grep -q '^$v=' '$LOG/dockerd.env'"
done
check 'dockerd does not inherit JITCONFIG' bash -c "! grep -q '^JITCONFIG=' '$LOG/dockerd.env'"
check 'the runner process (this shell) still has the proxy variables' proxy_vars_kept

echo
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
((FAIL == 0))
