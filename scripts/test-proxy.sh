#!/usr/bin/env bash
# Tests for the caching proxy (Phase 7): the StoreID helper and the proxy entrypoint. No Squid, no
# Docker: the entrypoint runs in "check" mode with a stub `squid`. Part of scripts/lint.sh.
# Run: scripts/test-proxy.sh
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
HELPER=$ROOT/proxy/storeid-github-assets.sh

PASS=0 FAIL=0 rc=0 out=''
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
check() {
  local desc=$1
  shift
  if "$@"; then pass "$desc"; else fail "$desc"; fi
}

# --- StoreID helper ---------------------------------------------------------------------------
echo 'proxy/storeid-github-assets.sh'
UUID1=0a1b2c3d-4e5f-6071-8293-a4b5c6d7e8f9
UUID2=ffffffff-4e5f-6071-8293-a4b5c6d7e8f9
RA=https://release-assets.githubusercontent.com
OBJ=https://objects.githubusercontent.com

# answer URL...: what the helper says to one request line
answer() { printf '%s\n' "$1" | "$HELPER"; }
is() { [[ $(answer "$1") == "$2" ]]; }
err() { [[ $(answer "$1") == ERR ]]; }

check 'release-assets URL: the key drops the query string' \
  is "$RA/github-production-release-asset/123456/$UUID1?sp=r&sv=2018&sig=abc%2Bdef&se=2026" \
  "OK store-id=$RA/github-production-release-asset/123456/$UUID1"
check 'objects URL with the hashed container name is accepted' \
  is "$OBJ/github-production-release-asset-2e65be/123456/$UUID1?X-Amz-Algorithm=AWS4&X-Amz-Signature=x" \
  "OK store-id=$OBJ/github-production-release-asset-2e65be/123456/$UUID1"
check 'a URL without a query string gives the same key' \
  is "$RA/github-production-release-asset/123456/$UUID1" \
  "OK store-id=$RA/github-production-release-asset/123456/$UUID1"
check 'an explicit :443 is dropped from the key' \
  is "$RA:443/github-production-release-asset/123456/$UUID1?sig=1" \
  "OK store-id=$RA/github-production-release-asset/123456/$UUID1"
check 'the same asset with different signatures gets the same key' \
  bash -c "[[ \$(printf '%s\n%s\n' '$RA/github-production-release-asset/1/$UUID1?sig=a' '$RA/github-production-release-asset/1/$UUID1?sig=b' | '$HELPER' | sort -u | wc -l) == 1 ]]"
check 'different assets get different keys' \
  bash -c "[[ \$(printf '%s\n%s\n' '$RA/github-production-release-asset/1/$UUID1?s=a' '$RA/github-production-release-asset/1/$UUID2?s=a' | '$HELPER' | sort -u | wc -l) == 2 ]]"
check 'the same blob under another repository id gets another key' \
  bash -c "[[ \$(printf '%s\n%s\n' '$RA/github-production-release-asset/1/$UUID1' '$RA/github-production-release-asset/2/$UUID1' | '$HELPER' | sort -u | wc -l) == 2 ]]"
check 'extra key=value fields after the URL are ignored' \
  is "$RA/github-production-release-asset/1/$UUID1?s=a 10.0.0.1/- - GET myip=1.2.3.4 myport=3128" \
  "OK store-id=$RA/github-production-release-asset/1/$UUID1"

check 'another host is not touched' err "https://example.com/github-production-release-asset/1/$UUID1"
check 'a look-alike host is not touched' err "https://release-assets.githubusercontent.com.evil.example/github-production-release-asset/1/$UUID1"
check 'a prefix look-alike host is not touched' err "https://evil-release-assets.githubusercontent.com/github-production-release-asset/1/$UUID1"
check 'github.com download URLs are not touched' err 'https://github.com/o/r/releases/download/v1/tool.tar.gz'
check 'plain http is not touched' err "http://release-assets.githubusercontent.com/github-production-release-asset/1/$UUID1"
check 'an asset path without the UUID is not touched' err "$RA/github-production-release-asset/1/not-a-uuid"
check 'a path with something after the UUID is not touched' err "$RA/github-production-release-asset/1/$UUID1/extra"
check 'a path that escapes upwards is not touched' err "$RA/github-production-release-asset/1/../../$UUID1"
check 'another container prefix is not touched' err "$RA/some-other-path/1/$UUID1"
check 'an upper-case UUID is not touched (no guessing)' err "$RA/github-production-release-asset/1/${UUID1^^}"
check 'a fragment-like tail is not part of the key' \
  is "$RA/github-production-release-asset/1/$UUID1?a=b#frag" \
  "OK store-id=$RA/github-production-release-asset/1/$UUID1"
