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
#   service         runners-proxy.service and its container: unit state, hardening (user, read-only root,
#                   no capabilities, limits, exactly three mounts), published only on the docker0 address
#                   and unreachable from the shared WSL namespace, and, with probes run inside the
#                   `runners` namespace, interception of an allowlisted host, tunnelling of others, a
#                   cache hit on the second request, no caching with Authorization, a cached package from an apt mirror over
#                   plain HTTP and no caching for other plain-HTTP hosts, refused ports,
#                   free disk. The probes fetch one small public file, which stays in the cache.
#   slots           the slot wiring (Phase 7 step 4): PROXY_ENABLED, PROXY_ADDR and PROXY_NO_PROXY, the runner
#                   image label gh-runners.proxy-trust=1, installed slot-run.sh / proxy.sh and the unit
#                   ordering, how each running slot container is wired (proxied or uncached) and how many
#                   slot starts fell back to degraded mode in the last 24 h. Prints no container environment.
#   stats [WINDOW]  the access log in the journal, summarised by proxy/proxy-stats.sh (requests, hit ratio,
#                   bytes, per host; WINDOW is a journalctl time, default "24 hours ago"): the log parses, 5xx
#                   answers stay rare, nothing for the GitHub control plane, Actions storage or ghcr.io went
#                   through the proxy, the cache directory is within PROXY_CACHE_MB. Needs traffic: run it
#                   after jobs have used the proxy. Prints host names of decrypted requests, never paths.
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
PARTS=(image ca service slots stats)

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
    test -x /usr/local/lib/squid/sslcrtd-leaf
    echo tools-ok
  ' 2>&1) || rc=$?
  if ((rc == 0)) && grep -q '^tools-ok$' <<<"$out" && grep -q '^uid=13 ' <<<"$out"; then
    pass 'runs as UID 13; Squid is built with OpenSSL; certgen, the StoreID helper and the certificate helper are present'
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
    -addext 'basicConstraints=critical,CA:TRUE,pathlen:0' -addext 'keyUsage=critical,keyCertSign,cRLSign' \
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

  section 'Leaf certificate helper (throwaway CA; protocol as Squid sends it)'
  local body reply leaf
  body=$(
    printf 'host=registry.npmjs.org\nSign=signTrusted\nSignHash=SHA256\n'
    cat "$ca/ca.pem" "$ca/ca.key"
  )
  rc=0
  reply=$({
    printf 'new_certificate %d %s\n\n' "$((${#body} + 1))" "$body"
  } | docker run --rm -i --network none --user 13 --read-only --cap-drop ALL \
    --security-opt no-new-privileges --tmpfs /run/squid:uid=13 \
    -v "$ca/hosts.txt:/etc/squid/allowlist/hosts.txt:ro" \
    --entrypoint /usr/local/lib/squid/sslcrtd-leaf "$image" 2>/dev/null) || rc=$?
  if ((rc == 0)) && [[ $reply == 'OK '* ]]; then
    pass 'the helper answers a certificate request with OK'
    leaf=$(tr -d '\001' <<<"${reply#OK * }" | awk '/BEGIN CERTIFICATE/ { p = 1 } p { print } /END CERTIFICATE/ { exit }')
    if [[ -n $(openssl x509 -noout -ext authorityKeyIdentifier <<<"$leaf" 2>/dev/null) ]] \
      && openssl verify -x509_strict -purpose sslserver -verify_hostname registry.npmjs.org \
        -CAfile "$ca/ca.pem" <(printf '%s\n' "$leaf") >/dev/null 2>&1; then
      pass 'the leaf has an Authority Key Identifier and passes strict verification (what Python 3.13+ requires)'
    else
      fail 'the leaf does not pass strict verification (an image with the old certificate helper?)'
    fi
  else
    fail "the certificate helper failed (exit $rc, reply '${reply:0:60}')"
  fi
  if grep -q 'sslcrtd_program /usr/local/lib/squid/sslcrtd-leaf' <<<"$(docker run --rm --entrypoint grep "$image" sslcrtd_program /etc/squid/squid.conf.template 2>&1)"; then
    pass 'the Squid template uses that helper'
  else
    fail 'the Squid template does not use /usr/local/lib/squid/sslcrtd-leaf'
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

