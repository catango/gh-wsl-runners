#!/usr/bin/env bash
# Tests for the caching proxy (Phase 7): the StoreID helper and the proxy entrypoint. No Squid, no
# Docker: the entrypoint runs in "check" mode with a stub `squid`. Part of scripts/lint.sh.
# Run: scripts/test-proxy.sh
# The CA tests evaluate single-quoted expressions in okif, so shellcheck cannot see the variables used.
# shellcheck disable=SC2016,SC2034,SC2317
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
echo 'proxy/entrypoint.sh (with a stub squid)'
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
chmod +x "$T/bin/squid"

# ep_reset: fresh inputs and empty volumes
ep_reset() {
  rm -rf "$T/ca" "$T/allow" "$T/cache" "$T/run" "$T/log"
  mkdir -p "$T/ca" "$T/allow" "$T/cache" "$T/run"
  : >"$T/ca/ca.pem"
  : >"$T/ca/ca.key"
  printf '# comment\n\nnodejs.org\nregistry.npmjs.org\n' >"$T/allow/hosts.txt"
  printf '# mirrors\ndeb.debian.org\narchive.ubuntu.com\n' >"$T/allow/http-hosts.txt"
  : >"$T/log"
}
# ep [VAR=value ...]: run the entrypoint against the stubs; EP_ARG is its argument
ep() {
  rc=0
  out=$(env PROXY_TEMPLATE="$ROOT/proxy/squid.conf.template" PROXY_CONF="$T/run/squid.conf" \
    PROXY_CA_DIR="$T/ca" PROXY_ALLOWLIST="$T/allow/hosts.txt" PROXY_HTTP_HOSTS="$T/allow/http-hosts.txt" \
    PROXY_CACHE_DIR="$T/cache" SQUID_BIN="$T/bin/squid" \
    STUB_LOG="$T/log" STUB_CACHE_DIR="$T/cache" "$@" "$ENTRY" ${EP_ARG:+"$EP_ARG"} 2>&1) || rc=$?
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
check 'check mode prepares no volumes' bash -c "[[ -z \$(ls -A '$T/cache') ]]"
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
# The plain-HTTP package mirror list (baked into the image)
ep_reset; rm "$T/allow/http-hosts.txt"
epcheck
check 'a missing plain-HTTP mirror list is refused (78)' bash -c "[[ $rc == 78 ]] && grep -q 'http-hosts' <<<\"$out\""
ep_reset; printf '# nothing\n' >"$T/allow/http-hosts.txt"
epcheck
check 'a plain-HTTP mirror list without hosts is refused (78)' rc_is 78
for bad in '*.debian.org' '.debian.org' 'Deb.Debian.org' 'deb.debian.org:80' 'debian' 'http://deb.debian.org' 'deb.debian.org/debian'; do
  ep_reset; printf 'deb.debian.org\n%s\n' "$bad" >"$T/allow/http-hosts.txt"
  epcheck
  check "plain-HTTP mirror entry '$bad' is refused (78)" bash -c "[[ $rc == 78 ]] && grep -q 'line 2' <<<\"$out\""
done
check 'the list in the repository passes the entrypoint rules' bash -c "PROXY_TEMPLATE='$ROOT/proxy/squid.conf.template' PROXY_CONF='$T/run/real.conf' PROXY_CA_DIR='$T/ca' PROXY_ALLOWLIST='$T/allow/hosts.txt' PROXY_HTTP_HOSTS='$ROOT/proxy/allowlist/http-hosts.txt' PROXY_CACHE_DIR='$T/cache' SQUID_BIN='$T/bin/squid' STUB_LOG='$T/log' '$ENTRY' check >/dev/null 2>&1"

# The Squid template: what may be cached
TPL=$ROOT/proxy/squid.conf.template
line_of() { grep -n -m1 -- "$1" "$TPL" | cut -d: -f1; }
check 'plain-HTTP caching is limited to the mirror list and to port 80 traffic (proto HTTP)' bash -c "grep -qx 'cache allow plain_http http_cache_hosts' '$TPL' && grep -qx 'acl plain_http proto HTTP' '$TPL' && grep -qx 'acl http_cache_hosts dstdomain \"/etc/squid/http-cache-hosts.txt\"' '$TPL'"
check 'requests with Authorization are denied before any cache allow' bash -c "[[ \$(grep -n -m1 '^cache deny has_auth' '$TPL' | cut -d: -f1) -lt \$(grep -n -m1 '^cache allow' '$TPL' | cut -d: -f1) ]]"
check 'everything else is still denied last' bash -c "[[ \$(grep -c '^cache ' '$TPL') == 5 && \$(grep '^cache ' '$TPL' | tail -n 1) == 'cache deny all' ]]"
check 'storage.googleapis.com is stored only for the Chrome for Testing archive shape, decided before any cache allow' bash -c "grep -qx 'acl gcs_host dstdomain storage.googleapis.com' '$TPL' && grep -qxF 'cache deny gcs_host !gcs_cft_archive' '$TPL' && [[ \$(grep -n -m1 '^cache deny gcs_host' '$TPL' | cut -d: -f1) -lt \$(grep -n -m1 '^cache allow' '$TPL' | cut -d: -f1) ]]"
# The path pattern itself (Squid uses POSIX extended regular expressions, like grep -E). Squid unescapes the path
# once before matching, so the strings below are what the pattern sees: a percent sign left over is a double
# encoding (%252e), and an encoded dot segment arrives as a literal one.
GCS_RE=$(sed -n 's/^acl gcs_cft_archive urlpath_regex //p' "$TPL")
check 'the Chrome for Testing pattern is defined once' bash -c "[[ -n '$GCS_RE' && \$(grep -c '^acl gcs_cft_archive ' '$TPL') == 1 ]]"
for p in /chrome-for-testing-public/121.0.6167.85/linux64/chromedriver-linux64.zip \
  /chrome-for-testing-public/121.0.6167.85/linux64/chrome-linux64.zip \
  /chrome-for-testing-public/131.0.6778.204/mac-arm64/chrome-headless-shell-mac-arm64.zip \
  /chrome-for-testing-public/9.0.1.2/win32/chromedriver-win32.zip; do
  check "cached: $p" bash -c "grep -Eq '$GCS_RE' <<<'$p'"
done
for p in /chrome-for-testing-public/121.0.6167.85/linux64/chromedriver-linux64%2ezip \
  /chrome-for-testing-public/121.0.6167.85/linux64/%2e%2e/a.zip \
  /chrome-for-testing-public/121.0.6167.85/linux64/chromedriver-linux64%2fa.zip \
  '/chrome-for-testing-public/../chromium-browser-snapshots/Linux_x64/chrome-linux.zip' \
  /chrome-for-testing-public/121.0.6167.85/../../other-bucket/a.zip \
  /chrome-for-testing-public/121.0.6167.85/linux64/../../../private/a.zip \
  /chrome-for-testing-public/121.0.6167.85/linux64/a.zip/extra \
  '/chrome-for-testing-public/121.0.6167.85/linux64/a.zip?x=1' \
  /chrome-for-testing-public/latest/linux64/a.zip \
  /chrome-for-testing-public/121.0.6167/linux64/a.zip \
  /chrome-for-testing-public/121.0.6167.85/linux64/a.json \
  /chrome-for-testing-public/121.0.6167.85/linux64/a.b.zip \
  /chrome-for-testing-public/121.0.6167.85/a.zip \
  /chrome-for-testing-public-other/121.0.6167.85/linux64/a.zip \
  /other-bucket/121.0.6167.85/linux64/a.zip \
  /other-bucket/chrome-for-testing-public/121.0.6167.85/linux64/a.zip \
  /chromium-browser-snapshots/Linux_x64/LAST_CHANGE \
  /CHROME-FOR-TESTING-PUBLIC/121.0.6167.85/linux64/a.zip \
  / ''; do
  check "not cached: ${p:-(empty)}" bash -c "! grep -Eq '$GCS_RE' <<<'$p'"
done
check 'hash-addressed files are matched before the always-revalidate rule for dists/' bash -c "[[ \$(grep -n -m1 '^refresh_pattern -i /by-hash/' '$TPL' | cut -d: -f1) -lt \$(grep -n -m1 '^refresh_pattern -i /dists/' '$TPL' | cut -d: -f1) ]]"
check 'apt metadata (dists/): the mirror own freshness is honoured, without one it is revalidated every time (no override-expire, no ignore-reload)' grep -qx 'refresh_pattern -i /dists/ 0 0% 0' "$TPL"
check 'package files (deb, udeb) are kept like the other immutable archives' grep -qE '^refresh_pattern -i .*\|deb\|udeb\)\$ 10080 100% 525600 override-expire ignore-reload$' "$TPL"
check 'query strings (signed URLs) are never logged' grep -qx 'strip_query_terms on' "$TPL"
check 'the generic rule still comes last' bash -c "[[ \$(grep '^refresh_pattern' '$TPL' | tail -n 1) == 'refresh_pattern . 0 20% 4320' ]]"

ep_reset; printf 'nodejs.org' >"$T/allow/hosts.txt"
epcheck
check 'a last line without a newline is accepted' rc_is 0
ep_reset
EP_ARG=bogus ep
check 'an unknown argument is a config error (78)' rc_is 78

ep_reset
ep
check 'a start with an empty cache volume succeeds' rc_is 0
check 'no certificate database is created or mentioned' bash -c "! grep -qi 'certgen\\|ssl_db' '$T/log'"
check 'the cache structure is created with squid -z' logged "squid -N -z -f $T/run/squid.conf"
check 'Squid then runs in the foreground' logged "squid -N -f $T/run/squid.conf"
check 'in that order' bash -c "[[ \$(grep -n 'squid -N -z' '$T/log' | cut -d: -f1) -lt \$(grep -n '^squid -N -f' '$T/log' | cut -d: -f1) ]]"
: >"$T/log"
ep
check 'a second start with a filled cache volume succeeds' rc_is 0
check 'it does not recreate the cache structure' bash -c "! grep -q ' -z ' '$T/log'"
check 'it still starts Squid' logged "squid -N -f $T/run/squid.conf"
ep_reset; rm -rf "$T/cache"
ep
check 'a missing cache volume fails with exit 1' rc_is 1

# --- proxy/ca-rotate.sh (real openssl, stub docker and systemctl) ------------------------------------
echo 'proxy/ca-rotate.sh (real openssl; stub docker and systemctl; RSA 2048 unless stated)'
CAS=$ROOT/proxy/ca-rotate.sh
C=$T/ca-test
mkdir -p "$C/bin"
cat >"$C/bin/docker" <<'STUB'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >>"$CA_CALLS"
STUB
cat >"$C/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"$CA_CALLS"
case ${1:-} in
  cat) [[ -f $CA_STATE/unit ]] ;;
  is-active) [[ -f $CA_STATE/active ]] ;;
  stop)
    [[ ${STOP_RC:-0} == 0 ]] || exit "$STOP_RC"
    rm -f "$CA_STATE/active"
    ;;
  start) : >"$CA_STATE/active" ;;
