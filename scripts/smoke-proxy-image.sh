#!/usr/bin/env bash
# Smoke test of the caching proxy image, used by proxy-image-check.yml (PRs) and
# proxy-image-build.yml (before attesting). Needs a Docker daemon and internet access.
# Usage: scripts/smoke-proxy-image.sh IMAGE
#
# What it proves, with a throwaway CA generated here (never a real one; deleted on exit):
#   - the rendered Squid configuration parses (`entrypoint.sh check`), the process runs as UID 13
#   - the hardened container (read-only root, no capabilities, tmpfs for /run/squid) starts on empty
#     volumes
#   - a client in 172.31.0.0/24 gets: an allowlisted HTTPS host decrypted with the test CA, another
#     host tunnelled with its real certificate, cache hits for a package tarball, no caching of a
#     request that carries an Authorization header, refusal of other ports
# The throwaway CA has no name constraints; those belong to proxy/ca-rotate.sh and its tests.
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
  docker volume rm -f "$name-cache" "$name-ssldb" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  rm -rf "$TMP"
}
trap cleanup EXIT

# Throwaway CA. World-readable on purpose: the proxy runs as UID 13 and the file is owned by whoever
# runs this script (the real host uses root:13 0640).
mkdir "$TMP/ca"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=smoke test CA' \
  -keyout "$TMP/ca/ca.key" -out "$TMP/ca/ca.pem" 2>/dev/null
chmod 0755 "$TMP" "$TMP/ca"
chmod 0644 "$TMP/ca/ca.key" "$TMP/ca/ca.pem"
cp "$ROOT/proxy/allowlist/hosts.txt" "$TMP/hosts.txt"
chmod 0644 "$TMP/hosts.txt"

# The flags runners-proxy.service uses (minus memory limits, which a small CI runner may not honour).
hardening=(--user 13 --read-only --cap-drop ALL --security-opt no-new-privileges
  --pids-limit 256 --tmpfs /run/squid:uid=13
  -e PROXY_CACHE_MB=200
  -v "$TMP/ca:/etc/squid/ca:ro" -v "$TMP/hosts.txt:/etc/squid/allowlist/hosts.txt:ro")

step 'image contents'
docker run --rm --entrypoint bash "$image" -c '
  set -euo pipefail
  [ "$(id -u)" = 13 ]
  squid -v | head -1
  squid -v | grep -q -- "--with-openssl"
  test -x /usr/local/lib/squid/storeid-github-assets
  test -x /usr/lib/squid/security_file_certgen
'

step 'entrypoint check: the rendered configuration parses (read-only root, no capabilities)'
docker run --rm "${hardening[@]}" "$image" check 2>&1 | tail -n 3

step 'start on empty volumes'
docker network create --subnet "$SUBNET" "$net" >/dev/null
docker run -d --name "$name" --network "$net" --ip "$PROXY_IP" "${hardening[@]}" \
  -v "$name-cache:/var/spool/squid" -v "$name-ssldb:/var/lib/squid/ssl_db" "$image" >/dev/null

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
[[ $i == *'smoke test CA'* ]] || bad "nodejs.org (allowlisted): issuer is '$i', expected the test CA"
ok "allowlisted host is decrypted: issuer '$i'"

i=$(issuer https://example.com/)
[[ -n $i && $i != *'smoke test CA'* ]] || bad "example.com: issuer is '${i:-none}', expected the real one"
ok "other host is tunnelled: issuer '$i'"

tgz=https://registry.npmjs.org/left-pad/-/left-pad-1.3.0.tgz
get() { curl -s --max-time 60 --proxy "$P" --cacert /ca/ca.pem "$@" -o /dev/null; }
# Squid sends no X-Cache header: the verdicts are read from the proxy's access log afterwards.
get "$tgz"
get "$tgz"
get -H 'Authorization: Bearer smoke-test-not-a-token' "$tgz"
get -H 'Authorization: Bearer smoke-test-not-a-token' "$tgz"
ok 'four tarball requests sent (two plain, two with an Authorization header)'

code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 --proxy "$P" http://example.com:8080/ || true)
[[ $code == 403 ]] || bad "port 8080 through the proxy: HTTP $code, expected 403"
ok 'a port other than 80/443 is refused (403)'
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 --proxy "$P" --proxytunnel https://example.com:8443/ 2>/dev/null || true)
[[ $code != 200 ]] || bad 'CONNECT to port 8443 was allowed'
ok 'CONNECT to a port other than 443 is refused'
EOF
docker run --rm --network "$net" --user 0 --entrypoint bash \
  -v "$TMP/ca/ca.pem:/ca/ca.pem:ro" "$image" -c "$client" _ "$PROXY_IP" \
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

step 'the process still runs as UID 13 and the container is still up'
[[ $(docker inspect -f '{{.State.Running}}' "$name") == true ]] || fail 'the proxy container stopped'
docker exec "$name" id -u | grep -qx 13 || fail 'the proxy container does not run as UID 13'

printf '\nsmoke test passed\n'