check 'an empty line gets ERR' bash -c "[[ \$(printf '\n' | '$HELPER') == ERR ]]"
check 'one answer per request line, in order' \
  bash -c "[[ \$(printf '%s\n%s\n%s\n' 'https://example.com/x' '$RA/github-production-release-asset/1/$UUID1?s=1' 'junk' | '$HELPER' | tr '\n' ' ') == 'ERR OK store-id=$RA/github-production-release-asset/1/$UUID1 ERR ' ]]"
check 'the answer is written before the next line is read (no buffering)' \
  bash -c "coproc H { '$HELPER'; }; printf 'https://example.com/x\n' >&\${H[1]}; read -r -t 5 line <&\${H[0]}; [[ \$line == ERR ]]; exec {H[1]}>&-; wait \$H_PID"


# --- proxy/entrypoint.sh ----------------------------------------------------------------------
echo 'proxy/entrypoint.sh (with stub squid and security_file_certgen)'
ENTRY=$ROOT/proxy/entrypoint.sh
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
cat >"$T/bin/squid" <<'STUB'
#!/usr/bin/env bash
printf 'squid %s\n' "$*" >>"$STUB_LOG"
case " $* " in
  *' -k parse '*) exit "${STUB_PARSE_RC:-0}" ;;
  *' -z '*) mkdir -p "$STUB_CACHE_DIR/00" ;;
esac
STUB
cat >"$T/bin/certgen" <<'STUB'
#!/usr/bin/env bash
printf 'certgen %s\n' "$*" >>"$STUB_LOG"
[[ $1 == -c && $2 == -s ]] || exit 2
[[ ! -e $3 ]] || exit 3 # like the real tool: it wants to create the directory itself
mkdir -p "$3/certs" && : >"$3/index.txt" && echo 0 >"$3/size"
STUB
chmod +x "$T/bin/squid" "$T/bin/certgen"

# ep_reset: fresh inputs and empty volumes
ep_reset() {
  rm -rf "$T/ca" "$T/allow" "$T/ssldb" "$T/cache" "$T/run" "$T/log"
  mkdir -p "$T/ca" "$T/allow" "$T/ssldb" "$T/cache" "$T/run"
  : >"$T/ca/ca.pem"
  : >"$T/ca/ca.key"
  printf '# comment\n\nnodejs.org\nregistry.npmjs.org\n' >"$T/allow/hosts.txt"
  : >"$T/log"
}
# ep [VAR=value ...]: run the entrypoint against the stubs; EP_ARG is its argument
ep() {
  rc=0
  out=$(env PROXY_TEMPLATE="$ROOT/proxy/squid.conf.template" PROXY_CONF="$T/run/squid.conf" \
    PROXY_CA_DIR="$T/ca" PROXY_ALLOWLIST="$T/allow/hosts.txt" PROXY_SSL_DB="$T/ssldb" \
    PROXY_CACHE_DIR="$T/cache" PROXY_SCRATCH="$T/run" SQUID_BIN="$T/bin/squid" \
    CERTGEN_BIN="$T/bin/certgen" STUB_LOG="$T/log" STUB_CACHE_DIR="$T/cache" "$@" "$ENTRY" ${EP_ARG:+"$EP_ARG"} 2>&1) || rc=$?
}
epcheck() { EP_ARG=check ep "$@"; }
logged() { grep -qxF -- "$1" "$T/log"; }
out_has() { grep -qF -- "$1" <<<"$out"; }
rc_is() { [[ $rc == "$1" ]]; }