esac
STUB
chmod +x "$C/bin/docker" "$C/bin/systemctl"
export CA_CALLS=$C/calls CA_STATE=$C/state
CAENV=()
NOW=$(date +%s)

# okif DESC 'EXPRESSION': EXPRESSION is evaluated here, in the current shell, after the step ran
okif() {
  local desc=$1
  if eval "$2"; then pass "$desc"; else fail "$desc"; fi
}
ca_reset() {
  rm -rf "$C/base" "$C/state" "$C/calls" "$C/hosts.txt"
  mkdir -p "$C/state"
  : >"$C/calls"
  printf '# hosts\nregistry.npmjs.org\nnodejs.org\nfiles.pythonhosted.org\n' >"$C/hosts.txt"
  CAENV=()
}
# ca ARGS...: run the script against the stubs; CAENV holds extra VAR=value settings
ca() {
  rc=0
  out=$(env "PATH=$C/bin:$PATH" "PROXY_CA_BASE=$C/base" "PROXY_ALLOWLIST_FILE=$C/hosts.txt" \
    CA_ALLOW_NONROOT=1 CA_RSA_BITS=2048 ${CAENV[@]+"${CAENV[@]}"} "$CAS" "$@" 2>&1) || rc=$?
}
link_name() { if [[ -L $C/base/$1 ]]; then basename "$(readlink "$C/base/$1")"; fi; }
aid() { link_name active; }
sid() { link_name staged; }
ntrust() { find "$C/base/trust" -name '*.crt' 2>/dev/null | wc -l; }
ngen() { find "$C/base/gen" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l; }
calls_has() { grep -qxF -- "$1" "$C/calls"; }
calls_line() { { grep -nxF -- "$1" "$C/calls" || true; } | head -n 1 | cut -d: -f1; }
out_has() { grep -qF -- "$1" <<<"$out"; }
cert_ext() { openssl x509 -in "$C/base/gen/$1/ca.pem" -noout -ext "$2"; }
# leaf_verifies HOST [CA_ID]: sign a leaf for HOST with that CA's key (test only), then verify it
leaf_verifies() {
  local host=$1 id=${2:-$(aid)} d=$C/leaf
  rm -rf "$d"
  mkdir -p "$d"
  openssl req -new -newkey rsa:2048 -nodes -keyout "$d/k" -subj "/CN=$host" -out "$d/csr" 2>/dev/null
  openssl x509 -req -in "$d/csr" -CA "$C/base/gen/$id/ca.pem" -CAkey "$C/base/gen/$id/ca.key" \
    -CAcreateserial -days 1 -extfile <(printf 'subjectAltName=DNS:%s\n' "$host") -out "$d/leaf.pem" 2>/dev/null
  openssl verify -CAfile "$C/base/gen/$id/ca.pem" "$d/leaf.pem" >"$d/result" 2>&1
}
violation() { grep -q 'permitted subtree violation' "$C/leaf/result"; }
rejected() { ! leaf_verifies "$@" && violation; }
set_hosts() { printf '%s\n' "$@" >"$C/hosts.txt"; }
H4=(nodejs.org files.pythonhosted.org registry.npmjs.org static.rust-lang.org)

