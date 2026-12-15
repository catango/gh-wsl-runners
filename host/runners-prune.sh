#!/usr/bin/env bash
# Housekeeping for the runner daemon (the outer Docker, not the inner daemons in the slot
# containers, which vanish with their container). Run weekly by runners-prune.timer, which loads
# /etc/gh-runners/runners.env into the environment.
#
# Removes: stopped containers older than 24 h, every image except the pinned runner image and the
# mirror image, and unused anonymous volumes. Never touches the mirror's named volume.
# Images are removed one by one with `docker image rm` (never forced), so an image that a running
# container uses stays. `docker image prune -a` is deliberately not used: between two jobs a slot
# has no container for about ten seconds, and it would remove the runner image then.
#
#   PRUNE_DRY_RUN=1 runners-prune.sh    only print what would go
#
# Exit codes: 78 when RUNNER_IMAGE is unset (it cannot tell what to keep), 1 when Docker is
# unreachable.
set -euo pipefail

DRY=${PRUNE_DRY_RUN:-0}
runner_image=${RUNNER_IMAGE:-}
mirror_image=${MIRROR_IMAGE:-}

log() { printf 'runners-prune: %s\n' "$*"; }

if [[ -z $runner_image ]]; then
  log 'error: RUNNER_IMAGE is not set in /etc/gh-runners/runners.env: cannot tell which image to keep'
  exit 78
fi
if ! docker info >/dev/null 2>&1; then
  log 'error: the Docker daemon is not reachable'
  exit 1
fi

# IDs of the images to keep. A reference that is not present locally keeps nothing.
keep=()
for ref in "$runner_image" "$mirror_image"; do
  [[ -n $ref ]] || continue
  if id=$(docker image inspect --format '{{.Id}}' "$ref" 2>/dev/null); then
    keep+=("$id")
    log "keeping $ref ($id)"
  else
    log "not present locally, nothing to keep: $ref"
  fi
done

is_kept() {
  local k
  for k in "${keep[@]}"; do
    [[ $k == "$1" ]] && return 0
  done
  return 1
}

log 'disk usage before:'
docker system df | sed 's/^/  /'

if [[ $DRY == 1 ]]; then
  log 'stopped containers older than 24 h that would go:'
  docker ps -a --filter status=exited --filter status=created --format '  {{.Names}} ({{.Status}})'
else
  docker container prune -f --filter until=24h | sed 's/^/  /'
fi

removed=0 busy=0
while read -r id ref; do
  [[ -n $id ]] || continue
  is_kept "$id" && continue
  # A dangling image has no name to remove: use its ID.
  target=$ref
  [[ $ref != '<none>:<none>' ]] || target=$id
  if [[ $DRY == 1 ]]; then
    log "would remove image $target"
  elif docker image rm "$target" >/dev/null 2>&1; then
    log "removed image $target"
    removed=$((removed + 1))
  else
    log "kept image $target (in use, or referenced by another name)"
    busy=$((busy + 1))
  fi
done < <(docker image ls --no-trunc --format '{{.ID}} {{.Repository}}:{{.Tag}}')

if [[ $DRY == 1 ]]; then
  log 'anonymous volumes that would go:'
  docker volume ls -q --filter dangling=true | sed 's/^/  /'
else
  # No --all: named volumes (the mirror's) are never pruned.
  docker volume prune -f | sed 's/^/  /'
  log "images removed: $removed, kept because in use: $busy"
  log 'disk usage after:'
  docker system df | sed 's/^/  /'
fi
