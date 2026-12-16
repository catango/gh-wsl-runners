#!/usr/bin/env bash
# Phase 7 (caching proxy) checks, one part per implementation step. Runs inside the gh-runners
# distro from a checkout:  sudo scripts/check-phase7.sh PART [ARGS]
#
#   image [IMAGE]   the published proxy image: pinned, pulls without a login, runs as UID 13,
#                   its Squid configuration parses, the StoreID helper works, attestation (if gh
#                   is installed and logged in). IMAGE defaults to PROXY_IMAGE in runners.env.
#   ca              the proxy CA: files and permissions, certificate fields and name constraints against
#                   the allowlist, trust directory, daily timer and installed script, and a full
#                   issue / stage / activate / clean-up cycle in a temporary directory
#   all             every part that exists so far
#
# Prints PASS/FAIL per check with evidence, then diagnostics, and saves the report to a file so it
# can be pasted back. Read-only apart from a throwaway container or two (--rm) and, on the first
# run, the image pull. Throwaway CAs are generated in temporary directories and deleted again; the
# real CA key is never read (only its permissions are checked). The report holds no tokens or keys.
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PART=${1:-}
ARG=${2:-}
REPORT=${REPORT:-/tmp/gh-runners-phase7-${PART:-none}-$(date +%Y%m%d-%H%M%S).txt}
RUNNERS_ENV=${RUNNERS_ENV:-/etc/gh-runners/runners.env}
PARTS=(image ca)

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

# --- part: ca ----------------------------------------------------------------------------------
CA_BASE=${PROXY_CA_BASE:-/etc/gh-runners/proxy-ca}
CA_ALLOWLIST=${PROXY_ALLOWLIST_FILE:-/etc/gh-runners/proxy/hosts.txt}
CA_INSTALLED=${CA_SCRIPT_INSTALLED:-/usr/local/sbin/runners-proxy-ca.sh}
PROXY_GID=13

norm_hosts() { { grep -vE '^[[:space:]]*(#|$)' "$1" || true; } | sort -u; }
constraint_hosts() { openssl x509 -in "$1" -noout -ext nameConstraints | sed -n 's/^ *DNS://p' | sort -u; }
link_id() { if [[ -L $1 ]]; then basename "$(readlink "$1")"; fi; }

ca_files() {
  local active=$CA_BASE/active id dir key pem ks ps ds others
  section 'CA files (permissions only: the key is never read)'
  id=$(link_id "$active")
  if [[ -z $id ]]; then
    fail "no active CA ($active). Set PROXY_IMAGE in runners.env and run sudo ./install.sh, or: sudo $CA_INSTALLED auto"
    return 1
  fi
  dir=$CA_BASE/gen/$id
  key=$dir/ca.key
  pem=$dir/ca.pem
  if [[ -f $pem && -f $key && -f $dir/hosts.txt && -f $dir/meta ]]; then
    pass "active CA $id has ca.pem, ca.key, hosts.txt and meta"
  else
    fail "the active generation $dir is incomplete"
    return 1
  fi
  ks=$(stat -c '%a %u:%g' "$key")
  ps=$(stat -c '%a' "$pem")
  ds=$(stat -c '%a %u:%g' "$dir")
  note "ca.key: $ks   ca.pem: $ps   directory: $ds"
  if [[ $ks == "640 0:$PROXY_GID" ]]; then pass "ca.key is 0640 root:$PROXY_GID (the proxy user's group in the image)"; else fail "ca.key should be 0640 root:$PROXY_GID, is $ks"; fi
  if [[ $ps == 644 ]]; then pass 'ca.pem is 0644'; else fail "ca.pem should be 0644, is $ps"; fi
  if [[ $ds == "750 0:$PROXY_GID" ]]; then pass "the generation directory is 0750 root:$PROXY_GID"; else fail "the generation directory should be 0750 root:$PROXY_GID, is $ds"; fi
  if [[ $(stat -c '%a' "$CA_BASE/trust" 2>/dev/null) == 755 ]]; then pass 'trust/ is 0755'; else fail "trust/ should be 0755, is $(stat -c '%a' "$CA_BASE/trust" 2>&1)"; fi
  others=$(find "$CA_BASE" -type f -perm /o+w 2>/dev/null | head -n 3)
  if [[ -z $others ]]; then
    pass 'nothing under proxy-ca/ is world-writable'
  else
    fail 'world-writable files:'
    show "$others"
  fi
}