ep_reset
epcheck
check 'check mode with valid inputs succeeds' rc_is 0
check 'the real template is rendered with the default cache size' grep -q '^cache_dir aufs /var/spool/squid 40000 16 256$' "$T/run/squid.conf"
check 'no placeholder is left in the rendered config' bash -c "! grep -q '\\\${' '$T/run/squid.conf'"
check 'check mode asks Squid to parse the rendered file' logged "squid -k parse -f $T/run/squid.conf"
check 'check mode prepares no volumes' bash -c "[[ ! -e '$T/ssldb/index.txt' && -z \$(ls -A '$T/cache') ]]"
ep_reset
epcheck PROXY_CACHE_MB=1234
check 'PROXY_CACHE_MB is substituted' grep -q '^cache_dir aufs /var/spool/squid 1234 16 256$' "$T/run/squid.conf"
ep_reset
epcheck STUB_PARSE_RC=1
check 'a configuration Squid cannot parse is a config error (78)' rc_is 78
for bad in abc 50 0 '10;rm' '-5' '1e3'; do
  ep_reset
  epcheck PROXY_CACHE_MB="$bad"
  check "PROXY_CACHE_MB='$bad' is refused (78)" rc_is 78
done
ep_reset
epcheck PROXY_CACHE_MB=
check 'an empty PROXY_CACHE_MB falls back to the default' grep -q '^cache_dir aufs /var/spool/squid 40000 16 256$' "$T/run/squid.conf"
ep_reset; rm "$T/ca/ca.key"
epcheck
check 'a missing CA key is refused (78)' bash -c "[[ $rc == 78 ]] && grep -q 'ca.key' <<<\"$out\""
ep_reset; rm "$T/ca/ca.pem"
epcheck
check 'a missing CA certificate is refused (78)' rc_is 78
ep_reset; rm "$T/allow/hosts.txt"
epcheck
check 'a missing allowlist is refused (78)' rc_is 78
ep_reset; printf '# only a comment\n\n' >"$T/allow/hosts.txt"
epcheck
check 'an allowlist without hosts is refused (78)' rc_is 78
for bad in '*.example.org' '.example.org' 'Example.org' 'example.org:443' 'example' 'exa mple.org' '-bad.example.org' 'https://example.org' 'example.org/path'; do
  ep_reset; printf 'nodejs.org\n%s\n' "$bad" >"$T/allow/hosts.txt"
  epcheck
  check "allowlist entry '$bad' is refused (78)" bash -c "[[ $rc == 78 ]] && grep -q 'line 2' <<<\"$out\""
done
ep_reset; printf 'nodejs.org' >"$T/allow/hosts.txt"
epcheck
check 'a last line without a newline is accepted' rc_is 0
ep_reset
EP_ARG=bogus ep
check 'an unknown argument is a config error (78)' rc_is 78

ep_reset
ep
check 'a start with empty volumes succeeds' rc_is 0
check 'the certificate database is created through a fresh directory' logged "certgen -c -s $T/run/ssl_db.init -M 16MB"
check 'and copied into the volume' bash -c "[[ -f '$T/ssldb/index.txt' && -f '$T/ssldb/size' && -d '$T/ssldb/certs' ]]"
check 'the scratch directory is cleaned up' bash -c "[[ ! -e '$T/run/ssl_db.init' ]]"
check 'the cache structure is created with squid -z' logged "squid -N -z -f $T/run/squid.conf"
check 'Squid then runs in the foreground' logged "squid -N -f $T/run/squid.conf"
check 'in that order' bash -c "[[ \$(grep -n 'squid -N -z' '$T/log' | cut -d: -f1) -lt \$(grep -n '^squid -N -f' '$T/log' | cut -d: -f1) ]]"
: >"$T/log"
ep
check 'a second start with filled volumes succeeds' rc_is 0
check 'it does not recreate the certificate database' bash -c "! grep -q '^certgen' '$T/log'"
check 'it does not recreate the cache structure' bash -c "! grep -q ' -z ' '$T/log'"
check 'it still starts Squid' logged "squid -N -f $T/run/squid.conf"
ep_reset; rm -rf "$T/ssldb"
ep
check 'a missing certificate volume fails with exit 1' bash -c "[[ $rc == 1 ]] && grep -q 'ssl_db\\|ssldb' <<<\"$out\""
ep_reset
ep CERTGEN_BIN=/bin/false
check 'a failing security_file_certgen fails with exit 1' rc_is 1
echo
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
((FAIL == 0))
