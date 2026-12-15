#!/usr/bin/env bash
# Runs the Docker Hub pull-through cache as one container on the runner daemon. Started by
# runners-mirror.service, which loads /etc/gh-runners/runners.env into the environment.
#
# The cache listens on MIRROR_ADDR (the runner daemon's docker0 address, default 172.31.0.1:5000):
# the inner dockerd of every slot container reaches it there through image/docker-daemon.json.
# Cached data lives on the named volume runners-mirror-data and outlives the container.
#
# Exit codes: 78 for configuration errors (the unit does not restart on those), otherwise whatever
# `docker run` returns.
set -euo pipefail

NAME=runners-mirror
VOLUME=runners-mirror-data

die_config() {
  printf 'runners-mirror: error: %s\n' "$*" >&2
  exit 78
}

image=${MIRROR_IMAGE:-}
addr=${MIRROR_ADDR:-172.31.0.1:5000}

[[ -n $image ]] || die_config 'MIRROR_IMAGE is not set in /etc/gh-runners/runners.env'
[[ $image =~ @sha256:[0-9a-f]{64}$ ]] \
  || die_config 'MIRROR_IMAGE must be pinned by digest: docker.io/library/registry:<tag>@sha256:<digest>'
# An address on the runner daemon's docker0, never all interfaces.
[[ $addr =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]{1,5}$ && $addr != 0.0.0.0:* ]] \
  || die_config "MIRROR_ADDR must be <ip>:<port> and not 0.0.0.0, got: $addr"

printf 'runners-mirror: starting %s on %s (%s)\n' "$NAME" "$addr" "$image"
# Docker Hub only, no credentials. REGISTRY_PROXY_TTL is left at the registry's default, which
# expires cached blobs and manifests that were not requested again.
exec docker run --rm --name "$NAME" \
  --label gh-runners.mirror=1 \
  --security-opt no-new-privileges \
  --cpus 1 --memory 512m \
  -v "$VOLUME:/var/lib/registry" \
  -p "$addr:5000" \
  -e REGISTRY_PROXY_REMOTEURL=https://registry-1.docker.io \
  "$image"
