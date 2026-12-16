#!/usr/bin/env bash
# Phase 7 (caching proxy) checks, one part per implementation step. Runs inside the gh-runners
# distro from a checkout:  sudo scripts/check-phase7.sh PART [ARGS]
#
#   image [IMAGE]   the published proxy image: pinned, pulls without a login, runs as UID 13,
#                   its Squid configuration parses, the StoreID helper works, attestation (if gh
#                   is installed and logged in). IMAGE defaults to PROXY_IMAGE in runners.env.
#   all             every part that exists so far
#
# Prints PASS/FAIL per check with evidence, then diagnostics, and saves the report to a file so it
# can be pasted back. Read-only apart from a throwaway container or two (--rm) and, on the first
# run, the image pull. A throwaway CA is generated in a temporary directory for the configuration
# check and deleted again; the real CA is never read. The report holds no tokens or keys.
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PART=${1:-}
ARG=${2:-}
REPORT=${REPORT:-/tmp/gh-runners-phase7-${PART:-none}-$(date +%Y%m%d-%H%M%S).txt}
RUNNERS_ENV=${RUNNERS_ENV:-/etc/gh-runners/runners.env}
PARTS=(image)

PASS=0
FAIL=0
TMPDIRS=()

pass() {
  printf '[PASS] %s\n' "$1"
  PASS=$((PASS + 1))
}
fail() {
  printf '[FAIL] %s\n' "$1"
  FAIL=$((FAIL + 1))
}
note() { printf '       %s\n' "$1"; }
section() { printf '\n== %s\n' "$1"; }
indent() { sed 's/^/       /'; }
show() {
  [[ -z $1 ]] || printf '%s\n' "$1" | indent
}
# shellcheck disable=SC2317  # runs from the EXIT trap
cleanup() {
  local d
  for d in "${TMPDIRS[@]}"; do rm -rf "$d"; done
}
trap cleanup EXIT

