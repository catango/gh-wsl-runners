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

step 'entrypoint refuses to run without a JIT config'
if docker run --rm --privileged -v /var/lib/docker "$image"; then
  fail 'expected the entrypoint to fail without JITCONFIG'
fi

printf '\nsmoke test passed\n'