# --- part: service -----------------------------------------------------------------------------
NETNS=${RUNNERS_NETNS:-/run/netns/runners}
SERVICE_UNIT=runners-proxy.service
SERVICE_CONTAINER=runners-proxy
CACHE_TEST_URL=https://registry.npmjs.org/left-pad/-/left-pad-1.3.0.tgz
# A small package on a mirror of the plain-HTTP list (proxy/allowlist/http-hosts.txt, baked into the proxy image).
APT_TEST_URL=http://deb.debian.org/debian/pool/main/h/hello/hello_2.10-3_amd64.deb
# A host outside every list, for the tunnelling probe. Not example.com: its CDN resets TLS handshakes from some
# egress addresses (seen on the real host and in the dev distro, 2026-12-17), which says nothing about the proxy.
TUNNEL_TEST_HOST=pypi.org

# in_ns CMD...: run CMD inside the `runners` network namespace, where the proxy is published
in_ns() { nsenter "--net=$NETNS" "$@"; }
# inspect_field TEMPLATE: one field of the proxy container, empty when there is none
inspect_field() { docker inspect --format "$1" "$SERVICE_CONTAINER" 2>/dev/null || true; }

service_unit() {
  local state active result restarts
  section 'Unit and container'
  state=$(systemctl is-enabled "$SERVICE_UNIT" 2>&1 || true)
  if [[ $state == enabled ]]; then pass "$SERVICE_UNIT is enabled"; else fail "$SERVICE_UNIT is '$state' (set PROXY_IMAGE in runners.env, then sudo ./install.sh)"; fi
  active=$(systemctl is-active "$SERVICE_UNIT" 2>&1 || true)
  result=$(systemctl show "$SERVICE_UNIT" -p Result --value 2>/dev/null || true)
  restarts=$(systemctl show "$SERVICE_UNIT" -p NRestarts --value 2>/dev/null || true)
  note "ActiveState=$active Result=$result NRestarts=${restarts:-?}"
  if [[ $active == active ]]; then pass "$SERVICE_UNIT is active"; else
    fail "$SERVICE_UNIT is '$active'"
    show "$(systemctl status "$SERVICE_UNIT" --no-pager -n 0 2>&1 | head -n 12)"
    return 1
  fi
  if [[ $(inspect_field '{{.State.Running}}') == true ]]; then pass "container $SERVICE_CONTAINER is running (started $(inspect_field '{{.State.StartedAt}}'))"; else
    fail "container $SERVICE_CONTAINER is not running"
    return 1
  fi
  local want have
  want=$(setting PROXY_IMAGE)
  have=$(inspect_field '{{.Config.Image}}')
  if [[ -n $want && $have == "$want" ]]; then pass 'the container runs the image pinned in PROXY_IMAGE'; else
    fail "the container runs '$have', PROXY_IMAGE is '$want' (sudo systemctl restart $SERVICE_UNIT)"
  fi
  if [[ -n $restarts && $restarts =~ ^[0-9]+$ ]] && ((restarts > 3)); then note "the unit restarted $restarts times since it started: check journalctl -u $SERVICE_UNIT"; fi
}

