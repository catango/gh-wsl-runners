#!/usr/bin/env bash
# Smoke test of the caching proxy image, used by proxy-image-check.yml (PRs) and
# proxy-image-build.yml (before attesting). Needs a Docker daemon and internet access.
# Usage: scripts/smoke-proxy-image.sh IMAGE
#
# What it proves, with a throwaway CA issued here by proxy/ca-rotate.sh (the real, name-constrained
# CA code, on a temporary directory with stub docker and systemctl; never a real CA; deleted on exit):
#   - the rendered Squid configuration parses (`entrypoint.sh check`), the process runs as UID 13
#   - the hardened container (read-only root, no capabilities, tmpfs for /run/squid) starts on empty
#     volumes
#   - a client in 172.31.0.0/24 gets: every allowlisted HTTPS host decrypted with a leaf certificate
#     that verifies against the name-constrained CA (Squid must name only the requested host in the
#     leaf: copying the origin's alternative names breaks the constraints), another host tunnelled
#     with its real certificate, cache hits for a package tarball, no caching of a request that
#     carries an Authorization header, refusal of other ports, and on storage.googleapis.com (a host
#     that serves every Cloud Storage bucket) a stored Chrome for Testing archive but no stored object of
#     another bucket
set -euo pipefail

image=${1:?usage: smoke-proxy-image.sh IMAGE}
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SUBNET=${SMOKE_SUBNET:-172.31.0.0/24}
PROXY_IP=${SMOKE_PROXY_IP:-172.31.0.2}
suffix=$$
net=smoke-proxy-net-$suffix
name=smoke-proxy-$suffix
TMP=$(mktemp -d)

step() { printf '\n==> %s\n' "$*"; }
fail() {
  printf 'smoke test failed: %s\n' "$*" >&2
  exit 1
}
cleanup() {
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker volume rm -f "$name-cache" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  rm -rf "$TMP"
}
trap cleanup EXIT

# Throwaway CA from the real CA tooling: a name-constrained CA for the allowlist of this checkout.
# docker and systemctl are stubs, so nothing outside $TMP is touched. The generation directory is made
# world-readable on purpose: the proxy runs as UID 13 and the files belong to whoever runs this script
# (the real host uses root:13 0640).
mkdir -p "$TMP/stubs"
# shellcheck disable=SC2016  # the stub scripts are written out literally
printf '#!/bin/sh\ncase "$1 $2" in "volume inspect") exit 1;; esac\nexit 0\n' >"$TMP/stubs/docker"
# shellcheck disable=SC2016  # the stub scripts are written out literally
printf '#!/bin/sh\n[ "$1" = cat ] && exit 1\nexit 0\n' >"$TMP/stubs/systemctl"
chmod +x "$TMP/stubs/docker" "$TMP/stubs/systemctl"
cp "$ROOT/proxy/allowlist/hosts.txt" "$TMP/allowlist.txt"
env "PATH=$TMP/stubs:$PATH" "PROXY_CA_BASE=$TMP/ca-base" "PROXY_ALLOWLIST_FILE=$TMP/allowlist.txt" \
  CA_ALLOW_NONROOT=1 CA_RSA_BITS=2048 "$ROOT/proxy/ca-rotate.sh" auto >/dev/null
GEN=$(readlink -f "$TMP/ca-base/active")
chmod 0755 "$TMP" "$TMP/ca-base" "$TMP/ca-base/gen" "$GEN"
chmod 0644 "$GEN"/*

# The flags runners-proxy.sh uses (minus memory limits, which a small CI runner may not honour).
hardening=(--user 13:13 --read-only --cap-drop ALL --security-opt no-new-privileges
  --pids-limit 256 --tmpfs /run/squid:uid=13
  -e PROXY_CACHE_MB=200
  -v "$GEN:/etc/squid/ca:ro" -v "$GEN/hosts.txt:/etc/squid/allowlist/hosts.txt:ro")

step 'image contents'
docker run --rm --entrypoint bash "$image" -c '
  set -euo pipefail
  [ "$(id -u)" = 13 ]
  squid -v | head -1
  squid -v | grep -q -- "--with-openssl"
  test -x /usr/local/lib/squid/storeid-github-assets
  test -x /usr/lib/squid/security_file_certgen
  test -x /usr/local/lib/squid/sslcrtd-leaf
'

step 'entrypoint check: the rendered configuration parses (read-only root, no capabilities)'
docker run --rm "${hardening[@]}" "$image" check 2>&1 | tail -n 3

step 'start on empty volumes'
docker network create --subnet "$SUBNET" "$net" >/dev/null
docker run -d --name "$name" --network "$net" --ip "$PROXY_IP" "${hardening[@]}" \
  -v "$name-cache:/var/spool/squid" "$image" >/dev/null

# The client is a second container on the same network (so its address is inside 172.31.0.0/24),
# made from the same image with curl added from the Ubuntu archive. It runs the assertions.
step 'traffic through the proxy'
read -r -d '' client <<'EOF' || true
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null
apt-get install -y -qq --no-install-recommends curl >/dev/null
P="http://$1:3128"
ok() { printf '  ok   %s\n' "$*"; }
bad() { printf '  FAIL %s\n' "$*"; exit 1; }

# Squid is up once it answers at all (an allowed request, or a refusal).
for _ in $(seq 1 90); do
  if curl -s -o /dev/null --max-time 3 --proxy "$P" http://example.com/; then break; fi
  sleep 1
done
curl -s -o /dev/null --max-time 10 --proxy "$P" http://example.com/ || bad 'the proxy does not answer'
ok 'the proxy answers'

issuer() { curl -sv --max-time 60 --proxy "$P" "$@" -o /dev/null 2>&1 | sed -n 's/^\* *issuer: *//p' | head -n 1; }