ca_cert() {
  local id dir pem text enddate left want got
  id=$(link_id "$CA_BASE/active")
  [[ -n $id ]] || return 0
  dir=$CA_BASE/gen/$id
  pem=$dir/ca.pem
  section 'The active certificate'
  text=$(openssl x509 -in "$pem" -noout -text)
  note "$(openssl x509 -in "$pem" -noout -subject -issuer -dates | tr '\n' ' ')"
  if openssl x509 -in "$pem" -noout -checkend 0 >/dev/null; then
    enddate=$(date -d "$(openssl x509 -in "$pem" -noout -enddate | sed 's/notAfter=//')" +%s)
    left=$(((enddate - $(date +%s)) / 86400))
    pass "valid for another $left days"
    ((left >= 30)) || note 'under 30 days left: the timer stages a successor, and activates it 24 h later'
  else
    fail 'the active CA has expired: sudo runners-proxy-ca.sh auto replaces it'
  fi
  if grep -qE '\((3072|4096|[5-9][0-9]{3}) bit\)' <<<"$text"; then pass 'RSA, at least 3072 bit'; else fail 'the key is smaller than 3072 bit'; fi
  if grep -A1 'Basic Constraints: critical' <<<"$text" | grep -q 'CA:TRUE, pathlen:0'; then pass 'basicConstraints: critical, CA:TRUE, pathlen:0'; else fail 'basicConstraints is not critical CA:TRUE, pathlen:0'; fi
  if grep -A1 'Key Usage: critical' <<<"$text" | grep -qx ' *Certificate Sign, CRL Sign'; then pass 'keyUsage: critical, Certificate Sign, CRL Sign'; else fail 'keyUsage is not critical certificate and CRL signing only'; fi
  if grep -q 'Name Constraints: critical' <<<"$text"; then pass 'nameConstraints present and critical'; else fail 'no critical nameConstraints: this CA could sign for any host'; fi
  if grep -qE 'Excluded|IP:|email:|URI:' < <(openssl x509 -in "$pem" -noout -ext nameConstraints); then fail 'unexpected name constraint types'; else pass 'only DNS names are permitted, nothing excluded'; fi
  got=$(constraint_hosts "$pem")
  want=$(norm_hosts "$dir/hosts.txt")
  note "permitted: $(tr '\n' ' ' <<<"$got")"
  if [[ -n $got && $got == "$want" ]]; then
    pass 'the permitted names are exactly the hosts the proxy serves (the snapshot in the generation)'
  else
    fail 'the permitted names differ from the generation snapshot hosts.txt:'
    show "$(diff <(printf '%s\n' "$want") <(printf '%s\n' "$got") || true)"
  fi
  if [[ -r $CA_ALLOWLIST ]]; then
    want=$(norm_hosts "$CA_ALLOWLIST")
    if [[ $got == "$want" ]]; then
      pass "the permitted names equal the allowlist $CA_ALLOWLIST"
    else
      note "the allowlist $CA_ALLOWLIST changed since this CA was issued: a rotation is pending (sudo $CA_INSTALLED status)"
      show "$(diff <(printf '%s\n' "$got") <(printf '%s\n' "$want") | sed 's/^</issued:    /; s/^>/allowlist: /' || true)"
    fi
  else
    fail "$CA_ALLOWLIST is not readable"
  fi
}