ca_reset
ca status
okif 'status with nothing issued works and plans the first issue' '[[ $rc == 0 ]] && out_has "next:      init"'
ca bogus
okif 'an unknown command is refused (78)' '[[ $rc == 78 ]]'
ca activate bogus
okif 'an unknown option is refused (78)' '[[ $rc == 78 ]]'
if ((EUID != 0)); then
  rc=0
  out=$(env "PATH=$C/bin:$PATH" "PROXY_CA_BASE=$C/base" "PROXY_ALLOWLIST_FILE=$C/hosts.txt" "$CAS" auto 2>&1) || rc=$?
  okif 'a run without root is refused (78)' '[[ $rc == 78 ]]'
fi
rm -f "$C/hosts.txt"
ca auto
okif 'a missing allowlist is refused (78)' '[[ $rc == 78 ]]'
: >"$C/hosts.txt"
ca auto
okif 'an empty allowlist is refused (78)' '[[ $rc == 78 ]]'
for bad in '*.example.org' '.example.org' 'Example.org' 'example' 'example.org:443' 'https://example.org'; do
  set_hosts nodejs.org "$bad"
  ca auto
  okif "allowlist entry '$bad' is refused (78) and nothing is issued" '[[ $rc == 78 && ! -e $C/base/active ]] && out_has "line 2"'
done

# first issue, with the production key size
ca_reset
CAENV=(CA_RSA_BITS=3072)
ca auto
okif 'the first run issues and activates a CA' '[[ $rc == 0 && -L $C/base/active && ! -e $C/base/staged ]]'
ID=$(aid)
CERT=$C/base/gen/$ID/ca.pem
FPR=$(openssl x509 -in "$CERT" -noout -fingerprint -sha256 | sed 's/.*=//; s/://g' | tr A-F a-f | cut -c1-12)
okif 'the generation id is the start of the certificate fingerprint' '[[ $FPR == "$ID" ]]'
okif 'the key is RSA 3072' 'openssl pkey -in "$C/base/gen/$ID/ca.key" -text -noout | grep -q "3072 bit"'
okif 'the key belongs to the certificate' '[[ $(openssl pkey -in "$C/base/gen/$ID/ca.key" -pubout | sha256sum) == "$(openssl x509 -in "$CERT" -pubkey -noout | sha256sum)" ]]'
okif 'valid for 90 days (more than 89, less than 91)' 'openssl x509 -in "$CERT" -noout -checkend $((89 * 86400)) >/dev/null && ! openssl x509 -in "$CERT" -noout -checkend $((91 * 86400)) >/dev/null'
BC=$(cert_ext "$ID" basicConstraints)
KU=$(cert_ext "$ID" keyUsage)
NC=$(cert_ext "$ID" nameConstraints)
okif 'basicConstraints is critical, CA:TRUE, pathlen:0' 'grep -q "critical" <<<"$BC" && grep -q "CA:TRUE, pathlen:0" <<<"$BC"'
okif 'keyUsage is critical, certificate and CRL signing only' 'grep -q "critical" <<<"$KU" && grep -qx " *Certificate Sign, CRL Sign" <<<"$KU"'
okif 'nameConstraints are critical' 'grep -q "critical" <<<"$NC"'
okif 'the permitted names are exactly the allowlist' '[[ $(sed -n "s/^ *DNS://p" <<<"$NC" | sort | tr "\n" " ") == "files.pythonhosted.org nodejs.org registry.npmjs.org " ]]'
okif 'there are no excluded names and no other name types' '! grep -qE "Excluded|IP:|email:|URI:" <<<"$NC"'
WANT_HOSTS=$'files.pythonhosted.org\nnodejs.org\nregistry.npmjs.org'
okif 'the generation keeps the normalised allowlist' '[[ $(cat "$C/base/gen/$ID/hosts.txt") == "$WANT_HOSTS" ]]'
okif 'key 0640, certificate 0644, directory 0750' '[[ $(stat -c %a "$C/base/gen/$ID/ca.key") == 640 && $(stat -c %a "$CERT") == 644 && $(stat -c %a "$C/base/gen/$ID") == 750 ]]'
okif 'trust/ holds exactly the certificate, world-readable' '[[ $(ls "$C/base/trust") == "$ID.crt" && $(stat -c %a "$C/base/trust/$ID.crt") == 644 ]] && cmp -s "$CERT" "$C/base/trust/$ID.crt"'
okif 'no scratch directory is left behind' '[[ -z $(ls -A "$C/base/gen" | grep -v "^$ID\$" || true) ]]'
okif 'the first issue never touches Docker' '! grep -q "^docker" "$C/calls"'
okif 'with no proxy unit installed there is no systemctl stop or start' '! grep -qE "systemctl (stop|start)" "$C/calls"'
okif 'a leaf for an allowlisted host verifies' 'leaf_verifies nodejs.org'
okif 'a subdomain of a listed host verifies (a name constraint covers subdomains)' 'leaf_verifies cdn.nodejs.org'
okif 'a leaf for github.com is rejected: permitted subtree violation' 'rejected github.com'
okif 'a leaf for another host is rejected' 'rejected example.com'
okif 'a look-alike suffix host is rejected' 'rejected nodejs.org.evil.example'
okif 'a look-alike prefix host is rejected' 'rejected evilnodejs.org'
ca status
okif 'status shows the active CA as current and nothing staged' 'out_has "allowlist current" && out_has "staged:    none"'
okif 'status never prints key material' '! grep -qE "PRIVATE|BEGIN|MII" <<<"$out"'
: >"$C/calls"
CAENV=()
ca auto
okif 'a second run changes nothing' '[[ $rc == 0 && $(aid) == "$ID" && $(ntrust) == 1 ]]'
okif 'and touches neither Docker nor systemd' '[[ ! -s $C/calls ]]'
printf '# reordered, commented\nnodejs.org\n\nfiles.pythonhosted.org\nregistry.npmjs.org\n' >"$C/hosts.txt"
ca auto
okif 'reordering or commenting the allowlist does not start a rotation' '[[ -z $(sid) && $(ntrust) == 1 ]]'