i=$(issuer --cacert /ca/ca.pem https://nodejs.org/dist/index.json)
[[ $i == *'gh-runners proxy CA'* ]] || bad "nodejs.org (allowlisted): issuer is '$i', expected the local CA"
ok "allowlisted host is decrypted: issuer '$i'"

# Every allowlisted host: the leaf certificate must verify against the name-constrained CA. A leaf that
# names anything outside the allowlist (Squid copies the origin's alternative names when it mimics the
# origin certificate) fails here with "permitted subtree violation".
while read -r h; do
  [[ -n $h && $h != '#'* ]] || continue
  for attempt in 1 2 3; do
    rc=0
    err=$(curl -s -S --max-time 60 --proxy "$P" --cacert /ca/ca.pem -o /dev/null "https://$h/" 2>&1) || rc=$?
    ((rc == 0)) && break
    # 35, 52, 56: transient network trouble worth another try; 60 is a certificate failure: never retried
    ((rc == 60)) && break
    sleep 2
  done
  ((rc == 0)) || bad "$h: TLS through the proxy failed (curl exit $rc): $err"
  ok "$h: leaf certificate verifies against the name-constrained CA"
  # OpenSSL's strict mode is what Python 3.13+ applies by default (urllib, requests, httpx, aiohttp): it
  # needs an Authority Key Identifier on the leaf, which Squid's own certificate helper does not issue.
  s_out=$(echo | openssl s_client -connect "$h:443" -servername "$h" -proxy "$1:3128" -CAfile /ca/ca.pem \
    -verify_return_error -x509_strict -verify_hostname "$h" -purpose sslserver 2>&1) \
    || bad "$h: the leaf does not pass OpenSSL strict verification: $(grep -m1 -i 'verify error' <<<"$s_out")"
  grep -q 'Verification: OK' <<<"$s_out" || bad "$h: no 'Verification: OK' in the strict handshake"
  aki=$(echo | openssl s_client -connect "$h:443" -servername "$h" -proxy "$1:3128" 2>/dev/null | openssl x509 -noout -ext authorityKeyIdentifier 2>/dev/null | sed -n 2p)
  [[ -n $aki ]] || bad "$h: the leaf certificate has no Authority Key Identifier"
  ok "$h: the same leaf passes OpenSSL strict verification and carries an Authority Key Identifier"
done </hosts.txt

# Not example.com for this: its CDN resets TLS handshakes from some egress addresses.
i=$(issuer https://pypi.org/)
[[ -n $i && $i != *'gh-runners proxy CA'* ]] || bad "pypi.org: issuer is '${i:-none}', expected the real one"
ok "other host is tunnelled: issuer '$i'"

tgz=https://registry.npmjs.org/left-pad/-/left-pad-1.3.0.tgz
get() { curl -s --max-time 60 --proxy "$P" --cacert /ca/ca.pem "$@" -o /dev/null; }
# Squid sends no X-Cache header: the verdicts are read from the proxy's access log afterwards.
get "$tgz"
get "$tgz"
get -H 'Authorization: Bearer smoke-test-not-a-token' "$tgz"
get -H 'Authorization: Bearer smoke-test-not-a-token' "$tgz"
ok 'four tarball requests sent (two plain, two with an Authorization header)'

# storage.googleapis.com: decrypted, but only the versioned Chrome for Testing archives are stored.
# The driver archive of an old release is 8 MB and immutable. The same host also serves other public
# buckets and (not tested here) private ones: those must be answered but never stored.
# Squid unescapes the path before matching (seen here: an archive requested with %2f for a slash was a cache
# hit, and Cloud Storage serves the same object for it), so encoded forms need no live control; the pattern
# itself is tested in scripts/test-proxy.sh.
GCS=https://storage.googleapis.com
CFT=$GCS/chrome-for-testing-public/121.0.6167.85/linux64/chromedriver-linux64.zip
get "$CFT"
get "$CFT"
get -H 'Authorization: Bearer smoke-test-not-a-token' "$CFT"
get -H 'Authorization: Bearer smoke-test-not-a-token' "$CFT"
# another public bucket on the same host
OTHER=$GCS/chromium-browser-snapshots/Linux_x64/LAST_CHANGE
get "$OTHER"
get "$OTHER"
ok 'Cloud Storage requests sent (the archive twice plus twice with Authorization, another bucket twice)'

code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 --proxy "$P" http://example.com:8080/ || true)
[[ $code == 403 ]] || bad "port 8080 through the proxy: HTTP $code, expected 403"
ok 'a port other than 80/443 is refused (403)'
# A denied CONNECT is answered "200 Connection established" and the refusal comes as a 403 inside the
# bumped connection (Squid does that to be able to show an error page). Nothing is forwarded, and a
# verifying client fails TLS anyway: the local CA cannot sign for example.com (name constraints).
code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 20 --proxy "$P" --proxytunnel https://example.com:8443/ 2>/dev/null || true)
[[ $code == 403 ]] || bad "CONNECT to port 8443: inner HTTP $code, expected 403"
rc=0
curl -s -o /dev/null --max-time 20 --proxy "$P" --proxytunnel --cacert /ca/ca.pem https://example.com:8443/ 2>/dev/null || rc=$?
((rc == 60)) || bad "CONNECT to port 8443 with certificate verification: curl exit $rc, expected 60"
ok 'CONNECT to a port other than 443 is refused (403), and the local CA does not vouch for example.com'

# apt traffic: plain HTTP to a package mirror on the baked-in list.
D=http://deb.debian.org/debian
HELLO=$D/pool/main/h/hello/hello_2.10-3_amd64.deb
for i in 1 2; do
  curl -sf --max-time 90 --proxy "$P" -o /dev/null "$HELLO" || bad "plain HTTP request $i for a package from deb.debian.org failed"
done
for i in 3 4; do
  curl -s --max-time 90 --proxy "$P" -H 'Authorization: Bearer smoke' -o /dev/null "$HELLO" || true
done
curl -sf --max-time 90 --proxy "$P" -o /dev/null "$D/dists/stable/InRelease" || bad "plain HTTP request 1 for InRelease failed"
# apt asks for a revalidation of an index file it already has with Cache-Control: max-age=0.
curl -sf --max-time 90 --proxy "$P" -H 'Cache-Control: max-age=0' -o /dev/null "$D/dists/stable/InRelease" || bad "plain HTTP request 2 for InRelease failed"
for i in 1 2; do
  curl -s --max-time 30 --proxy "$P" -o /dev/null http://example.com/ || bad "plain HTTP request $i for example.com failed"
done
ok 'plain HTTP requests through the proxy answered (package, metadata, a host that is not a mirror)'
EOF
docker run --rm --network "$net" --user 0 --entrypoint bash \
  -v "$GEN/ca.pem:/ca/ca.pem:ro" -v "$GEN/hosts.txt:/hosts.txt:ro" "$image" -c "$client" _ "$PROXY_IP" \
  || {
    echo '--- proxy container log (last 30 lines)' >&2
    docker logs --tail 30 "$name" >&2 || true
    fail 'traffic checks'
  }

step 'access log: miss, then hit, and never a hit for requests with an Authorization header'
# One line per request: "<time> <ms> <client> <result>/<status> <bytes> GET <url> ...".
mapfile -t verdicts < <(docker logs "$name" 2>/dev/null | awk '$7 ~ /left-pad-1\.3\.0\.tgz$/ { split($4, r, "/"); print r[1] }')
printf '  verdicts in request order: %s\n' "${verdicts[*]:-none}"
((${#verdicts[@]} == 4)) || fail "expected 4 tarball lines in the access log, found ${#verdicts[@]}"
[[ ${verdicts[0]} == TCP_MISS ]] || fail "first request: ${verdicts[0]}, expected TCP_MISS"
[[ ${verdicts[1]} == TCP_HIT || ${verdicts[1]} == TCP_MEM_HIT ]] || fail "second request: ${verdicts[1]}, expected a cache hit"
for i in 2 3; do
  [[ ${verdicts[i]} != *HIT* ]] || fail "request $((i + 1)) carried an Authorization header and was a ${verdicts[i]}"
done

step 'access log, apt traffic over plain HTTP: packages are cached, metadata is revalidated, nothing else is cached'
# verdicts_for PATTERN: the proxy's verdict for each request whose URL ends with PATTERN, in order
verdicts_for() { docker logs "$name" 2>/dev/null | awk -v p="$1" '$7 ~ p { split($4, r, "/"); print r[1] }'; }
mapfile -t verdicts < <(verdicts_for 'hello_2\\.10-3_amd64\\.deb$')
printf '  package verdicts (two plain, two with Authorization): %s\n' "${verdicts[*]:-none}"
((${#verdicts[@]} == 4)) || fail "expected 4 package lines in the access log, found ${#verdicts[@]}"
[[ ${verdicts[0]} == TCP_MISS ]] || fail "first package request: ${verdicts[0]}, expected TCP_MISS"
[[ ${verdicts[1]} == TCP_HIT || ${verdicts[1]} == TCP_MEM_HIT ]] || fail "second package request: ${verdicts[1]}, expected a cache hit"
for i in 2 3; do
  [[ ${verdicts[i]} != *HIT* ]] || fail "package request $((i + 1)) carried an Authorization header and was a ${verdicts[i]}"
done
mapfile -t verdicts < <(verdicts_for '/dists/stable/InRelease$')
printf '  InRelease verdicts (a plain request, then one with Cache-Control: max-age=0, as apt sends): %s\n' "${verdicts[*]:-none}"
((${#verdicts[@]} == 2)) || fail "expected 2 InRelease lines in the access log, found ${#verdicts[@]}"
[[ ${verdicts[0]} == TCP_MISS ]] || fail "first InRelease request: ${verdicts[0]}, expected TCP_MISS"
[[ ${verdicts[1]} == TCP_REFRESH_UNMODIFIED || ${verdicts[1]} == TCP_REFRESH_MODIFIED || ${verdicts[1]} == TCP_MISS ]] \
  || fail "the InRelease request with max-age=0 was answered without asking the mirror: ${verdicts[1]}"
mapfile -t verdicts < <(docker logs "$name" 2>/dev/null | awk '$7 == "http://example.com/" { split($4, r, "/"); print r[1] }')
printf '  verdicts for plain http://example.com/ (not a mirror): %s\n' "${verdicts[*]:-none}"
((${#verdicts[@]} >= 2)) || fail 'expected the example.com requests in the access log'
for v in "${verdicts[@]}"; do
  [[ $v != *HIT* ]] || fail "a plain HTTP request to a host outside the mirror list was a $v"
done

step 'access log, Cloud Storage: only the Chrome for Testing archive is stored'
mapfile -t verdicts < <(verdicts_for 'linux64/chromedriver-linux64\\.zip$')
printf '  archive verdicts (two plain, two with Authorization): %s\n' "${verdicts[*]:-none}"
((${#verdicts[@]} == 4)) || fail "expected 4 archive lines in the access log, found ${#verdicts[@]}"
[[ ${verdicts[0]} == TCP_MISS ]] || fail "first archive request: ${verdicts[0]}, expected TCP_MISS"
[[ ${verdicts[1]} == TCP_HIT || ${verdicts[1]} == TCP_MEM_HIT ]] || fail "second archive request: ${verdicts[1]}, expected a cache hit"
for i in 2 3; do
  [[ ${verdicts[i]} != *HIT* ]] || fail "archive request $((i + 1)) carried an Authorization header and was a ${verdicts[i]}"
done
mapfile -t verdicts < <(verdicts_for '/chromium-browser-snapshots/Linux_x64/LAST_CHANGE$')
printf '  verdicts for another bucket on the same host: %s\n' "${verdicts[*]:-none}"
((${#verdicts[@]} == 2)) || fail "expected 2 lines for the other bucket in the access log, found ${#verdicts[@]}"
for v in "${verdicts[@]}"; do
  [[ $v != *HIT* ]] || fail "another bucket on storage.googleapis.com was a $v"
done

step 'the process still runs as UID 13 and the container is still up'
[[ $(docker inspect -f '{{.State.Running}}' "$name") == true ]] || fail 'the proxy container stopped'
docker exec "$name" id -u | grep -qx 13 || fail 'the proxy container does not run as UID 13'

printf '\nsmoke test passed\n'