ca_trust() {
  local active staged id want have f
  active=$(link_id "$CA_BASE/active")
  staged=$(link_id "$CA_BASE/staged")
  [[ -n $active ]] || return 0
  section 'Trust directory (what runner containers will trust)'
  have=$(for f in "$CA_BASE"/trust/*; do [[ -e $f ]] && basename "$f"; done | sort | tr '\n' ' ')
  want=$(printf '%s.crt\n' "$active" ${staged:+"$staged"} | sort | tr '\n' ' ')
  note "trust/: $have"
  if [[ $have == "$want" ]]; then
    pass "trust/ holds the active CA${staged:+ and the staged CA}, nothing else"
  else
    fail "trust/ should hold: $want"
  fi
  for id in $active $staged; do
    if cmp -s "$CA_BASE/gen/$id/ca.pem" "$CA_BASE/trust/$id.crt"; then
      pass "trust/$id.crt equals the certificate of that generation"
    else
      fail "trust/$id.crt is missing or differs"
    fi
  done
  [[ -z $staged ]] || note "a rotation is under way: staged $staged (the timer activates it 24 h after staging)"
}

ca_timer() {
  local state next result
  section 'Timer and installed script'
  state=$(systemctl is-enabled runners-proxy-ca.timer 2>&1 || true)
  if [[ $state == enabled ]]; then pass 'runners-proxy-ca.timer is enabled'; else fail "runners-proxy-ca.timer is '$state' (set PROXY_IMAGE in runners.env and run sudo ./install.sh)"; fi
  if systemctl is-active --quiet runners-proxy-ca.timer; then pass 'runners-proxy-ca.timer is active'; else fail 'runners-proxy-ca.timer is not active'; fi
  next=$(systemctl show runners-proxy-ca.timer -p NextElapseUSecRealtime --value 2>/dev/null || true)
  [[ -z $next ]] || note "next run: $next"
  result=$(systemctl show runners-proxy-ca.service -p Result --value 2>/dev/null || true)
  if [[ $result == success ]]; then pass 'the last service run (if any) succeeded'; else fail "runners-proxy-ca.service Result=$result (journalctl -u runners-proxy-ca.service)"; fi
  if cmp -s "$REPO_DIR/proxy/ca-rotate.sh" "$CA_INSTALLED"; then
    pass "$CA_INSTALLED equals proxy/ca-rotate.sh of this checkout"
  else
    fail "$CA_INSTALLED is missing or differs from this checkout: run sudo ./install.sh"
  fi
  if [[ -x $CA_INSTALLED ]]; then
    note 'rotation status:'
    show "$("$CA_INSTALLED" status 2>&1 || true)"
  fi
}

# The whole life cycle on a copy of the allowlist in a temporary directory, with docker and systemctl
# replaced by stubs: nothing of the real CA, the proxy or its volumes is touched.
# shellcheck disable=SC2016  # the stub scripts are written out literally, $1 and $2 are theirs
ca_dryrun() {
  local d rc out id leaf host now wlist
  section 'Dry run in a temporary directory (stubbed docker and systemctl; the real CA is not touched)'
  d=$(mktemp -d)
  TMPDIRS+=("$d")
  mkdir "$d/bin"
  # "volume inspect" fails (no such volume), so nothing is removed; every other call succeeds.
  printf '#!/bin/sh\ncase "$1 $2" in "volume inspect") exit 1;; esac\nexit 0\n' >"$d/bin/docker"
  # "cat" fails: no proxy unit is installed, so nothing is stopped or started.
  printf '#!/bin/sh\n[ "$1" = cat ] && exit 1\nexit 0\n' >"$d/bin/systemctl"
  chmod +x "$d/bin/docker" "$d/bin/systemctl"
  if [[ -r $CA_ALLOWLIST ]]; then wlist=$CA_ALLOWLIST; else wlist=$REPO_DIR/proxy/allowlist/hosts.txt; fi
  cp "$wlist" "$d/hosts.txt"
  now=$(date +%s)
  # tca [VAR=value ...] ARGS...: the script under test, on the temporary directory and the stubs
  tca() {
    local envs=()
    while [[ ${1:-} == *=* ]]; do
      envs+=("$1")
      shift
    done
    env "PATH=$d/bin:$PATH" "PROXY_CA_BASE=$d/base" "PROXY_ALLOWLIST_FILE=$d/hosts.txt" CA_ALLOW_NONROOT=1 \
      ${envs[@]+"${envs[@]}"} "$REPO_DIR/proxy/ca-rotate.sh" "$@"
  }
  rc=0
  out=$(tca auto 2>&1) || rc=$?
  id=$(link_id "$d/base/active")
  if ((rc == 0)) && [[ -n $id ]]; then
    pass "first issue: a CA is created and activated ($id)"
  else
    fail "first issue failed (exit $rc)"
    show "$out"
    return
  fi
  if [[ $(constraint_hosts "$d/base/gen/$id/ca.pem") == "$(norm_hosts "$d/hosts.txt")" ]]; then pass 'the dry-run CA permits exactly the allowlist'; else fail 'the dry-run CA does not match the allowlist'; fi
  host=$(norm_hosts "$d/hosts.txt" | head -n 1)
  leaf=$d/leaf
  mkdir "$leaf"
  # sign_leaf HOST: a leaf for HOST signed by the dry-run CA; the verify result lands in $leaf/result
  sign_leaf() {
    openssl req -new -newkey rsa:2048 -nodes -keyout "$leaf/k" -subj "/CN=$1" -out "$leaf/csr" 2>/dev/null
    openssl x509 -req -in "$leaf/csr" -CA "$d/base/gen/$id/ca.pem" -CAkey "$d/base/gen/$id/ca.key" \
      -CAcreateserial -days 1 -extfile <(printf 'subjectAltName=DNS:%s\n' "$1") -out "$leaf/leaf.pem" 2>/dev/null
    openssl verify -CAfile "$d/base/gen/$id/ca.pem" "$leaf/leaf.pem" >"$leaf/result" 2>&1
  }
  if sign_leaf "$host"; then
    pass "a test leaf for the allowlisted host $host verifies"
  else
    fail "a test leaf for $host does not verify"
    show "$(cat "$leaf/result")"
  fi
  if sign_leaf github.com; then
    fail 'a test leaf for github.com VERIFIES: the name constraints do not work'
  elif grep -q 'permitted subtree violation' "$leaf/result"; then
    pass 'a test leaf for github.com is rejected: permitted subtree violation'
    show "$(tail -n 2 "$leaf/result")"
  else
    fail 'a test leaf for github.com failed, but not through the name constraints:'
    show "$(tail -n 2 "$leaf/result")"
  fi
  printf 'check-extra.example.org\n' >>"$d/hosts.txt"
  out=$(tca auto 2>&1) || true
  if [[ -n $(link_id "$d/base/staged") && $(link_id "$d/base/active") == "$id" && $(find "$d/base/trust" -name '*.crt' | wc -l) == 2 ]]; then
    pass 'a changed allowlist stages a second CA: both certificates in trust/, the active one unchanged'
  else
    fail 'staging did not work as expected'
    show "$out"
  fi
  out=$(tca auto 2>&1) || true
  if [[ $(link_id "$d/base/active") == "$id" ]] && grep -q 'wait' <<<"$out"; then pass 'an immediate second run waits (the 24 h rule)'; else fail 'the 24 h rule did not hold'; fi
  out=$(tca "CA_NOW=$((now + 25 * 3600))" auto 2>&1) || true
  if [[ $(link_id "$d/base/active") != "$id" && -z $(link_id "$d/base/staged") ]]; then
    pass '25 hours later the staged CA is activated'
  else
    fail 'activation after 25 h did not happen'
    show "$out"
  fi
  out=$(tca "CA_NOW=$((now + 25 * 3600))" auto 2>&1) || true
  if [[ $(find "$d/base/trust" -name '*.crt' | wc -l) == 1 && $(find "$d/base/gen" -mindepth 1 -maxdepth 1 -type d | wc -l) == 1 ]]; then
    pass 'the next run cleans up: one certificate in trust/, the old key is deleted'
  else
    fail 'cleanup did not happen'
    show "$out"
  fi
}

check_ca() {
  if ((EUID != 0)) && [[ -z ${CHECK_ALLOW_NONROOT:-} ]]; then
    fail 'run as root: sudo scripts/check-phase7.sh ca (the CA directory is root only)'
    return
  fi
  ca_files || true
  ca_cert
  ca_trust
  ca_timer
  ca_dryrun
}

diagnostics() {
  section 'Diagnostics'
  local host
  host=$(hostname)
  if [[ $PART == image || $PART == all ]]; then
    printf -- '-- local proxy images\n'
    { docker images --digests --format 'table {{.Repository}}\t{{.Tag}}\t{{.Digest}}\t{{.Size}}' 2>&1 | grep -E 'REPOSITORY|runner-proxy' || true; } | sed "s|$host|<host>|g" | indent
  fi
  if [[ $PART == ca || $PART == all ]]; then
    # The CA script logs generation ids (certificate fingerprints), host counts and dates only.
    printf -- '-- journal of runners-proxy-ca.service (last 15 lines)\n'
    { journalctl -u runners-proxy-ca.service -n 15 --no-pager -o cat 2>&1 || true; } | sed "s|$host|<host>|g" | indent
  fi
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
    ca) check_ca ;;
    all)
      check_image
      check_ca
      ;;
  esac
  diagnostics
  section 'Summary'
  printf '%d passed, %d failed\n' "$PASS" "$FAIL"
  printf 'report saved to %s\n' "$REPORT"
  ((FAIL == 0))
}

case $PART in
  image | ca | all) ;;
  *) usage ;;
esac
tools=(openssl)
# Docker is only needed by the parts that run containers.
[[ $PART == ca ]] || tools+=(docker)
for tool in "${tools[@]}"; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "error: $tool not found" >&2
    exit 1
  }
done
if [[ $PART != ca ]]; then
  docker info >/dev/null 2>&1 || {
    echo "error: cannot talk to Docker (run as root inside gh-runners: sudo scripts/check-phase7.sh $PART)" >&2
    exit 1
  }
fi

# Tee through a pipe so the report file is complete when the script exits.
main 2>&1 | tee "$REPORT"
exit "${PIPESTATUS[0]}"