# allowlist change: stage, wait, activate, clean up
set_hosts "${H4[@]}"
ca status
okif 'status flags the changed allowlist and plans to stage' 'out_has "allowlist CHANGED" && out_has "next:      stage"'
ca auto
OLD=$ID
NEW=$(sid)
okif 'a changed allowlist stages a new CA, the active one stays' '[[ $rc == 0 && -n $NEW && $NEW != "$OLD" && $(aid) == "$OLD" ]]'
okif 'both certificates are in trust/' '[[ $(ntrust) == 2 && -f $C/base/trust/$OLD.crt && -f $C/base/trust/$NEW.crt ]]'
okif 'the staged CA permits the new host, the active one does not' 'cert_ext "$NEW" nameConstraints | grep -q static.rust-lang.org && ! cert_ext "$OLD" nameConstraints | grep -q static.rust-lang.org'
okif 'a leaf for the new host verifies against the staged CA' 'leaf_verifies static.rust-lang.org "$NEW"'
okif 'and is rejected by the active CA' 'rejected static.rust-lang.org "$OLD"'
ca auto
okif 'an immediate second run only waits' '[[ $rc == 0 && $(aid) == "$OLD" ]] && out_has "wait"'
CAENV=("CA_NOW=$((NOW + 23 * 3600))")
ca auto
okif 'after 23 h it still waits' '[[ $rc == 0 && $(aid) == "$OLD" ]] && out_has "wait"'
ca activate
okif 'activate by hand before 24 h is refused and points to --force' '[[ $rc == 1 && $(aid) == "$OLD" ]] && out_has -- "--force"'
: >"$C/calls"
CAENV=("CA_NOW=$((NOW + 25 * 3600))")
ca auto
okif 'after 25 h the staged CA is activated' '[[ $rc == 0 && $(aid) == "$NEW" && -z $(sid) ]]'
okif 'the activation does not touch Docker' '! grep -q "^docker" "$C/calls"'
okif 'the old certificate stays in trust/ for now' '[[ $(ntrust) == 2 ]]'
okif 'the activated generation records when' 'grep -q "^ACTIVATED_AT=" "$C/base/gen/$NEW/meta"'
ca auto
okif 'the next run cleans up: old certificate out of trust/, old key deleted' '[[ $(ntrust) == 1 && $(ngen) == 1 && ! -e $C/base/gen/$OLD && -f $C/base/trust/$NEW.crt ]]'
ca auto
okif 'then the rotation is finished' '[[ $rc == 0 ]] && out_has "none"'

# activation with the proxy unit installed
ID=$(aid)
set_hosts "${H4[@]}" proxy.golang.org
CAENV=("CA_NOW=$NOW")
ca auto
CAENV=("CA_NOW=$((NOW + 25 * 3600))")
: >"$C/state/unit"
: >"$C/state/active"
: >"$C/calls"
ca auto
STOP=$(calls_line 'systemctl stop runners-proxy.service')
START=$(calls_line 'systemctl start runners-proxy.service')
okif 'with the proxy running: stop, then start' '[[ -n $STOP && -n $START && $STOP -lt $START ]]'
okif 'the proxy runs again and the CA changed' '[[ -f $C/state/active && $(aid) != "$ID" ]]'
ca auto
rm -f "$C/state/active"
set_hosts "${H4[@]}"
CAENV=("CA_NOW=$NOW")
ca auto
CAENV=("CA_NOW=$((NOW + 25 * 3600))")
: >"$C/calls"
ca auto
okif 'a proxy that an admin stopped stays stopped, and is not stopped again' '[[ ! -f $C/state/active ]] && ! grep -qE "systemctl (start|stop)" "$C/calls"'

# failures during activation change nothing
ca auto
ID=$(aid)
set_hosts "${H4[@]}" repo.maven.apache.org
CAENV=("CA_NOW=$NOW")
ca auto
STAGED=$(sid)
: >"$C/state/active"
: >"$C/state/unit"
CAENV=("CA_NOW=$((NOW + 25 * 3600))" STOP_RC=1)
: >"$C/calls"
ca auto
okif 'a proxy that cannot be stopped aborts the activation (exit 1)' '[[ $rc == 1 ]] && out_has "nothing was changed"'
okif 'the active and staged CA are unchanged' '[[ $(aid) == "$ID" && $(sid) == "$STAGED" ]]'
okif 'the proxy is still running' '[[ -f $C/state/active ]]'
CAENV=("CA_NOW=$((NOW + 25 * 3600))")
ca auto
okif 'the next run succeeds once the fault is gone' '[[ $rc == 0 && $(aid) == "$STAGED" ]]'
ca auto