service_hardening() {
  local v mounts gen src nmounts
  section 'Container hardening (acceptance 7)'
  v=$(inspect_field '{{.Config.User}}')
  if [[ $v == 13:13 ]]; then pass 'runs as 13:13 (the proxy user and group), not root'; else fail "runs as '${v:-root}', expected 13:13"; fi
  v=$(inspect_field '{{.HostConfig.ReadonlyRootfs}}')
  if [[ $v == true ]]; then pass 'read-only root filesystem'; else fail "ReadonlyRootfs=$v"; fi
  v=$(inspect_field '{{json .HostConfig.CapDrop}}')
  if [[ $v == '["ALL"]' ]]; then pass 'CapDrop: ALL'; else fail "CapDrop=$v"; fi
  v=$(inspect_field '{{json .HostConfig.CapAdd}}')
  if [[ $v == null || $v == '[]' ]]; then pass 'no added capabilities'; else fail "CapAdd=$v"; fi
  v=$(inspect_field '{{json .HostConfig.SecurityOpt}}')
  if grep -q 'no-new-privileges' <<<"$v"; then pass 'no-new-privileges is set'; else fail "SecurityOpt=$v"; fi
  v=$(inspect_field '{{.HostConfig.Privileged}}')
  if [[ $v == false ]]; then pass 'not privileged'; else fail "Privileged=$v"; fi
  v=$(inspect_field '{{.HostConfig.NetworkMode}} {{.HostConfig.PidMode}} {{.HostConfig.IpcMode}}')
  note "NetworkMode PidMode IpcMode: $v"
  if grep -qw host <<<"$v"; then fail "the container shares a host namespace: $v"; else pass 'own network, PID and IPC namespaces (none shared with the host)'; fi
  v=$(inspect_field '{{.HostConfig.Memory}} {{.HostConfig.PidsLimit}}')
  if [[ $v == '1073741824 256' ]]; then pass 'memory limit 1 GiB, at most 256 processes'; else fail "Memory/PidsLimit: $v (expected 1073741824 256)"; fi
  v=$(inspect_field '{{json .HostConfig.Tmpfs}}')
  if grep -q '/run/squid' <<<"$v"; then pass 'a tmpfs on /run/squid'; else fail "Tmpfs=$v"; fi

  mounts=$(inspect_field '{{range .Mounts}}{{.Type}} {{if .Name}}{{.Name}}{{else}}-{{end}} {{.Source}} {{.Destination}} {{.RW}}{{"\n"}}{{end}}')
  nmounts=$(grep -c . <<<"$mounts" || true)
  note "mounts (type, volume name, destination, writable):"
  show "$(awk '{ print $1, ($2 == "" ? "-" : $2), $4, $5 }' <<<"$mounts")"
  if ((nmounts == 3)); then pass 'exactly three mounts'; else fail "$nmounts mounts, expected exactly 3"; fi
  if grep -q 'docker.sock' <<<"$mounts"; then fail 'the Docker socket is mounted into the proxy'; else pass 'the Docker socket is not mounted'; fi
  if awk '$1 == "volume" && $2 == "squid-cache" && $4 == "/var/spool/squid" && $5 == "true"' <<<"$mounts" | grep -q .; then pass 'volume squid-cache on /var/spool/squid'; else fail 'squid-cache is not mounted on /var/spool/squid'; fi
  gen=$(readlink -f "$CA_BASE/active" 2>/dev/null || true)
  src=$(awk '$4 == "/etc/squid/ca" && $5 == "false" { print $3 }' <<<"$mounts")
  if [[ -n $src && $src == "$gen" ]]; then pass 'the active CA generation is mounted read-only on /etc/squid/ca'; else
    fail "the CA mount is '${src:-missing or writable}', the active generation is '$gen' (restart $SERVICE_UNIT after a CA change)"
  fi
  src=$(awk '$4 == "/etc/squid/allowlist/hosts.txt" && $5 == "false" { print $3 }' <<<"$mounts")
  if [[ -n $src && $src == "$gen/hosts.txt" ]]; then pass "the allowlist is the CA generation's snapshot, read-only"; else fail "the allowlist mount is '${src:-missing or writable}', expected $gen/hosts.txt"; fi
  if [[ -n $gen && $(stat -c '%a %u:%g' "$gen/ca.key") == '640 0:13' ]]; then pass 'ca.key is 0640 root:13'; else fail 'ca.key is not 0640 root:13'; fi
}

service_network() {
  local bindings listeners
  section 'Reachability (acceptance 8): only inside the runners namespace'
  if [[ ! -e $NETNS ]]; then
    fail "$NETNS does not exist (runners-netns.service)"
    return 1
  fi
  bindings=$(inspect_field '{{json .HostConfig.PortBindings}}')
  note "PortBindings: $bindings"
  if [[ $bindings == "{\"3128/tcp\":[{\"HostIp\":\"${PROXY_HOST%%:*}\",\"HostPort\":\"${PROXY_HOST##*:}\"}]}" ]]; then pass "published on $PROXY_HOST only"; else fail "unexpected port bindings (expected only $PROXY_HOST)"; fi
  listeners=$(in_ns ss -ltnH 2>/dev/null | awk '{ print $4 }' | grep ':3128$' || true)
  note "listening on port 3128 in the runners namespace: ${listeners:-nothing}"
  if [[ $listeners == "${PROXY_HOST}" ]]; then pass "the only listener on 3128 in the runners namespace is $PROXY_HOST"; else fail "listeners on 3128 in the runners namespace: ${listeners:-none}, expected only $PROXY_HOST"; fi
  if in_ns timeout 5 bash -c "exec 3<>/dev/tcp/${PROXY_HOST%%:*}/${PROXY_HOST##*:}" 2>/dev/null; then pass 'a TCP connect from inside the runners namespace works'; else fail 'a TCP connect from inside the runners namespace fails'; fi
  if timeout 5 bash -c "exec 3<>/dev/tcp/${PROXY_HOST%%:*}/${PROXY_HOST##*:}" 2>/dev/null; then fail "the shared WSL namespace can reach $PROXY_HOST"; else pass "from the shared WSL namespace $PROXY_HOST is unreachable"; fi
  if [[ -z $(ss -ltnH 2>/dev/null | awk '{ print $4 }' | grep ':3128$' || true) ]]; then pass 'nothing listens on port 3128 in the shared WSL namespace'; else fail 'something listens on port 3128 in the shared WSL namespace'; fi
}