# load_env FILE: export NAME=value lines (systemd EnvironmentFile syntax). Parsed, never sourced.
# Call it in a subshell.
load_env() {
  local k v
  while IFS='=' read -r k v; do
    [[ $k =~ ^[A-Z_][A-Z0-9_]*$ ]] || continue
    v=${v#\"}
    v=${v%\"}
    export "$k=$v"
  done <"$1"
}
setting() { (load_env "$RUNNERS_ENV" && printenv "$1" 2>/dev/null) || true; }

# --- part: image -------------------------------------------------------------------------------
check_image() {
  local image=${ARG:-} digest name owner rc out cfg
  [[ -n $image ]] || image=$(setting PROXY_IMAGE)

  section 'Proxy image pin'
  if [[ -z $image ]]; then
    fail "PROXY_IMAGE is not set in $RUNNERS_ENV, and no IMAGE was given (take the value from the job summary of proxy-image-build)"
    return
  fi
  note "$image"
  if [[ $image =~ ^[a-z0-9./:_-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}$ ]]; then
    pass 'pinned by tag and digest'
  else
    fail 'not pinned as <name>:<tag>@sha256:<digest>'
    return
  fi
  digest=${image##*@}
  name=${image%@*}
  name=${name%:*}

  section 'Pull without credentials (the package must be public)'
  cfg=$(mktemp -d)
  TMPDIRS+=("$cfg")
  # An empty Docker config also drops the CLI's current context: keep talking to the same daemon.
  local endpoint
  endpoint=${DOCKER_HOST:-$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null || true)}
  rc=0
  out=$(env "DOCKER_CONFIG=$cfg" ${endpoint:+"DOCKER_HOST=$endpoint"} timeout 300 docker pull -q "$image" 2>&1) || rc=$?
  if ((rc == 0)); then
    pass 'docker pull with an empty Docker config works'
  else
    fail "docker pull without a login failed (is the package public?): exit $rc"
    show "$out"
    return
  fi
  if docker image inspect -f '{{range .RepoDigests}}{{.}}{{"\n"}}{{end}}' "$image" | grep -qx "$name@$digest"; then
    pass 'the local image has the pinned digest'
  else
    fail 'the local image does not list the pinned digest in RepoDigests'
  fi

  section 'Image metadata'
  local user title source
  user=$(docker image inspect -f '{{.Config.User}}' "$image")
  title=$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.title"}}' "$image")
  source=$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.source"}}' "$image")
  if [[ $user == 13 ]]; then pass 'default user is UID 13 (proxy)'; else fail "default user is '${user:-root}', expected 13"; fi
  if [[ $title == runner-proxy ]]; then pass 'title label: runner-proxy'; else fail "title label is '$title'"; fi
  if [[ -n $source ]]; then pass "source label is set: $source"; else fail 'no org.opencontainers.image.source label (not built by the workflow?)'; fi

  section 'Inside the image'
  rc=0
  out=$(docker run --rm --network none --entrypoint bash "$image" -c '
    set -euo pipefail
    echo "uid=$(id -u) user=$(id -un)"
    squid -v | head -1
    squid -v | grep -q -- "--with-openssl"
    test -x /usr/lib/squid/security_file_certgen
    test -x /usr/local/lib/squid/storeid-github-assets
    echo tools-ok
  ' 2>&1) || rc=$?
  if ((rc == 0)) && grep -q '^tools-ok$' <<<"$out" && grep -q '^uid=13 ' <<<"$out"; then
    pass 'runs as UID 13; Squid is built with OpenSSL; certgen and the StoreID helper are present'
  else
    fail 'the image contents check failed'
  fi
  show "$out"

  rc=0
  out=$(docker run --rm -i --network none --entrypoint /usr/local/lib/squid/storeid-github-assets "$image" <<'EOF' 2>&1
https://release-assets.githubusercontent.com/github-production-release-asset/1/0a1b2c3d-4e5f-6071-8293-a4b5c6d7e8f9?sp=r&sig=abc
https://example.com/github-production-release-asset/1/0a1b2c3d-4e5f-6071-8293-a4b5c6d7e8f9
EOF
  ) || rc=$?
  if [[ $out == $'OK store-id=https://release-assets.githubusercontent.com/github-production-release-asset/1/0a1b2c3d-4e5f-6071-8293-a4b5c6d7e8f9\nERR' ]]; then
    pass 'StoreID helper: a release-asset URL loses its query string, another host gets ERR'
  else
    fail 'StoreID helper answered differently than expected:'
    show "$out"
  fi

  section 'Squid configuration (hardened container flags, throwaway CA, the allowlist of this checkout)'
  local ca
  ca=$(mktemp -d)
  TMPDIRS+=("$ca")
  chmod 0755 "$ca"
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=check-phase7 throwaway CA' \
    -keyout "$ca/ca.key" -out "$ca/ca.pem" 2>/dev/null
  chmod 0644 "$ca/ca.key" "$ca/ca.pem"
  cp "$REPO_DIR/proxy/allowlist/hosts.txt" "$ca/hosts.txt"
  chmod 0644 "$ca/hosts.txt"
  rc=0
  out=$(docker run --rm --network none --user 13 --read-only --cap-drop ALL \
    --security-opt no-new-privileges --tmpfs /run/squid:uid=13 \
    -v "$ca/ca.pem:/etc/squid/ca/ca.pem:ro" -v "$ca/ca.key:/etc/squid/ca/ca.key:ro" \
    -v "$ca/hosts.txt:/etc/squid/allowlist/hosts.txt:ro" \
    "$image" check 2>&1) || rc=$?
  if ((rc == 0)) && grep -q 'configuration ok' <<<"$out"; then
    pass 'entrypoint check: the rendered configuration parses'
  else
    fail "entrypoint check failed (exit $rc):"
    show "$(tail -n 15 <<<"$out")"
  fi
  if grep -q 'has_auth' <<<"$out"; then
    pass 'the Authorization cache rule is in the configuration'
  else
    fail 'the rendered configuration has no Authorization cache rule (an old image?)'
  fi
  if grep -qi 'error\|fatal' <<<"$out"; then
    fail 'the parse output contains errors:'
    show "$(grep -i 'error\|fatal' <<<"$out")"
  else
    pass 'no errors in the parse output'
  fi

  section 'Build provenance'
  owner=${name#*/}
  owner=${owner%%/*}
  if ! command -v gh >/dev/null 2>&1; then
    note 'skipped: gh is not installed here. Run where gh (2.49 or newer) is logged in:'
    note "gh attestation verify oci://$name@$digest --owner $owner"
  elif ! gh auth status >/dev/null 2>&1; then
    note 'skipped: gh is installed but not logged in. Run where it is:'
    note "gh attestation verify oci://$name@$digest --owner $owner"
  else
    rc=0
    out=$(gh attestation verify "oci://$name@$digest" --owner "$owner" --format json 2>&1 >/dev/null) || rc=$?
    if ((rc == 0)); then
      pass 'gh attestation verify succeeded'
    else
      fail "gh attestation verify failed (exit $rc; an image that was not built by proxy-image-build.yml has none):"
      show "$(tail -n 5 <<<"$out")"
    fi
  fi
}

diagnostics() {
  section 'Diagnostics'
  local host
  host=$(hostname)
  printf -- '-- local proxy images\n'
  { docker images --digests --format 'table {{.Repository}}\t{{.Tag}}\t{{.Digest}}\t{{.Size}}' 2>&1 | grep -E 'REPOSITORY|runner-proxy' || true; } | sed "s|$host|<host>|g" | indent
}

usage() {
  echo "usage: $0 PART [ARGS]   (parts: ${PARTS[*]} all)" >&2
  exit 2
}

main() {
  printf 'gh-runners Phase 7 checks (%s), %s\n' "$PART" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'checkout: %s (%s)\n' "$REPO_DIR" "$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo 'no git')"
  case $PART in
    image) check_image ;;
    all) check_image ;;
  esac
  diagnostics
  section 'Summary'
  printf '%d passed, %d failed\n' "$PASS" "$FAIL"
  printf 'report saved to %s\n' "$REPORT"
  ((FAIL == 0))
}

case $PART in
  image | all) ;;
  *) usage ;;
esac
for tool in docker openssl; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "error: $tool not found" >&2
    exit 1
  }
done
docker info >/dev/null 2>&1 || {
  echo 'error: cannot talk to Docker (run as root inside gh-runners: sudo scripts/check-phase7.sh image)' >&2
  exit 1
}

# Tee through a pipe so the report file is complete when the script exits.
main 2>&1 | tee "$REPORT"
exit "${PIPESTATUS[0]}"