# the allowlist changes again while a CA is staged
set_hosts "${H4[@]}" repo.maven.apache.org proxy.golang.org
CAENV=("CA_NOW=$NOW")
ca auto
FIRST=$(sid)
set_hosts "${H4[@]}" repo.maven.apache.org
ca auto
SECOND=$(sid)
okif 'a second change restages and drops the earlier staged CA' '[[ -n $SECOND && $SECOND != "$FIRST" && ! -e $C/base/gen/$FIRST && ! -e $C/base/trust/$FIRST.crt && $(ntrust) == 2 ]]'
ca activate --force
okif 'activate --force (a dry run) works before 24 h' '[[ $rc == 0 && $(aid) == "$SECOND" ]]'
ca cleanup
okif 'cleanup by hand removes the retired CA' '[[ $(ntrust) == 1 && $(ngen) == 1 ]]'
mkdir -p "$C/base/gen/.new.junk"
ca cleanup
okif 'cleanup also removes an interrupted issue' '[[ ! -e $C/base/gen/.new.junk ]]'

# expiry
ca_reset
ca auto
OLD=$(aid)
CAENV=("CA_NOW=$((NOW + 59 * 86400))")
ca auto
okif 'with more than 30 days left nothing starts' '[[ -z $(sid) ]]'
CAENV=("CA_NOW=$((NOW + 61 * 86400))")
ca auto
okif 'with less than 30 days left a new CA is staged' '[[ -n $(sid) && $(aid) == "$OLD" ]] && out_has "expires in"'
ca_reset
CAENV=(CA_DAYS=1)
ca auto
OLD=$(aid)
CAENV=("CA_NOW=$NOW")
ca auto
STAGED=$(sid)
okif 'a CA that expires soon stages its successor' '[[ -n $STAGED && $(aid) == "$OLD" ]]'
CAENV=("CA_NOW=$((NOW + 3 * 3600))" CA_MIN_STAGE_SEC=999999999)
ca auto
okif 'the successor waits while the old CA is still valid' '[[ $(aid) == "$OLD" ]] && out_has "wait"'
CAENV=("CA_NOW=$((NOW + 2 * 86400))" CA_MIN_STAGE_SEC=999999999)
ca auto
okif 'once the active CA has expired the staged one takes over at once' '[[ $(aid) == "$STAGED" ]] && out_has "takeover"'
ca_reset
CAENV=(CA_DAYS=1)
ca auto
OLD=$(aid)
CAENV=("CA_NOW=$((NOW + 2 * 86400))")
ca auto
okif 'an expired CA with nothing staged is reissued and activated at once' '[[ $(aid) != "$OLD" && -z $(sid) && $(ntrust) == 2 ]] && out_has "reissue"'
ca auto
okif 'and the expired one is cleaned up on the next run' '[[ $(ntrust) == 1 && $(ngen) == 1 ]]'

# explicit stage with an active CA, and the lock
ca_reset
ca auto
OLD=$(aid)
ca stage
okif 'stage with an active CA only stages' '[[ $(aid) == "$OLD" && -n $(sid) && $(ntrust) == 2 ]]'
flock "$C/base/.lock" sleep 3 &
LOCKER=$!
sleep 0.5
ca auto
okif 'a run while another holds the lock fails (exit 1)' '[[ $rc == 1 ]] && out_has "another run"'
kill "$LOCKER" 2>/dev/null || true
wait "$LOCKER" 2>/dev/null || true


# --- proxy/sslcrtd-leaf.sh ---------------------------------------------------------------------
echo 'proxy/sslcrtd-leaf.sh (real openssl, a CA issued by ca-rotate.sh)'
LEAF=$ROOT/proxy/sslcrtd-leaf.sh
ca_reset
ca auto
GEN=$(readlink -f "$C/base/active")
LHOSTS=$GEN/hosts.txt
LD=$T/leaf
mkdir -p "$LD"
EOM=$'\001'

