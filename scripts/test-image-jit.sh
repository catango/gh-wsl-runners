#!/usr/bin/env bash
# Manual test of the runner image against ONE private repository, using your own gh login.
# Registers a single-use JIT runner, starts the image with it, and tails the container log
# until the container exits (one job) or you press Ctrl-C. Not used by the slots.
#
# Usage:  scripts/test-image-jit.sh IMAGE OWNER/REPO
#   IMAGE      image reference, ideally ghcr.io/<owner>/runner-ubuntu-26.04@sha256:<digest>
#   OWNER/REPO a private repository you administer; gh must be logged in with access to it
# Environment:
#   DOCKER   docker command, default "docker" (inside gh-runners: DOCKER="sudo docker")
#   LABELS   comma-separated runner labels, default "self-hosted,wsl-ubuntu-26.04"
#
# The JIT config is written to a 0600 file, handed to docker with --env-file and deleted right
# after the container has started. It is never printed.
set -euo pipefail

image=${1:?usage: test-image-jit.sh IMAGE OWNER/REPO}
repo=${2:?usage: test-image-jit.sh IMAGE OWNER/REPO}
[[ $repo == */* ]] || {
  echo 'error: repository must be OWNER/REPO' >&2
  exit 2
}
read -ra docker_cmd <<<"${DOCKER:-docker}"
labels=${LABELS:-self-hosted,wsl-ubuntu-26.04}
name="manual-test-$(date +%s)"
container="gh-runner-manual-test"

for tool in gh jq "${docker_cmd[0]}"; do
  command -v "$tool" >/dev/null || {
    echo "error: $tool not found" >&2
    exit 2
  }
done

# Same rule as the slot guard: private repositories only.
private=$(gh api "repos/$repo" --jq '.private')
[[ $private == true ]] || {
  echo "error: $repo is not private; refusing to register a runner" >&2
  exit 78
}

envfile=$(umask 077 && mktemp)
runner_id=''
cleanup() {
  rm -f "$envfile"
  "${docker_cmd[@]}" rm -f "$container" >/dev/null 2>&1 || true
  if [[ -n $runner_id ]]; then
    gh api -X DELETE "repos/$repo/actions/runners/$runner_id" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

"${docker_cmd[@]}" rm -f "$container" >/dev/null 2>&1 || true

# Request the JIT config. The response holds the secret, so it goes straight into the env file.
response=$(umask 077 && mktemp)
trap 'rm -f "$response"; cleanup' EXIT
jq -n --arg name "$name" --arg labels "$labels" \
  '{name: $name, runner_group_id: 1, labels: ($labels | split(",")), work_folder: "_work"}' \
  | gh api -X POST "repos/$repo/actions/runners/generate-jitconfig" --input - >"$response"
runner_id=$(jq -r '.runner.id' "$response")
jq -r '"JITCONFIG=" + .encoded_jit_config' "$response" >"$envfile"
rm -f "$response"
echo "registered runner $name (id $runner_id) on $repo"

"${docker_cmd[@]}" run -d --name "$container" --privileged -v /var/lib/docker \
  --cpus 4 --memory 5g --env-file "$envfile" "$image" >/dev/null
rm -f "$envfile"

echo "container $container started; the env file is deleted."
echo "Now start a job in $repo with: runs-on: [${labels//,/, }]"
echo 'Following the container log (Ctrl-C stops and cleans up)...'
"${docker_cmd[@]}" logs -f "$container" || true