# s_client HOST [CAFILE]: TLS to HOST:443 through the proxy from inside the runners namespace
s_client() {
  local host=$1 cafile=${2:-} strict=${3:-}
  in_ns timeout 90 openssl s_client -proxy "$PROXY_HOST" -connect "$host:443" -servername "$host" \
    -verify_hostname "$host" -verify_return_error ${strict:+-x509_strict} ${cafile:+-CAfile "$cafile"} </dev/null 2>&1 || true
}

service_behaviour() {
  local gen out issuer start v verdicts i n
  gen=$(readlink -f "$CA_BASE/active" 2>/dev/null || true)
  section 'Behaviour through the proxy (probes run inside the runners namespace)'
  if [[ ! -r $gen/ca.pem ]]; then
    fail 'no active CA certificate to test with'
    return 1
  fi

  # Every host the proxy decrypts: the leaf must come from the local CA and verify, chain and host name,
  # against it. A leaf that names anything outside the allowlist fails the CA's name constraints.
  while read -r host; do
    [[ -n $host && $host != '#'* ]] || continue
    out=$(s_client "$host" "$gen/ca.pem" strict)
    issuer=$(grep -m1 '^ *i:' <<<"$out" || true)
    if grep -q 'gh-runners proxy CA' <<<"$issuer" && grep -q 'Verify return code: 0 (ok)' <<<"$out"; then
      pass "$host is intercepted: a leaf from the local CA that verifies (chain, host name, and OpenSSL strict mode as Python 3.13+ applies it)"
    else
      fail "$host was not served with a certificate from the local CA that verifies:"
      show "$(grep -E 'Verify return code|verify error|^ *i:|CONNECT|HTTP/' <<<"$out" | head -n 6)"
    fi
  done <"$gen/hosts.txt"

  out=$(s_client "$TUNNEL_TEST_HOST")
  issuer=$(grep -m1 '^ *i:' <<<"$out" || true)
  note "$TUNNEL_TEST_HOST (not allowlisted):${issuer:+ $issuer}"
  if [[ -n $issuer ]] && ! grep -q 'gh-runners proxy CA' <<<"$issuer" && grep -q 'Verify return code: 0 (ok)' <<<"$out"; then
    pass "$TUNNEL_TEST_HOST is tunnelled: the real issuer, verified against the system trust store"
  else
    fail "$TUNNEL_TEST_HOST did not come through with its real certificate"
    show "$(grep -E 'Verify return code|verify error|^ *i:|CONNECT|HTTP/' <<<"$out" | head -n 6)"
    # Control: the same handshake without the proxy. If that fails too, the host is the problem, not the proxy.
    if ! in_ns timeout 30 openssl s_client -connect "$TUNNEL_TEST_HOST:443" -servername "$TUNNEL_TEST_HOST" </dev/null 2>&1 | grep -q '^ *i:'; then
      note "control: $TUNNEL_TEST_HOST does not complete a TLS handshake without the proxy either, so this is not a proxy fault"
    fi
  fi

  # A GitHub host outside the allowlist. Not api.github.com: that one is in PROXY_NO_PROXY, so a connection to it
  # in the proxy log means a job bypassed the bypass, and `check-phase7.sh stats` reports exactly that. A probe
  # of ours would show up there as a false alarm (every client appears as 172.31.0.1, jobs and probes alike).
  out=$(s_client raw.githubusercontent.com)
  issuer=$(grep -m1 '^ *i:' <<<"$out" || true)
  if [[ -n $issuer ]] && ! grep -q 'gh-runners proxy CA' <<<"$issuer"; then pass 'raw.githubusercontent.com (a GitHub host outside the allowlist) is not intercepted either'; else fail 'raw.githubusercontent.com got a certificate from the local CA'; fi

  # Two public requests that stay in the (disposable) cache, then two with a bogus Authorization header.
  start=$(date +%s)
  for i in 1 2; do
    v=$(in_ns curl -sS --max-time 90 --proxy "http://$PROXY_HOST" --cacert "$gen/ca.pem" -o /dev/null -w '%{http_code}' "$CACHE_TEST_URL" 2>&1 || true)
    [[ $v == 200 ]] || fail "request $i for $CACHE_TEST_URL answered '$v'"
  done
  for i in 3 4; do
    in_ns curl -sS --max-time 90 --proxy "http://$PROXY_HOST" --cacert "$gen/ca.pem" -H 'Authorization: Bearer check-phase7' \
      -o /dev/null "$CACHE_TEST_URL" >/dev/null 2>&1 || true
  done
  sleep 1
  mapfile -t verdicts < <(docker logs "$SERVICE_CONTAINER" 2>/dev/null | awk -v s="$start" '$1 >= s && $7 ~ /left-pad-1\.3\.0\.tgz$/ { split($4, r, "/"); print r[1] }')
  n=${#verdicts[@]}
  note "cache verdicts for the four requests (two plain, two with Authorization): ${verdicts[*]:-none}"
  if ((n == 4)); then
    if [[ ${verdicts[1]} == *HIT* ]]; then pass 'the second plain request is a cache hit'; else fail "the second plain request was ${verdicts[1]}, expected a hit"; fi
    if [[ ${verdicts[2]} != *HIT* && ${verdicts[3]} != *HIT* ]]; then pass 'requests with an Authorization header are never served from the cache'; else fail "an Authorization request was a hit: ${verdicts[2]} ${verdicts[3]}"; fi
  else
    fail "expected 4 log lines for the test requests, found $n"
  fi

  # apt traffic over plain HTTP: a package from a listed mirror is cached (the first request may already be a hit
  # from an earlier run), a host that is not listed never is.
  start=$(date +%s)
  for i in 1 2; do
    v=$(in_ns curl -sS --max-time 90 --proxy "http://$PROXY_HOST" -o /dev/null -w '%{http_code}' "$APT_TEST_URL" 2>&1 || true)
    [[ $v == 200 ]] || fail "plain HTTP request $i for $APT_TEST_URL answered '$v'"
  done
  for i in 1 2; do in_ns curl -sS --max-time 30 --proxy "http://$PROXY_HOST" -o /dev/null http://example.com/ >/dev/null 2>&1 || true; done
  sleep 1
  mapfile -t verdicts < <(docker logs "$SERVICE_CONTAINER" 2>/dev/null | awk -v s="$start" '$1 >= s && $7 ~ /hello_2\.10-3_amd64\.deb$/ { split($4, r, "/"); print r[1] }')
  note "cache verdicts for the two plain HTTP package requests: ${verdicts[*]:-none}"
  if ((${#verdicts[@]} == 2)) && [[ ${verdicts[1]} == *HIT* ]]; then pass 'a package from a listed apt mirror is cached over plain HTTP (second request a hit)'; else fail "the second plain HTTP package request was not a cache hit: ${verdicts[*]:-no log line}"; fi
  mapfile -t verdicts < <(docker logs "$SERVICE_CONTAINER" 2>/dev/null | awk -v s="$start" '$1 >= s && $7 == "http://example.com/" { split($4, r, "/"); print r[1] }')
  if ((${#verdicts[@]} == 2)) && [[ ${verdicts[0]} != *HIT* && ${verdicts[1]} != *HIT* ]]; then pass 'plain HTTP to a host outside the mirror list is never cached'; else fail "plain HTTP to example.com: ${verdicts[*]:-no log line}"; fi

  v=$(in_ns curl -sS --max-time 30 --proxy "http://$PROXY_HOST" -o /dev/null -w '%{http_code}' http://example.com:8080/ 2>&1 || true)
  if [[ $v == 403 ]]; then pass 'a plain request to port 8080 is refused (403)'; else fail "port 8080 answered '$v', expected 403"; fi
  # A denied CONNECT is answered "200 Connection established" and refused with a 403 inside the bumped
  # connection (Squid does that to show an error page); a verifying client fails TLS: the local CA
  # cannot vouch for example.com.
  v=$(in_ns curl -sk --max-time 30 --proxy "http://$PROXY_HOST" --proxytunnel -o /dev/null -w '%{http_code}' https://example.com:8443/ 2>/dev/null || true)
  if [[ $v == 403 ]]; then pass 'CONNECT to port 8443 is refused (403 inside the connection)'; else fail "CONNECT to 8443: inner status '$v', expected 403"; fi
  v=0
  in_ns curl -s --max-time 30 --proxy "http://$PROXY_HOST" --proxytunnel --cacert "$gen/ca.pem" -o /dev/null https://example.com:8443/ >/dev/null 2>&1 || v=$?
  if [[ $v == 60 ]]; then pass 'and a verifying client fails TLS there (curl exit 60): the local CA does not vouch for example.com'; else fail "a verifying client got curl exit $v, expected 60"; fi
}

service_disk() {
  local cache_mb root avail_mb need_mb
  section 'Disk'
  cache_mb=$(setting PROXY_CACHE_MB)
  cache_mb=${cache_mb:-40000}
  root=$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || echo /var/lib/docker)
  avail_mb=$(df -Pk "$root" | awk 'NR == 2 { print int($4 / 1024) }')
  need_mb=$((cache_mb + cache_mb / 5))
  note "free at $root: $avail_mb MB; PROXY_CACHE_MB=$cache_mb (plus 20 %: $need_mb MB)"
  if ((avail_mb >= need_mb)); then pass 'enough free space for the cache plus 20 %'; else fail 'less free space than the cache plus 20 %: lower PROXY_CACHE_MB or free disk space'; fi
  note "cache volume: $(docker system df -v 2>/dev/null | awk '$1 == "squid-cache" { print $NF " in use" }' | head -n 1)"
}

check_service() {
  if ((EUID != 0)) && [[ -z ${CHECK_ALLOW_NONROOT:-} ]]; then
    fail 'run as root: sudo scripts/check-phase7.sh service'
    return
  fi
  PROXY_HOST=$(setting PROXY_ADDR)
  PROXY_HOST=${PROXY_HOST:-172.31.0.1:3128}
  if service_unit; then
    service_hardening
    service_network || true
    service_behaviour || true
  fi
  service_disk
}

# --- part: slots -------------------------------------------------------------------------------
SLOT_LIB_DIR=/usr/local/lib/gh-runners
SLOT_UNIT_TEMPLATE=gh-runner@1.service

# in_list ITEM LIST: ITEM is one of the comma-separated entries of LIST.
in_list() { [[ ",$2," == *",$1,"* ]]; }

slots_config() {
  local enabled addr nop missing want
  section 'Slot wiring: configuration (runners.env)'
  enabled=$(setting PROXY_ENABLED)
  addr=$(setting PROXY_ADDR)
  nop=$(setting PROXY_NO_PROXY)
  case ${enabled:-false} in
    true) pass 'PROXY_ENABLED=true: slots use the proxy when it runs and the image supports it' ;;
    false) pass 'PROXY_ENABLED=false: slots run uncached (switch on after this part passes)' ;;
    *) fail "PROXY_ENABLED is '$enabled': only the exact value true switches the proxy on, anything else means off" ;;
  esac
  addr=${addr:-172.31.0.1:3128}
  if [[ $addr =~ ^172\.31\.0\.[0-9]{1,3}:[0-9]{1,5}$ ]]; then pass "PROXY_ADDR=$addr is on the runner daemon's docker0"; else fail "PROXY_ADDR '$addr' is not 172.31.0.x:port"; fi
  missing=''
  for want in github.com .github.com api.github.com .actions.githubusercontent.com .blob.core.windows.net ghcr.io 172.31.0.1; do
    in_list "$want" "$nop" || missing+=" $want"
  done
  if [[ -z $missing ]]; then pass 'PROXY_NO_PROXY bypasses the GitHub control plane, Actions storage, ghcr.io and the runner daemon'; else
    fail "PROXY_NO_PROXY lacks:$missing (see config/runners.env.example)"
  fi
}

slots_image() {
  local image label
  section 'Slot wiring: runner image'
  image=$(setting RUNNER_IMAGE)
  if [[ $image =~ @sha256:[0-9a-f]{64}$ ]]; then pass 'RUNNER_IMAGE is pinned by digest'; else
    fail 'RUNNER_IMAGE is not pinned by digest'
    return
  fi
  if ! docker image inspect "$image" >/dev/null 2>&1; then
    fail "RUNNER_IMAGE is not on the runner daemon yet (sudo docker pull $image)"
    return
  fi
  label=$(docker image inspect -f '{{index .Config.Labels "gh-runners.proxy-trust"}}' "$image" 2>/dev/null || true)
  if [[ $label == 1 ]]; then pass 'the runner image carries gh-runners.proxy-trust=1 (it installs the proxy CA before it starts dockerd)'; else
    fail "the runner image has no gh-runners.proxy-trust=1 label (it predates Phase 7 step 4): build and pin the new image first"
  fi
}

slots_installed() {
  local f unit_after
  section 'Slot wiring: installed files'
  for f in slot-run.sh proxy.sh; do
    if [[ -f $SLOT_LIB_DIR/$f ]] && cmp -s "$REPO_DIR/slots/lib/$f" "$SLOT_LIB_DIR/$f"; then pass "$SLOT_LIB_DIR/$f matches this checkout"; else
      fail "$SLOT_LIB_DIR/$f is missing or differs from this checkout (sudo ./install.sh)"
    fi
  done
  unit_after=$(systemctl show "$SLOT_UNIT_TEMPLATE" -p After --value 2>/dev/null || true)
  if [[ " $unit_after " == *' runners-proxy.service '* ]]; then pass 'gh-runner@.service starts after runners-proxy.service'; else
    fail 'gh-runner@.service has no After=runners-proxy.service (sudo ./install.sh)'
  fi
}

slots_runtime() {
  local enabled addr containers c vars trust nproxied=0 nplain=0 n_in n_out reasons
  section 'Slot wiring: running slot containers'
  enabled=$(setting PROXY_ENABLED)
  addr=$(setting PROXY_ADDR)
  addr=${addr:-172.31.0.1:3128}
  containers=$(docker ps --filter label=gh-runners.slot --format '{{.Names}}' 2>/dev/null | sort || true)
  if [[ -z $containers ]]; then
    note 'no slot container is running (slots wait for a job only while registered)'
  else
    for c in $containers; do
      # Only the proxy variables leave this pipe: a slot container's environment also holds the JIT config.
      vars=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$c" 2>/dev/null | grep -E '^HTTPS_PROXY=' || true)
      trust=$(docker inspect -f '{{range .Mounts}}{{.Destination}} {{.RW}}{{"\n"}}{{end}}' "$c" 2>/dev/null | grep -c '^/run/proxy-trust false$' || true)
      if [[ $vars == "HTTPS_PROXY=http://$addr" && $trust == 1 ]]; then
        nproxied=$((nproxied + 1))
        note "$c: proxied (HTTPS_PROXY=http://$addr, trust mounted read-only)"
      elif [[ -z $vars && $trust == 0 ]]; then
        nplain=$((nplain + 1))
        note "$c: uncached (no proxy settings)"
      else
        fail "$c has inconsistent proxy wiring (variable: '${vars:-none}', trust mounts: $trust)"
      fi
    done
    case ${enabled:-false} in
      true)
        if ((nplain == 0)); then pass "PROXY_ENABLED=true and every running slot container ($nproxied) is proxied"; else
          note "$nplain slot container(s) are uncached: they started before the switch, or ran in degraded mode (journal below). A slot picks up changes at its next start, after its job."
        fi
        ;;
      *)
        if ((nproxied == 0)); then pass "PROXY_ENABLED is off and no slot container is proxied"; else
          note "$nproxied slot container(s) are still proxied: they started before the switch was turned off"
        fi
        ;;
    esac
  fi

  n_in=$(journalctl -u 'gh-runner@*.service' --since '24 hours ago' --no-pager -o cat 2>/dev/null | grep -c 'caching proxy in use' || true)
  n_out=$(journalctl -u 'gh-runner@*.service' --since '24 hours ago' --no-pager -o cat 2>/dev/null | grep -c 'caching proxy not used' || true)
  note "slot starts in the last 24 h: $n_in proxied, $n_out degraded"
  if [[ ${enabled:-false} == true && $n_out -gt 0 ]]; then
    reasons=$(journalctl -u 'gh-runner@*.service' --since '24 hours ago' --no-pager -o cat 2>/dev/null | grep 'caching proxy not used' | sed 's/^.*(\(.*\))$/\1/' | sort | uniq -c | sort -rn | head -n 5 || true)
    note 'reasons for degraded starts (count, reason):'
    show "$reasons"
  elif ((n_out == 0)); then
    pass 'no slot start fell back to degraded mode in the last 24 h'
  fi
}

check_slots() {
  slots_config
  slots_image
  slots_installed
  slots_runtime
}

# --- part: stats -------------------------------------------------------------------------------
# Read-only: summarises the access log in the journal (proxy/proxy-stats.sh) and checks what it
# says about the whole deployment. Prints host names of decrypted requests only, never paths.
check_stats() {
  local window=${ARG:-24 hours ago} stats kv n_keys offenders cache_mb used_mb limit_mb
  local requests hits bytes_hit errors tunnelled intercepted
  stats=$REPO_DIR/proxy/proxy-stats.sh
  section "Proxy statistics (journal of $SERVICE_UNIT since \"$window\")"
  if [[ ! -x $stats ]]; then
    fail "$stats is missing or not executable"
    return
  fi
  if ! kv=$("$stats" --since "$window" --kv 2>&1); then
    fail "proxy-stats.sh failed: $(head -n 3 <<<"$kv" | tr '\n' ' ')"
    return
  fi
  n_keys=$(grep -cE '^[a-z_]+=[0-9]+$' <<<"$kv" || true)
  kvget() { grep -m1 "^$1=" <<<"$kv" | cut -d= -f2; }
  requests=$(kvget requests) hits=$(kvget hits) bytes_hit=$(kvget bytes_hit) errors=$(kvget errors)
  tunnelled=$(kvget tunnelled) intercepted=$(kvget intercepted)
  if ((n_keys == 11)); then pass 'proxy-stats.sh runs and prints all its counters'; else fail "proxy-stats.sh printed $n_keys of 11 counters"; fi
  show "$("$stats" --since "$window" --top 10 2>&1)"

  if ((requests + tunnelled + intercepted == 0)); then
    fail "no access log line in the window: the proxy saw no traffic (is PROXY_ENABLED=true, did a job run since the slots restarted? see 'check-phase7.sh slots')"
    return
  fi
  pass "the access log is in the journal and parses: $requests request(s), $tunnelled tunnelled and $intercepted intercepted connection(s)"

  if ((hits > 0)); then
    pass "the cache has served $hits request(s), $bytes_hit bytes in total"
  else
    note 'no cache hit in this window yet: run the same workflow twice (or sudo scripts/accept-phase7.sh cache)'
  fi

  if ((errors == 0)); then
    pass 'no 5xx answer in the window'
  elif ((errors * 10 <= requests)); then
    note "$errors of $requests request(s) got a 5xx answer (upstream trouble is normal at this level)"
  else
    fail "$errors of $requests request(s) got a 5xx answer: look at the proxy log (journalctl -u $SERVICE_UNIT) for the cause"
  fi

  # Acceptance 2 for all jobs, not just one probe: traffic that must bypass the proxy never reached it.
  offenders=$("$stats" --since "$window" --tunnelled --top 100000 2>/dev/null |
    awk '/^  / && $1 ~ /(^|\.)github\.com$|^ghcr\.io$|\.actions\.githubusercontent\.com$|\.blob\.core\.windows\.net$|^pkg-containers\.githubusercontent\.com$/ { print $1 }' | sort -u | head -n 10 | tr '\n' ' ')
  if [[ -z $offenders ]]; then pass 'no request to the GitHub control plane, Actions storage or ghcr.io went through the proxy (they bypass it)'; else
    fail "traffic that must bypass the proxy reached it: $offenders(check PROXY_NO_PROXY and the job's own proxy settings)"
  fi

  cache_mb=$(setting PROXY_CACHE_MB)
  [[ $cache_mb =~ ^[0-9]+$ ]] || cache_mb=40000
  if used_mb=$(docker exec "$SERVICE_CONTAINER" du -sm /var/spool/squid 2>/dev/null | awk '{ print $1 }') && [[ $used_mb =~ ^[0-9]+$ ]]; then
    limit_mb=$((cache_mb + cache_mb / 10 + 100))
    note "cache directory: $used_mb MB used of PROXY_CACHE_MB=$cache_mb"
    if ((used_mb <= limit_mb)); then pass 'the cache directory is within its size limit'; else fail "the cache directory ($used_mb MB) is over PROXY_CACHE_MB ($cache_mb MB)"; fi
  else
    note "the cache directory size could not be read (is $SERVICE_CONTAINER running? see 'check-phase7.sh service')"
  fi
}

diagnostics() {
  section 'Diagnostics'
  local host
  host=$(hostname)
  if [[ $PART == image || $PART == all ]]; then
    printf -- '-- local proxy images\n'
    { docker images --digests --format 'table {{.Repository}}\t{{.Tag}}\t{{.Digest}}\t{{.Size}}' 2>&1 | grep -E 'REPOSITORY|runner-proxy' || true; } | sed "s|$host|<host>|g" | indent
  fi
  if [[ $PART == service || $PART == all ]]; then
    # Container state only. The proxy's access log lists the hosts the jobs talk to: not dumped here.
    printf -- '-- proxy container\n'
    { docker ps --filter name=runners-proxy --format 'table {{.Image}}\t{{.Status}}\t{{.Ports}}' 2>&1 || true; } | sed "s|$host|<host>|g" | indent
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
    service) check_service ;;
    slots) check_slots ;;
    stats) check_stats ;;
    all)
      check_image
      check_ca
      check_service
      check_slots
      check_stats
      ;;
  esac
  diagnostics
  section 'Summary'
  printf '%d passed, %d failed\n' "$PASS" "$FAIL"
  printf 'report saved to %s\n' "$REPORT"
  ((FAIL == 0))
}

case $PART in
  image | ca | service | slots | stats | all) ;;
  *) usage ;;
esac
tools=(openssl)
# Docker is only needed by the parts that run or inspect containers.
[[ $PART == ca ]] || tools+=(docker)
[[ $PART != service && $PART != all ]] || tools+=(nsenter curl ss)
[[ $PART != stats && $PART != all ]] || tools+=(journalctl)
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