# Requests as Squid frames them: header "new_certificate <len> host=<name>", then the rest of the body
# (Sign, SignHash, CA certificate and key), the length counting from "host=" to the end of the key.
body_for() { # body_for HOST [SIGN [CERT [KEY]]]
  printf 'host=%s\nSign=%s\nSignHash=SHA256\n%s%s' "$1" "${2-signTrusted}" "$(cat "${3:-$GEN/ca.pem}")" $'\n'
  cat "${4:-$GEN/ca.key}"
}
req_for() { # req_for HOST [SIGN [CERT [KEY]]]: one complete request
  local b
  b=$(body_for "$@"; printf x)
  b=${b%x}
  printf 'new_certificate %d %s\n' "${#b}" "$b"
}
# lh [VAR=value ...]: run the helper with stdin from the file $LD/in; $LD/out, $LD/err, rc
lh() {
  rc=0
  (cd "$LD" && env "SSLCRTD_ALLOWLIST=$LHOSTS" "TMPDIR=$LD/tmp" "$@" "$LEAF" <"$LD/in" >"$LD/out" 2>"$LD/err") || rc=$?
}
mkdir -p "$LD/tmp"
reply() { # reply N: the N-th reply (1-based) of $LD/out
  awk -v n="$1" 'BEGIN { RS = "\001" } NR == n { printf "%s", $0 }' "$LD/out"
}
issue() { # issue HOST [args of req_for]: one request; reply 1 in $REPLY, leaf in $LD/leaf.pem and $LD/leaf.key
  req_for "$@" >"$LD/in"
  lh
  REPLY=$(reply 1)
  : >"$LD/leaf.pem"
  : >"$LD/leaf.key"
  if [[ $REPLY == "OK "* ]]; then
    local pem=${REPLY#OK * }
    printf "%s\n" "$pem" | awk "/BEGIN CERTIFICATE/ { p = 1 } p { print } /END CERTIFICATE/ { exit }" >"$LD/leaf.pem"
    printf "%s\n" "$pem" | awk "/BEGIN PRIVATE KEY/ { p = 1 } p { print } /END PRIVATE KEY/ { exit }" >"$LD/leaf.key"
  fi
}

issue registry.npmjs.org
okif 'a request for an allowlisted host gets OK' '[[ $rc == 0 && $REPLY == "OK "* ]]'
okif 'the reply ends with the \001 terminator' '[[ $(tail -c 1 "$LD/out" | od -An -c | tr -d " ") == 001 ]]'
LEN=$(sed -n '1s/^OK \([0-9]*\) .*/\1/p' "$LD/out")
BODYLEN=$(awk 'BEGIN { RS = "\001" } NR == 1 { sub(/^OK [0-9]+ /, ""); printf "%d", length($0) }' "$LD/out")
okif 'the length field counts the certificate and key that follow it' '[[ $LEN == "$BODYLEN" ]]'
okif 'one certificate and one private key in the reply' '[[ $(grep -c "BEGIN CERTIFICATE" "$LD/out") == 1 && $(grep -c "BEGIN PRIVATE KEY" "$LD/out") == 1 ]]'
okif 'the helper logs the host and nothing else' '[[ $(<"$LD/err") == "sslcrtd-leaf: issued a certificate for registry.npmjs.org" ]]'
okif 'no key material on stderr' '! grep -q "PRIVATE KEY" "$LD/err"'
okif 'the helper wrote no file' '[[ -z $(find "$LD/tmp" -type f) && $(ls "$LD" | sort | tr "\n" " ") == "err in leaf.key leaf.pem out tmp " ]]'

LCERT=$LD/leaf.pem
LX=$(openssl x509 -in "$LCERT" -noout -text)
okif 'basicConstraints is critical, CA:FALSE' 'grep -A1 "Basic Constraints: critical" <<<"$LX" | grep -q "CA:FALSE"'
okif 'keyUsage is critical, digitalSignature only' 'grep -A1 "Key Usage: critical" <<<"$LX" | grep -qx " *Digital Signature"'
okif 'extendedKeyUsage is serverAuth only' 'grep -A1 "Extended Key Usage" <<<"$LX" | grep -qx " *TLS Web Server Authentication"'
okif 'the Authority Key Identifier is present and is the CA key identifier' '[[ -n $(openssl x509 -in "$LCERT" -noout -ext authorityKeyIdentifier | sed -n "2p" | tr -d " ") && $(openssl x509 -in "$LCERT" -noout -ext authorityKeyIdentifier | sed -n "2p" | tr -d " ") == "$(openssl x509 -in "$GEN/ca.pem" -noout -ext subjectKeyIdentifier | sed -n "2p" | tr -d " ")" ]]'
okif 'a Subject Key Identifier is present' 'openssl x509 -in "$LCERT" -noout -ext subjectKeyIdentifier | grep -q :'
okif 'the only subject alternative name is the host' '[[ $(openssl x509 -in "$LCERT" -noout -ext subjectAltName | sed -n "2,\$p" | tr -d " \n") == "DNS:registry.npmjs.org" ]]'
okif 'the subject is CN=host' '[[ $(openssl x509 -in "$LCERT" -noout -subject -nameopt RFC2253) == "subject=CN=registry.npmjs.org" ]]'
okif 'the issuer is the CA subject' '[[ $(openssl x509 -in "$LCERT" -noout -issuer) == "issuer=$(openssl x509 -in "$GEN/ca.pem" -noout -subject | sed "s/^subject=//")" ]]'
okif 'the leaf key is EC P-256 and belongs to the certificate' '[[ $(openssl pkey -in "$LD/leaf.key" -text -noout | grep -c "prime256v1") == 1 && $(openssl pkey -in "$LD/leaf.key" -pubout | sha256sum) == "$(openssl x509 -in "$LCERT" -pubkey -noout | sha256sum)" ]]'
okif 'the leaf is valid exactly as long as the CA (not before .. not after)' '[[ $(openssl x509 -in "$LCERT" -noout -startdate) == "$(openssl x509 -in "$GEN/ca.pem" -noout -startdate)" && $(openssl x509 -in "$LCERT" -noout -enddate) == "$(openssl x509 -in "$GEN/ca.pem" -noout -enddate)" ]]'
okif 'it verifies against the CA in strict mode for server use and for its name' 'openssl verify -x509_strict -purpose sslserver -verify_hostname registry.npmjs.org -CAfile "$GEN/ca.pem" "$LCERT" >/dev/null'
okif 'and not for another name' '! openssl verify -x509_strict -purpose sslserver -verify_hostname nodejs.org -CAfile "$GEN/ca.pem" "$LCERT" >/dev/null 2>&1'
SER1=$(openssl x509 -in "$LCERT" -noout -serial)
issue registry.npmjs.org
okif 'a second certificate for the same host has another serial' '[[ $(openssl x509 -in "$LD/leaf.pem" -noout -serial) != "$SER1" ]]'

okif 'every allowlisted host gets a strictly verifying leaf' 'bad=""; while read -r h; do [[ -z $h || $h == "#"* ]] && continue; issue "$h"; openssl verify -x509_strict -purpose sslserver -verify_hostname "$h" -CAfile "$GEN/ca.pem" "$LD/leaf.pem" >/dev/null 2>&1 || bad+=" $h"; done <"$LHOSTS"; [[ -z $bad ]]'
issue NODEJS.ORG
okif 'an upper-case host is served as lower case' '[[ $REPLY == "OK "* && $(openssl x509 -in "$LD/leaf.pem" -noout -ext subjectAltName | sed -n 2p | tr -d " ") == "DNS:nodejs.org" ]]'

# --- refusals: an ERR reply, no certificate, the loop goes on ---
errcase() { # errcase DESC HOST [args of req_for]
  local desc=$1
  shift
  issue "$@"
  okif "$desc" '[[ $rc == 0 && $REPLY == "ERR "* && $REPLY != *BEGIN* && $REPLY != *KEY* ]]'
}
errcase 'a host that is not on the allowlist is refused' example.com
errcase 'a sub-domain of an allowed host is refused (exact names only)' www.nodejs.org
errcase 'a wildcard name is refused' '*.nodejs.org'
errcase 'a name with a space is refused' 'nodejs.org evil.com'
errcase 'a name with a slash is refused' 'nodejs.org/x'
errcase 'a name with a comma is refused' 'nodejs.org,evil.com'
errcase 'a name with a trailing dot is refused' 'nodejs.org.'
errcase 'a name with a leading hyphen is refused' '-nodejs.org'
errcase 'an empty name is refused' ''
errcase 'an over-long name is refused' "$(printf 'a%.0s' {1..70}).nodejs.org"
errcase 'Sign=signUntrusted is refused' nodejs.org signUntrusted
errcase 'Sign=signSelf is refused' nodejs.org signSelf
errcase 'a missing Sign line is refused' nodejs.org ''
printf 'garbage\n' >"$LD/bad.pem"
errcase 'a request without a CA certificate is refused' nodejs.org signTrusted "$LD/bad.pem"
errcase 'a request without a CA key is refused' nodejs.org signTrusted "$GEN/ca.pem" "$LD/bad.pem"
{ echo '-----BEGIN CERTIFICATE-----'; echo 'bm90IGEgY2VydGlmaWNhdGU='; echo '-----END CERTIFICATE-----'; } >"$LD/junk-cert.pem"
errcase 'a certificate that is not one is refused' nodejs.org signTrusted "$LD/junk-cert.pem"
# a host that is on the allowlist file but outside the CA's name constraints
printf 'nodejs.org\nexample.com\n' >"$LD/wide.txt"
req_for example.com >"$LD/in"
lh "SSLCRTD_ALLOWLIST=$LD/wide.txt"
okif 'a host outside the CA name constraints is refused even if listed (strict self-check)' '[[ $(reply 1) == "ERR "* && $(reply 1) != *BEGIN* ]]'
okif 'and the refusal is logged without a certificate' 'grep -q "refused example.com" "$LD/err" && ! grep -q "PRIVATE KEY" "$LD/err"'
# a CA that cannot be used: no key identifier
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=no skid' -keyout "$LD/nk.key" -out "$LD/nk.pem" \
  -addext 'basicConstraints=critical,CA:TRUE' -addext 'subjectKeyIdentifier=none' 2>/dev/null
okif 'the test CA without a key identifier is really without one' '! openssl x509 -in "$LD/nk.pem" -noout -ext subjectKeyIdentifier 2>/dev/null | grep -q :'
errcase 'a CA without a key identifier is refused (no leaf without an AKI)' nodejs.org signTrusted "$LD/nk.pem" "$LD/nk.key"

# a CA that only strict verification rejects: basicConstraints not marked critical
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=lax ca' -keyout "$LD/lax.key" -out "$LD/lax.pem" \
  -addext 'basicConstraints=CA:TRUE' -addext 'keyUsage=critical,keyCertSign' 2>/dev/null
printf 'nodejs.org\n' >"$LD/one.txt"
req_for nodejs.org signTrusted "$LD/lax.pem" "$LD/lax.key" >"$LD/in"
lh "SSLCRTD_ALLOWLIST=$LD/one.txt"
okif 'a CA that fails strict verification gets no leaf (the self-check is strict)' '[[ $(reply 1) == "ERR "* && $(reply 1) != *BEGIN* ]]'

# --- protocol ---
{ req_for nodejs.org; req_for example.com; req_for registry.npmjs.org; } >"$LD/in"
lh
okif 'three requests in one stream give three replies in order' '[[ $(reply 1) == "OK "* && $(reply 2) == "ERR "* && $(reply 3) == "OK "* && -z $(reply 4) && $rc == 0 ]]'
okif 'an ERR in the middle does not stop the helper' '[[ $(grep -c "BEGIN CERTIFICATE" "$LD/out") == 2 ]]'
: >"$LD/in"
lh
okif 'end of input ends the helper cleanly with no output' '[[ $rc == 0 && ! -s $LD/out ]]'
framing() { # framing DESC INPUT: the helper exits 1 and says nothing on stdout
  printf '%b' "$2" >"$LD/in"
  lh
  okif "$1" '[[ $rc == 1 && ! -s $LD/out ]]'
}
framing 'an unknown request code ends the helper (exit 1)' 'other_request 5 host=a\n\n'
framing 'a non-numeric length ends the helper' 'new_certificate xx host=nodejs.org\n\n'
framing 'a length over the limit ends the helper' 'new_certificate 999999 host=nodejs.org\n\n'
framing 'a length shorter than the header ends the helper' 'new_certificate 3 host=nodejs.org\n\n'
framing 'a truncated body ends the helper' 'new_certificate 500 host=nodejs.org\nSign=signTrusted\n'
framing 'a header without a length ends the helper' 'new_certificate\n'
req_for nodejs.org | head -c 1000 >"$LD/in"
lh
okif 'a request cut off in the middle of the CA certificate ends the helper' '[[ $rc == 1 && ! -s $LD/out ]]'
okif 'the CA key and the request are not in anything the helper printed on a failure' '! grep -q "PRIVATE KEY" "$LD/err" "$LD/out"'
{ printf 'new_certificate 70000 host=nodejs.org\n'; head -c 70000 /dev/zero | tr '\0' a; printf '\n'; } >"$LD/in"
lh
okif 'a body over the size limit is refused before it is read (exit 1, no reply)' '[[ $rc == 1 && ! -s $LD/out ]] && grep -q "over the limit" "$LD/err"'
# --- proxy/proxy-stats.sh ----------------------------------------------------------------------
echo 'proxy/proxy-stats.sh (log lines in Squid native format, from a file or standard input)'
STATS=$ROOT/proxy/proxy-stats.sh
SD=$T/stats; mkdir -p "$SD"
C=172.31.0.3
{
  printf '1797448800.100 10 %s NONE_NONE/200 0 CONNECT nodejs.org:443 - HIER_NONE/- -\n' "$C"
  printf '1797448800.200 100 %s TCP_MISS/200 1000 GET https://nodejs.org/dist/a.tar.xz?sig=SECRETSIG - HIER_DIRECT/1.2.3.4 application/x\n' "$C"
  printf '1797448801.200 5 %s TCP_MEM_HIT/200 1000 GET https://nodejs.org/dist/a.tar.xz?sig=SECRETSIG - HIER_NONE/- application/x\n' "$C"
  printf '1797448802.200 5 %s TCP_HIT/200 500 GET https://registry.npmjs.org/left-pad/-/left-pad-1.3.0.tgz - HIER_NONE/- application/x\n' "$C"
  printf '1797448802.300 30 %s TCP_REFRESH_UNMODIFIED/304 300 GET https://registry.npmjs.org/left-pad - HIER_DIRECT/1.2.3.4 -\n' "$C"
  printf '1797448802.400 30 %s TCP_REFRESH_MODIFIED/200 700 GET https://registry.npmjs.org/other - HIER_DIRECT/1.2.3.4 -\n' "$C"
  printf '1797448803.000 30 %s TCP_MISS/503 400 GET https://proxy.golang.org/x - HIER_DIRECT/1.2.3.4 -\n' "$C"
  printf '1797448804.000 0 %s TCP_DENIED/403 3354 GET http://example.com:8080/ - HIER_NONE/- text/html\n' "$C"
  printf '1797448804.100 3 %s TCP_DENIED/200 0 CONNECT example.com:8443 - HIER_NONE/- -\n' "$C"
  printf '1797448805.000 57 %s TCP_TUNNEL/200 6504 CONNECT Example.COM:443 - HIER_DIRECT/1.2.3.4 -\n' "$C"
  printf '1797448805.100 57 %s TCP_TUNNEL/200 1000 CONNECT private.internal.example:443 - HIER_DIRECT/10.9.9.9 -\n' "$C"
  printf '1797448806.000 9 %s TCP_HIT_ABORTED/200 100 GET https://nodejs.org/x - HIER_NONE/- -\n' "$C"
  printf 'sslcrtd-leaf: issued a certificate for nodejs.org\n'
  printf '2026/12/16 19:20:19| WARNING: use of override-expire violates HTTP\n'
  printf '    Took 0.03 seconds (0.00 objects/sec).\n'
  printf '1797448807.000 1 %s TCP_MISS/200 notanumber GET https://x.example/ - - -\n' "$C"
  printf '1797448807.000 1 %s TCP_MISS/200\n' "$C"
} >"$SD/log"
kv() { "$STATS" --file "$SD/log" --kv | grep "^$1=" | cut -d= -f2; }
rep() { "$STATS" --file "$SD/log" "$@"; }

check 'requests: every decrypted or plain request, not CONNECT or other lines' bash -c "[[ \$('$STATS' --file '$SD/log' --kv | grep '^requests=') == requests=8 ]]"
check 'hits: TCP_MEM_HIT, TCP_HIT, TCP_REFRESH_UNMODIFIED and an aborted hit' bash -c "[[ \$('$STATS' --file '$SD/log' --kv | grep '^hits=') == hits=4 ]]"
check 'misses: TCP_MISS, TCP_REFRESH_MODIFIED and a 503' bash -c "[[ \$('$STATS' --file '$SD/log' --kv | grep '^misses=') == misses=3 ]]"
check 'refused requests are counted apart from misses' bash -c "[[ \$('$STATS' --file '$SD/log' --kv | grep '^refused=') == refused=1 ]]"
check 'a 5xx miss is counted as a server error' bash -c "[[ \$('$STATS' --file '$SD/log' --kv | grep '^errors=') == errors=1 ]]"
check 'bytes to clients and bytes served from the cache' bash -c "o=\$('$STATS' --file '$SD/log' --kv); grep -qx bytes=7354 <<<\"\$o\" && grep -qx bytes_hit=1900 <<<\"\$o\""
check 'tunnelled connections and their bytes' bash -c "o=\$('$STATS' --file '$SD/log' --kv); grep -qx tunnelled=2 <<<\"\$o\" && grep -qx tunnelled_bytes=7504 <<<\"\$o\""
check 'a CONNECT that was decrypted is an intercepted connection, a refused one is refused' bash -c "o=\$('$STATS' --file '$SD/log' --kv); grep -qx intercepted=1 <<<\"\$o\" && grep -qx refused_connect=1 <<<\"\$o\""
check 'standard input works like a file' bash -c "[[ \$('$STATS' --file - --kv <'$SD/log' | grep '^requests=') == requests=8 ]]"
check 'the report shows the hit ratio of the cacheable requests (4 of 7)' bash -c "'$STATS' --file '$SD/log' | grep -q '57.1 % of 7 cacheable'"
check 'the host table lists nodejs.org with 3 requests, 2 hits' bash -c "'$STATS' --file '$SD/log' | grep -qE '^ +nodejs\.org +3 +2 '"
check 'hosts are sorted by bytes (nodejs.org before registry.npmjs.org)' bash -c "[[ \$('$STATS' --file '$SD/log' | grep -nE '^ +(nodejs\.org|registry\.npmjs\.org) ' | head -n1) == *nodejs.org* ]]"
check '--top 1 lists one host' bash -c "[[ \$('$STATS' --file '$SD/log' --top 1 | awk '/^  host / { t = 1; next } t && /^\$/ { exit } t { n++ } END { print n }') == 1 ]]"
check 'a query string or a path never appears in the report' bash -c "! '$STATS' --file '$SD/log' --tunnelled | grep -qE 'SECRETSIG|a\.tar\.xz|left-pad'"
check 'tunnelled hosts are not listed without --tunnelled' bash -c "! '$STATS' --file '$SD/log' | grep -q 'private.internal.example'"
check 'with --tunnelled they are listed, host names lower-cased' bash -c "'$STATS' --file '$SD/log' --tunnelled | grep -q 'private.internal.example' && '$STATS' --file '$SD/log' --tunnelled | grep -qE '^ +example\.com +1 '"
: >"$SD/empty"
check 'an empty log: all counters zero, and the report says so' bash -c "[[ \$('$STATS' --file '$SD/empty' --kv | grep '^requests=') == requests=0 ]] && '$STATS' --file '$SD/empty' | grep -q 'No access log lines'"
check 'a log with only Squid messages counts nothing' bash -c "printf 'proxy: starting squid\n2026/12/16 19:20:19| WARNING: x\n' | '$STATS' --file - --kv | grep -qx requests=0"
check 'a bad --top is refused (exit 2)' bash -c "'$STATS' --file '$SD/log' --top x 2>/dev/null; [[ \$? == 2 ]]"
check 'an unknown argument is refused (exit 2)' bash -c "'$STATS' --bogus 2>/dev/null; [[ \$? == 2 ]]"
check 'a missing file is an error' bash -c "! '$STATS' --file '$SD/nothing' >/dev/null 2>&1"

# The journal path, with a stub journalctl: the unit, the window and the output format are what the script asks for.
mkdir -p "$SD/bin"
cat >"$SD/bin/journalctl" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >"$SD/jargs"
cat "$SD/log"
STUB
chmod +x "$SD/bin/journalctl"
check 'the journal is read for runners-proxy.service with the default window of 24 hours' bash -c "PATH='$SD/bin':\$PATH '$STATS' --kv | grep -qx requests=8 && grep -q -- '-u runners-proxy.service' '$SD/jargs' && grep -q -- '--since 24 hours ago' '$SD/jargs' && grep -q -- '-o cat' '$SD/jargs'"
check '--since and --until are passed on' bash -c "PATH='$SD/bin':\$PATH '$STATS' --kv --since '2 hours ago' --until '1 hour ago' >/dev/null && grep -q -- '--since 2 hours ago --until 1 hour ago' '$SD/jargs'"
echo
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
((FAIL == 0))
