#!/usr/bin/env bash
# Smoke test of the runner image, used by image-check.yml (PRs) and runner-image-build.yml
# (before attesting). Needs a Docker daemon that can run privileged containers.
# Usage: scripts/smoke-image.sh IMAGE
set -euo pipefail

image=${1:?usage: smoke-image.sh IMAGE}

step() { printf '\n==> %s\n' "$*"; }
fail() {
  printf 'smoke test failed: %s\n' "$*" >&2
  exit 1
}

step 'installed tools and versions'
docker run --rm --entrypoint bash "$image" -c '
  set -euo pipefail
  /home/runner/actions-runner/bin/Runner.Listener --version
  docker --version
  docker buildx version
  docker compose version
  gh --version | head -1
  git --version
  git lfs version
  python3 --version
  id runner
  sudo -u runner sudo -n true
'

step 'inner dockerd starts (privileged, volume on /var/lib/docker)'
if ! out=$(docker run --rm --privileged -v /var/lib/docker "$image" bash -c '
  docker info --format "server={{.ServerVersion}} driver={{.Driver}} cgroup={{.CgroupDriver}}/{{.CgroupVersion}}"
  docker network create smoke
  docker network rm smoke
' 2>&1); then
  printf '%s\n' "$out"
  fail 'inner dockerd did not start or work'
fi
printf '%s\n' "$out"
# cpu, memory and pids must be delegated to the inner dockerd, or --cpus/--memory break.
if grep -E 'could not delegate cgroup controller (cpu|memory|pids)\b' <<<"$out"; then
  fail 'cgroup delegation'
fi

step 'proxy trust label (the host only wires the proxy into images that carry it)'
label=$(docker image inspect --format '{{ index .Config.Labels "gh-runners.proxy-trust" }}' "$image")
[[ $label == 1 ]] || fail "label gh-runners.proxy-trust is '$label', expected 1"
echo "gh-runners.proxy-trust=$label"

step 'proxy trust: mounted certificates are installed, the inner dockerd stays proxy-free'
trust_dir=$(mktemp -d)
key_file=$(mktemp)
trap 'rm -rf "$trust_dir" "$key_file"' EXIT
chmod 755 "$trust_dir"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=smoke proxy CA' \
  -keyout "$key_file" -out "$trust_dir/abcdef123456.crt" 2>/dev/null
chmod 644 "$trust_dir/abcdef123456.crt"
proxy_env=(-e HTTPS_PROXY=http://172.31.0.1:3128 -e https_proxy=http://172.31.0.1:3128
  -e HTTP_PROXY=http://172.31.0.1:3128 -e NO_PROXY=github.com
  -e SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt -e NODE_EXTRA_CA_CERTS=/etc/ssl/gh-runners-proxy-ca.pem)
if ! out=$(docker run --rm --privileged -v /var/lib/docker -v "$trust_dir:/run/proxy-trust:ro" \
  "${proxy_env[@]}" "$image" bash -c '
  set -euo pipefail
  [[ $HTTPS_PROXY == http://172.31.0.1:3128 && $NO_PROXY == github.com ]]
  openssl verify -CAfile /etc/ssl/certs/ca-certificates.crt /run/proxy-trust/abcdef123456.crt
  openssl x509 -in /etc/ssl/gh-runners-proxy-ca.pem -noout -subject
  docker info >/dev/null
  found=0
  for p in /proc/[0-9]*; do
    [[ $(cat "$p/comm" 2>/dev/null) == dockerd ]] || continue
    found=1
    # Read through sudo (the process belongs to root). A read that fails or is empty fails the test.
    denv=$(sudo -n cat "$p/environ" | tr "\\0" "\\n")
    grep -q "^PATH=" <<<"$denv"
    if grep -E "^(HTTPS?_PROXY|https?_proxy|NO_PROXY|no_proxy|NODE_EXTRA_CA_CERTS)=" <<<"$denv"; then
      echo "dockerd inherited a proxy variable" >&2
      exit 1
    fi
  done
  [[ $found == 1 ]]
  echo "trust installed, dockerd environment clean"
' 2>&1); then
  printf '%s\n' "$out"
  fail 'proxy trust handling'
fi
printf '%s\n' "$out"

step 'proxy trust: a broken certificate turns the proxy off, the container still works'
bad_dir=$(mktemp -d)
chmod 755 "$bad_dir"
printf 'not a certificate\n' >"$bad_dir/abcdef123456.crt"
chmod 644 "$bad_dir/abcdef123456.crt"
if ! out=$(docker run --rm --privileged -v /var/lib/docker -v "$bad_dir:/run/proxy-trust:ro" \
  "${proxy_env[@]}" "$image" bash -c '
  set -euo pipefail
  [[ -z ${HTTPS_PROXY:-} && -z ${NODE_EXTRA_CA_CERTS:-} ]]
  docker info >/dev/null
  echo "degraded: proxy variables removed, dockerd works"
' 2>&1); then
  rm -rf "$bad_dir"
  printf '%s\n' "$out"
  fail 'a broken proxy certificate must not break the container'
fi
rm -rf "$bad_dir"
printf '%s\n' "$out"
grep -q 'running without the proxy' <<<"$out" || fail 'no warning for the broken certificate'

step 'entrypoint refuses to run without a JIT config'
if docker run --rm --privileged -v /var/lib/docker "$image"; then
  fail 'expected the entrypoint to fail without JITCONFIG'
fi

printf '\nsmoke test passed\n'
