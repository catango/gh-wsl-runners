#!/usr/bin/env bash
# Phase 7 (caching proxy) acceptance scenarios that start containers or change state. Runs inside the
# gh-runners distro from a checkout, as root:   sudo scripts/accept-phase7.sh SCENARIO
#
#   proxied    (acceptance 1 and 2) A throwaway container started exactly like a slot's, with the
#              arguments the real slots/lib/proxy.sh produces (no JIT config, no registration, no
#              job): the local CA is the issuer for an allowlisted host (nodejs.org) and the real
#              issuer for another one (example.com), Python (SSL_CERT_FILE and the proxy variables)
#              reaches an allowlisted host, api.github.com goes direct and never shows in the proxy's
#              access log, and the inner dockerd has no proxy settings. Changes nothing on the host.
#   degraded   (acceptance 6) Needs PROXY_ENABLED=true and an idle slot. Stops runners-proxy.service,
#              restarts that idle slot, checks the journal warning, that the slot container has no proxy
#              settings and still reaches the internet directly, starts the proxy again, restarts the slot
#              again and checks that it is proxied (local CA as issuer from inside the slot container).
#              The proxy and the slot are running again at the end, also after Ctrl-C.
#
#   cache      (acceptance 4) Two throwaway containers, started like slots, download the same 28 MB Node
#              release tarball one after the other. The proxy log must show a miss (or an earlier hit)
#              and then a hit, both downloads must match the published SHA-256, and the traffic that
#              enters the `runners` namespace from the internet must be a fraction of the file size the
#              second time. Leaves one file in the proxy cache. Changes nothing else.
#   mise       (acceptance 5) A throwaway container, started like a slot, downloads one pinned,
#              checksum-verified mise release and runs `mise install` for Node and a JDK with
#              MISE_LOG_HTTP=1, then Node's own TLS (NODE_EXTRA_CA_CERTS) and `npm pack` reach the npm
#              registry through the proxy. Takes several minutes and leaves the downloads in the cache.
#   rotation   (acceptance 9) A rehearsal of the staged CA rotation on a throwaway second proxy
#              (port 3129, own volumes) with a throwaway CA under the report directory: stage, start a
#              long-running client that trusts both CAs, activate the new CA under it, clean up. The
#              client must see no failed request and switch from the old CA to the new one without a
#              restart. The live proxy, the real CA and the slots are not touched. (The 24 h gap
#              between stage and activate is not simulated: `activate --force`.)
#
# It never reads the CA key, the App key, a token or a JIT config, and never prints the environment of a
# slot container. The proxy access log is only counted, not printed. Report: $OUT_DIR/report.txt
# (default /tmp/gh-runners-accept7-<time>, mode 0700), host name masked.
# Helpers called through wait_until and the EXIT trap look unreachable to shellcheck.
# shellcheck disable=SC2317
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCENARIO=${1:-}
OUT_DIR=${OUT_DIR:-/tmp/gh-runners-accept7-$(date +%Y%m%d-%H%M%S)}
REPORT=$OUT_DIR/report.txt
# CONFIG_DIR is overridable for the dry runs of this script with stub tools; the hosts use the default.
CONFIG_DIR=${CONFIG_DIR:-/etc/gh-runners}
RUNNERS_ENV=${RUNNERS_ENV:-$CONFIG_DIR/runners.env}
PROXY_UNIT=runners-proxy.service
PROXY_CONTAINER=runners-proxy
LISTEN_TIMEOUT=${LISTEN_TIMEOUT:-180}

PASS=0
FAIL=0
PROXY_WAS_ACTIVE=0
PROXY_TOUCHED=0

pass() {
  printf '[PASS] %s\n' "$1"
  PASS=$((PASS + 1))
}
fail() {
  printf '[FAIL] %s\n' "$1"
  FAIL=$((FAIL + 1))
}
section() { printf '\n== %s\n' "$1"; }
note() { printf '       %s\n' "$1"; }
indent() { sed 's/^/       /'; }
show() { [[ -z $1 ]] || printf '%s\n' "$1" | indent; }
now() { date '+%Y-%m-%d %H:%M:%S'; }
mask() { sed -u -e "s|$(hostname)|<host>|g"; }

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

# wait_until LIMIT STEP CMD...: run CMD (in this shell) every STEP seconds until it succeeds.
wait_until() {
  local limit=$1 step=$2 start=$SECONDS
  shift 2
  while ! "$@"; do
    ((SECONDS - start < limit)) || return 1
    sleep "$step"
  done
}

proxy_answers() { # a TCP connect to the proxy from inside the runners namespace
  local addr
  addr=$(setting PROXY_ADDR)
  addr=${addr:-172.31.0.1:3128}
  # The $0 and $1 belong to the inner shell, which gets host and port as arguments.
  # shellcheck disable=SC2016
  nsenter --net=/run/netns/runners -- timeout 3 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "${addr%:*}" "${addr##*:}" 2>/dev/null
}

# restore: leave the host as the scenario found it. Called from the EXIT trap.
restore() {
  if [[ $PROXY_TOUCHED == 1 && $PROXY_WAS_ACTIVE == 1 ]]; then
    systemctl start "$PROXY_UNIT" >/dev/null 2>&1 || true
  fi
  docker rm -f gh-accept-proxied gh-accept-cache-1 gh-accept-cache-2 gh-accept-mise gh-accept-rot-client >/dev/null 2>&1 || true
  rot_teardown
}

preflight() {
  preflight_base || return 1
  proxy_preflight
}

preflight_base() {
  section 'Preflight'
  local tool ok=1
  for tool in docker systemctl journalctl nsenter curl; do
    command -v "$tool" >/dev/null 2>&1 || {
      fail "$tool not found"
      ok=0
    }
  done
  if ((EUID != 0)); then
    fail "run as root: sudo scripts/accept-phase7.sh $SCENARIO"
    return 1
  fi
  [[ -f $RUNNERS_ENV ]] || {
    fail "$RUNNERS_ENV does not exist"
    return 1
  }
  [[ $ok == 1 ]] || return 1
}

proxy_preflight() { # the live proxy must be running: every scenario but rotation starts from it
  if [[ $(systemctl is-active "$PROXY_UNIT" 2>/dev/null || true) == active ]]; then
    PROXY_WAS_ACTIVE=1
    pass "$PROXY_UNIT is active"
  elif [[ $SCENARIO == degraded ]]; then
    fail "$PROXY_UNIT is not active: the degraded scenario starts from a running proxy"
    return 1
  else
    fail "$PROXY_UNIT is not active: run sudo scripts/check-phase7.sh service first"
    return 1
  fi
}

# slot_opts [NAME=value ...]: the `docker run` arguments a slot would get, from slots/lib/proxy.sh of this
# checkout with PROXY_ENABLED=true: in SLOT_OPTS, with the runner image in SLOT_IMAGE. NAME=value
# arguments override settings from runners.env (the rotation rehearsal points the proxy address and the
# CA directory at its throwaway proxy). Prints what proxy.sh logged; returns 1 (after a FAIL line) unless
# it selected proxied mode.
SLOT_OPTS=()
SLOT_IMAGE=''
slot_opts() {
  local tmp kv
  SLOT_OPTS=()
  SLOT_IMAGE=$(setting RUNNER_IMAGE)
  if [[ ! $SLOT_IMAGE =~ @sha256:[0-9a-f]{64}$ ]]; then
    fail 'RUNNER_IMAGE is not pinned by digest'
    return 1
  fi
  tmp=$(mktemp)
  (
    load_env "$RUNNERS_ENV"
    export PROXY_ENABLED=true RUNNER_IMAGE=$SLOT_IMAGE
    # shellcheck disable=SC2163  # each argument is a complete NAME=value assignment
    for kv in "$@"; do export "$kv"; done
    # shellcheck source=../slots/lib/proxy.sh
    # shellcheck source-path=SCRIPTDIR
    . "$REPO_DIR/slots/lib/proxy.sh"
    log() { printf '%s\n' "$*"; }
    proxy_setup
    printf '%s\0' "${proxy_opts[@]}" >"$tmp.opts"
  ) >"$tmp" 2>&1 || true
  show "$(<"$tmp")"
  if [[ -s $tmp.opts ]] && grep -q 'caching proxy in use' "$tmp"; then
    mapfile -d '' SLOT_OPTS <"$tmp.opts"
    rm -f "$tmp" "$tmp.opts"
    return 0
  fi
  fail 'proxy.sh did not select proxied mode (reason above): is the runner image pinned to the one with the label?'
  rm -f "$tmp" "$tmp.opts"
  return 1
}

# --- scenario: proxied -------------------------------------------------------------------------
# The probe runs as the runner user inside the container, after the entrypoint installed the CA and
# started the inner dockerd. Each result is one "probe.NAME=value" line.
read -r -d '' PROBE <<'EOF' || true
cd /tmp
e=$(mktemp)
code=$(curl -sv -o /dev/null -m 60 -w '%{http_code}' https://nodejs.org/dist/index.json 2>"$e") && rc=0 || rc=$?
echo "probe.allow_rc=$rc"
echo "probe.allow_code=$code"
echo "probe.allow_issuer=$(grep -m1 -i 'issuer:' "$e" | sed 's/^.*issuer: *//')"
code=$(curl -sv -o /dev/null -m 60 -w '%{http_code}' https://example.com 2>"$e") && rc=0 || rc=$?
echo "probe.other_rc=$rc"
echo "probe.other_code=$code"
echo "probe.other_issuer=$(grep -m1 -i 'issuer:' "$e" | sed 's/^.*issuer: *//')"
code=$(curl -sS -o /dev/null -m 60 -w '%{http_code}' https://api.github.com 2>"$e") && rc=0 || rc=$?
echo "probe.github_rc=$rc"
echo "probe.github_code=$code"
echo "probe.pip=$(python3 -m pip download --no-deps -q -d /tmp/pipdl six >/dev/null 2>&1 && echo ok || echo failed)"
echo "probe.python_strict=$(python3 -c 'import urllib.request as u; print(u.urlopen("https://registry.npmjs.org/left-pad", timeout=60).status)' 2>&1 | tail -n 1)"
echo "probe.dockerd_proxy=[$(docker info --format '{{.HTTPProxy}}|{{.HTTPSProxy}}' 2>&1)]"
echo "probe.hub_pull=$(docker pull -q hello-world >/dev/null 2>&1 && echo ok || echo failed)"
echo "probe.https_proxy=${HTTPS_PROXY:-}"
echo "probe.no_proxy=${NO_PROXY:-}"
EOF

proxy_log_count() { # proxy_log_count PATTERN: lines of the proxy access log that mention PATTERN (a count only)
  docker logs "$PROXY_CONTAINER" 2>&1 | grep -c -- "$1" || true
}

scenario_proxied() {
  local image out before_gh before_node after_gh after_node
  local -a opts
  preflight || return 0

  section 'Arguments the slots would use (slots/lib/proxy.sh from this checkout)'
  slot_opts || return 0
  pass 'proxy.sh selects proxied mode'
  image=$SLOT_IMAGE
  opts=("${SLOT_OPTS[@]}")

  section 'Throwaway container started like a slot (privileged, own dockerd, no JIT config)'
  before_gh=$(proxy_log_count 'api.github.com')
  before_node=$(proxy_log_count 'nodejs.org/dist/index.json')
  note 'starting; the entrypoint installs the CA and starts dockerd first (about 15 s) ...'
  out=$(docker run --rm --name gh-accept-proxied --privileged -v /var/lib/docker --cpus 2 --memory 2g \
    "${opts[@]}" "$image" bash -c "$PROBE" 2>&1) || true
  after_gh=$(proxy_log_count 'api.github.com')
  after_node=$(proxy_log_count 'nodejs.org/dist/index.json')
  note 'container output (trust and warnings only):'
  show "$(grep -E '^entrypoint:' <<<"$out" || true)"
  v() { sed -n "s/^probe\\.$1=//p" <<<"$out" | head -n 1; }

  if grep -q '^entrypoint: proxy: trusting [1-9]' <<<"$out"; then pass 'the entrypoint installed the proxy CA certificate(s)'; else fail 'the entrypoint did not report installing the CA'; fi
  note "allowlisted host (nodejs.org): curl exit $(v allow_rc), HTTP $(v allow_code), issuer: $(v allow_issuer)"
  if [[ $(v allow_rc) == 0 && $(v allow_code) == 200 ]]; then pass 'nodejs.org works through the proxy with the local CA trusted'; else fail 'nodejs.org through the proxy failed'; fi
  if [[ $(v allow_issuer) == *'gh-runners proxy CA'* ]]; then pass 'its certificate is issued by the local proxy CA (acceptance 1)'; else fail 'the issuer is not the local proxy CA'; fi
  note "other host (example.com): curl exit $(v other_rc), HTTP $(v other_code), issuer: $(v other_issuer)"
  if [[ $(v other_rc) == 0 && -n $(v other_issuer) && $(v other_issuer) != *'gh-runners proxy CA'* ]]; then pass 'example.com is tunnelled: its real issuer (acceptance 1)'; else fail 'example.com did not show its real issuer'; fi
  note "api.github.com: curl exit $(v github_rc), HTTP $(v github_code)"
  if [[ $(v github_rc) == 0 && $(v github_code) == 200 ]]; then pass 'api.github.com is reachable (NO_PROXY, direct)'; else fail 'api.github.com is not reachable from the container'; fi
  if [[ $before_gh == "$after_gh" ]]; then pass "api.github.com never reached the proxy (access log lines: $before_gh before, $after_gh after) (acceptance 2)"; else
    fail "the proxy log gained $((after_gh - before_gh)) api.github.com line(s): it should be in NO_PROXY"
  fi
  if ((after_node > before_node)); then pass 'the nodejs.org request is in the proxy access log'; else fail 'the nodejs.org request is not in the proxy access log'; fi
  if [[ $(v pip) == ok ]]; then pass 'pip downloads from files.pythonhosted.org through the proxy (PIP_CERT)'; else fail 'pip could not download through the proxy'; fi
  if [[ $(v python_strict) == 200 ]]; then pass 'Python with its default (strict) TLS context trusts the local CA: urllib, requests, httpx and aiohttp work'; else
    fail "Python's default TLS context rejects the proxy's certificates: $(v python_strict)"
    note 'Strict verification needs an Authority Key Identifier on the leaf: the proxy image must have the certificate helper of design amendment 12.'
  fi
  if [[ $(v dockerd_proxy) == '[|]' ]]; then pass 'the inner dockerd has no proxy settings'; else fail "the inner dockerd reports: $(v dockerd_proxy)"; fi
  if [[ $(v hub_pull) == ok ]]; then pass 'the inner dockerd pulls from Docker Hub (the mirror path) with the proxy variables set around it'; else fail 'the inner dockerd could not pull hello-world'; fi
  note "HTTPS_PROXY in the container: $(v https_proxy)"
  note "NO_PROXY in the container: $(v no_proxy)"
  if [[ -z $(docker ps -aq --filter name=gh-accept-proxied) ]]; then pass 'the throwaway container is gone'; else fail 'the throwaway container is still there'; fi
}

# --- scenario: degraded ------------------------------------------------------------------------
slot_idle() { # slot_idle N: its container runs and the runner is waiting for a job
  local logs
  logs=$(docker logs "gh-runner-$1" 2>&1) || return 1
  grep -q 'Listening for Jobs' <<<"$logs" && ! grep -q 'Running job' <<<"$logs"
}
slot_env_proxy() { # the HTTPS_PROXY of a slot container, nothing else of its environment
  docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "gh-runner-$1" 2>/dev/null | grep -E '^HTTPS_PROXY=' || true
}
slot_trust_mounts() {
  docker inspect -f '{{range .Mounts}}{{.Destination}}{{"\n"}}{{end}}' "gh-runner-$1" 2>/dev/null | grep -c '^/run/proxy-trust$' || true
}
restart_slot() { # restart_slot N: restart it and wait until its new container listens
  local n=$1
  systemctl restart "gh-runner@$n.service"
  sleep 5
  wait_until "$LISTEN_TIMEOUT" 3 slot_idle "$n"
}

scenario_degraded() {
  local slots n slot='' mark journal v issuer
  preflight || return 0
  if [[ $(setting PROXY_ENABLED) != true ]]; then
    fail 'PROXY_ENABLED is not true in runners.env: set it, then run this again (the real slots read it)'
    return 0
  fi
  slots=$(setting SLOT_COUNT)
  for ((n = 1; n <= ${slots:-3}; n++)); do
    if slot_idle "$n"; then
      slot=$n
      break
    fi
  done
  if [[ -z $slot ]]; then
    fail 'no slot is idle and listening: wait for the running jobs to finish (a restart would kill a job), then run this again'
    return 0
  fi
  pass "slot $slot is idle and listening: it is the one this scenario restarts"

  section 'Proxy stopped: the slot starts in degraded mode'
  mark=$(now)
  PROXY_TOUCHED=1
  if systemctl stop "$PROXY_UNIT"; then pass "$PROXY_UNIT stopped"; else
    fail "could not stop $PROXY_UNIT"
    return 0
  fi
  if ! proxy_answers; then pass 'nothing answers on the proxy address any more'; else fail 'the proxy address still answers'; fi
  if restart_slot "$slot"; then pass "slot $slot restarted and is listening for a job again"; else
    fail "slot $slot did not come back within ${LISTEN_TIMEOUT}s"
    show "$(journalctl -u "gh-runner@$slot.service" --since "$mark" --no-pager -o cat 2>&1 | tail -n 15)"
    return 0
  fi
  journal=$(journalctl -u "gh-runner@$slot.service" --since "$mark" --no-pager -o cat 2>&1 || true)
  show "$(grep -E 'caching proxy' <<<"$journal" || true)"
  if grep -q 'caching proxy not used' <<<"$journal"; then pass 'the journal has the degraded-mode warning'; else fail 'no degraded-mode warning in the journal'; fi
  if [[ -z $(slot_env_proxy "$slot") && $(slot_trust_mounts "$slot") == 0 ]]; then pass 'the slot container has no proxy variables and no trust mount'; else fail 'the slot container is wired for the proxy although the proxy was down'; fi
  if [[ $(systemctl show "gh-runner@$slot.service" -p ActiveState --value) == active ]]; then pass "gh-runner@$slot is active (a missing proxy does not stop a slot)"; else fail "gh-runner@$slot is not active"; fi
  v=$(docker exec "gh-runner-$slot" curl -sS -o /dev/null -m 60 -w '%{http_code}' https://nodejs.org/dist/index.json 2>&1 || true)
  if [[ $v == 200 ]]; then pass 'a job in that container reaches the internet directly (HTTP 200 from nodejs.org, uncached)'; else fail "direct request from the slot container: $v"; fi

  section 'Proxy started again: the next start is proxied'
  mark=$(now)
  if systemctl start "$PROXY_UNIT" && wait_until 60 2 proxy_answers; then pass "$PROXY_UNIT is back and answers"; else
    fail "$PROXY_UNIT did not come back"
    return 0
  fi
  if restart_slot "$slot"; then pass "slot $slot restarted and is listening again"; else
    fail "slot $slot did not come back within ${LISTEN_TIMEOUT}s"
    return 0
  fi
  journal=$(journalctl -u "gh-runner@$slot.service" --since "$mark" --no-pager -o cat 2>&1 || true)
  show "$(grep -E 'caching proxy' <<<"$journal" || true)"
  if grep -q 'caching proxy in use' <<<"$journal"; then pass 'the journal says the proxy is in use'; else fail 'no "caching proxy in use" line in the journal'; fi
  if [[ $(slot_env_proxy "$slot") == HTTPS_PROXY=* && $(slot_trust_mounts "$slot") == 1 ]]; then pass 'the slot container has the proxy variables and the trust mount'; else fail 'the slot container is not wired for the proxy'; fi
  issuer=$(docker exec -u runner "gh-runner-$slot" bash -c "curl -sv -o /dev/null -m 60 https://nodejs.org/dist/index.json 2>&1 | grep -m1 -i 'issuer:'" 2>&1 || true)
  note "issuer seen inside the slot container: ${issuer#*issuer: }"
  if [[ $issuer == *'gh-runners proxy CA'* ]]; then pass 'from inside the slot container the local CA is the issuer for an allowlisted host (the runner user trusts it)'; else fail 'the local CA is not what the slot container sees'; fi
}

# --- scenario: cache ---------------------------------------------------------------------------
# The same immutable 28 MB release tarball twice, each time in a fresh container (so nothing is cached on
# the client side). Squid's access log says what the proxy did; the bytes that entered the `runners`
# namespace from the internet say what it cost.
CACHE_FILE=node-v22.11.0-linux-x64.tar.xz
read -r -d '' CACHE_PROBE <<'EOF' || true
cd /tmp
url=https://nodejs.org/dist/v22.11.0/node-v22.11.0-linux-x64.tar.xz
res=$(curl -sS -o /tmp/node.tar.xz -m 600 -w '%{http_code} %{size_download}' "$url" 2>/dev/null) || res='000 0'
read -r code size <<<"$res"
echo "probe.code=$code"
echo "probe.size=$size"
want=$(curl -sS -m 60 https://nodejs.org/dist/v22.11.0/SHASUMS256.txt 2>/dev/null | awk '$2 == "node-v22.11.0-linux-x64.tar.xz" { print $1 }')
have=$(sha256sum /tmp/node.tar.xz 2>/dev/null | awk '{ print $1 }')
echo "probe.sha=$([[ -n $want && $want == "$have" ]] && echo ok || echo mismatch)"
EOF

uplink_rx() { # bytes received so far by the runners namespace on its uplink: what came in from the internet
  # /proc/net follows the reading process's network namespace; /sys/class/net would show the shared one.
  nsenter --net=/run/netns/runners -- cat /proc/net/dev | sed 's/^ *//; s/:/ /' | awk '$1 == "veth-rn" { print $2 }'
}
mib() { awk -v b="$1" 'BEGIN { printf "%.1f MiB", b / 1048576 }'; }
pv() { sed -n "s/^probe\\.$1=//p" <<<"$2" | head -n 1; } # pv NAME OUTPUT: one probe result

# cache_run N: a throwaway container downloads the tarball. Sets RUN_OUT (container output), RUN_RX (bytes
# that entered the namespace meanwhile) and RUN_VERDICT (the proxy's verdict for the tarball request).
RUN_OUT='' RUN_RX=0 RUN_VERDICT=''
cache_run() {
  local n=$1 skip rx0 rx1
  skip=$(proxy_log_count "$CACHE_FILE")
  rx0=$(uplink_rx)
  RUN_OUT=$(docker run --rm --name "gh-accept-cache-$n" --privileged -v /var/lib/docker --cpus 2 --memory 2g \
    "${SLOT_OPTS[@]}" "$SLOT_IMAGE" bash -c "$CACHE_PROBE" 2>&1) || true
  rx1=$(uplink_rx)
  RUN_RX=$((rx1 - rx0))
  RUN_VERDICT=$(docker logs "$PROXY_CONTAINER" 2>&1 | grep -F "$CACHE_FILE" | tail -n "+$((skip + 1))" |
    awk '{ split($4, c, "/"); print c[1]; exit }')
}

is_hit() { [[ $1 == TCP_HIT || $1 == TCP_MEM_HIT || $1 == TCP_IMS_HIT || $1 == TCP_REFRESH_UNMODIFIED ]]; }

scenario_cache() {
  local mark out1 out2 rx1 rx2 verdict1 verdict2 size stats hits
  preflight || return 0
  section 'Arguments the slots would use (slots/lib/proxy.sh from this checkout)'
  slot_opts || return 0
  pass 'proxy.sh selects proxied mode'

  section 'The same download twice, each in a fresh throwaway container (about 1 to 3 minutes)'
  mark=$(date +%s)
  note 'download 1 ...'
  cache_run 1
  out1=$RUN_OUT rx1=$RUN_RX verdict1=$RUN_VERDICT
  note "proxy verdict: ${verdict1:-none}; bytes into the runners namespace: $(mib "$rx1")"
  note 'download 2 ...'
  cache_run 2
  out2=$RUN_OUT rx2=$RUN_RX verdict2=$RUN_VERDICT
  note "proxy verdict: ${verdict2:-none}; bytes into the runners namespace: $(mib "$rx2")"
  size=$(pv size "$out2")
  note "file size: $(mib "${size:-0}")"

  if [[ $(pv code "$out1") == 200 && $(pv code "$out2") == 200 && $(pv sha "$out1") == ok && $(pv sha "$out2") == ok ]]; then
    pass 'both downloads succeeded and match the SHA-256 published by nodejs.org (the cache does not alter content)'
  else
    fail "a download failed or does not match its checksum: run 1 HTTP $(pv code "$out1") sha $(pv sha "$out1"), run 2 HTTP $(pv code "$out2") sha $(pv sha "$out2")"
  fi
  if is_hit "$verdict2"; then pass "the second download was served from the cache ($verdict2) (acceptance 4)"; else fail "the second download was not a cache hit: ${verdict2:-no log line}"; fi
  if [[ $verdict1 == TCP_MISS || $verdict1 == TCP_REFRESH_MODIFIED ]]; then
    pass "the first download was a miss ($verdict1): it filled the cache"
  elif is_hit "$verdict1"; then
    note "the first download was already a hit ($verdict1): an earlier run cached the file"
  else
    fail "the first download has no usable proxy log line: ${verdict1:-none}"
  fi
  # The bytes into the namespace include other traffic (running jobs), so they only count when run 1 was a
  # real download that the counter saw.
  if [[ $verdict1 == TCP_MISS || $verdict1 == TCP_REFRESH_MODIFIED ]] && ((size > 0 && rx1 * 10 >= size * 8)); then
    if ((rx2 * 2 < size)); then
      pass "the second run pulled $(mib "$rx2") from the internet, the first $(mib "$rx1"): the traffic dropped as the cache hit (acceptance 4)"
    else
      fail "the second run still pulled $(mib "$rx2") from the internet (the file is $(mib "$size")): other jobs may have been downloading, run it again on idle slots"
    fi
  else
    note 'the internet-traffic comparison is skipped: run 1 was not a fresh download that the counter saw (already cached, or no usable counter)'
  fi

  section 'proxy-stats.sh since this scenario started'
  stats=$("$REPO_DIR/proxy/proxy-stats.sh" --since "@$mark" --kv 2>&1 || true)
  hits=$(grep -m1 "^hits=" <<<"$stats" | cut -d= -f2 || true)
  show "$("$REPO_DIR/proxy/proxy-stats.sh" --since "@$mark" --top 5 2>&1 || true)"
  if ((${hits:-0} >= 1)); then pass 'proxy-stats.sh counts at least one cache hit in the journal'; else fail 'proxy-stats.sh counts no cache hit in the journal'; fi
  if [[ -z $(docker ps -aq --filter name=gh-accept-cache) ]]; then pass 'the throwaway containers are gone'; else fail 'a throwaway container is still there'; fi
}

# --- scenario: mise ----------------------------------------------------------------------------
# One mise release, pinned and verified here (a release at least 14 days old when pinned; the checksum is
# the one in the release's SHASUMS256.txt). Everything after the download runs as the runner user.
MISE_VERSION=v2026.12.1
MISE_SHA256=30df70ba1573f1a904d34ca07f2004a48f7ceb134b4d4fc2b716d33bca6ccaa6
read -r -d '' MISE_PROBE <<'EOF' || true
cd "$(mktemp -d)"
if curl -fsSL -m 600 -o mise.tar.gz "https://github.com/jdx/mise/releases/download/$MISE_VERSION/mise-$MISE_VERSION-linux-x64.tar.gz" &&
  echo "$MISE_SHA256  mise.tar.gz" | sha256sum -c --quiet -; then echo 'probe.mise_download=ok'; else echo 'probe.mise_download=failed'; fi
tar xzf mise.tar.gz 2>/dev/null && export PATH=$PWD/mise/bin:$PATH
echo "probe.mise_version=$(mise --version 2>&1 | head -n 1)"
mkdir proj && cd proj
cat >mise.toml <<'TOML'
[tools]
node = "22.11.0"
java = "temurin-21.0.13+9.0.LTS"
TOML
export MISE_YES=1 MISE_LOG_HTTP=1 MISE_DATA_DIR=$PWD/../mise-data MISE_CACHE_DIR=$PWD/../mise-cache
if mise install >mise.log 2>&1; then echo 'probe.mise_install=ok'; else
  echo 'probe.mise_install=failed'
  tail -n 5 mise.log | sed 's/^/probe.mise_log=/'
fi
echo "probe.node=$(mise exec -- node --version 2>&1 | tail -n 1)"
echo "probe.java=$(mise exec -- java -version 2>&1 | head -n 1)"
echo "probe.node_tls=$(mise exec -- node -e 'fetch("https://registry.npmjs.org/left-pad").then(r => console.log(r.status), e => console.log("error: " + ((e.cause && e.cause.code) || e.message)))' 2>&1 | tail -n 1)"
echo "probe.npm_pack=$(mise exec -- npm pack left-pad@1.3.0 --silent 2>&1 | tail -n 1)"
EOF

scenario_mise() {
  local mark out report
  preflight || return 0
  section 'Arguments the slots would use (slots/lib/proxy.sh from this checkout)'
  slot_opts || return 0
  pass 'proxy.sh selects proxied mode'

  section 'mise install of Node and a JDK in a throwaway container (about 3 to 10 minutes)'
  mark=$(date +%s)
  out=$(timeout 1500 docker run --rm --name gh-accept-mise --privileged -v /var/lib/docker --cpus 2 --memory 3g \
    -e "MISE_VERSION=$MISE_VERSION" -e "MISE_SHA256=$MISE_SHA256" \
    "${SLOT_OPTS[@]}" "$SLOT_IMAGE" bash -c "$MISE_PROBE" 2>&1) || true
  show "$(grep -E '^(entrypoint:|probe\.(mise_version|node|java|node_tls|npm_pack|mise_log))' <<<"$out" || true)"
  if [[ $(pv mise_download "$out") == ok ]]; then pass "mise $MISE_VERSION downloaded through the proxy (github.com direct, the asset from GitHub's storage hosts) and matches its pinned SHA-256"; else fail 'the mise release could not be downloaded or does not match its checksum'; fi
  if [[ $(pv mise_install "$out") == ok ]]; then pass 'MISE_LOG_HTTP=1 mise install finished: Node 22.11.0 and Temurin 21 through the proxy with the local CA'; else fail 'mise install failed (last log lines above)'; fi
  if [[ $(pv node "$out") == v22.11.0 ]]; then pass 'node runs and reports v22.11.0'; else fail "node: $(pv node "$out")"; fi
  if [[ $(pv java "$out") == *'openjdk version "21.'* ]]; then pass 'java runs and reports version 21'; else fail "java: $(pv java "$out")"; fi
  if [[ $(pv node_tls "$out") == 200 ]]; then pass "Node's own TLS (NODE_EXTRA_CA_CERTS) reaches registry.npmjs.org through the proxy"; else fail "Node's fetch to registry.npmjs.org: $(pv node_tls "$out")"; fi
  if [[ $(pv npm_pack "$out") == left-pad-1.3.0.tgz ]]; then pass 'npm pack left-pad@1.3.0 works through the proxy'; else fail "npm pack: $(pv npm_pack "$out")"; fi

  section 'proxy-stats.sh since this scenario started'
  report=$("$REPO_DIR/proxy/proxy-stats.sh" --since "@$mark" --top 12 2>&1 || true)
  show "$report"
  if grep -qE '^  nodejs\.org ' <<<"$report"; then pass 'the Node download passed through the proxy as a decrypted, cacheable request (nodejs.org)'; else fail 'nodejs.org is not in the proxy log for this scenario'; fi
  if grep -qE '^  (release-assets|objects)\.githubusercontent\.com ' <<<"$report"; then pass 'GitHub release assets (the mise and JDK downloads) passed through the proxy'; else fail 'no GitHub release asset host in the proxy log for this scenario'; fi
  note 'not covered: cargo, Go and Maven (the runner image has none of them; Maven and Gradle ignore the proxy variables and go direct)'
  if [[ -z $(docker ps -aq --filter name=gh-accept-mise) ]]; then pass 'the throwaway container is gone'; else fail 'the throwaway container is still there'; fi
}

# --- scenario: rotation ------------------------------------------------------------------------
# A rehearsal of the staged rotation on a throwaway second proxy and a throwaway CA: the live proxy, the
# real CA and the slots are never touched. Everything lives under $ROT_DIR and in the containers and
# volumes named here, and rot_teardown removes all of it (also from the EXIT trap).
ROT_PROXY=gh-accept-rot-proxy
ROT_CLIENT=gh-accept-rot-client
ROT_CACHE_VOL=gh-accept-rot-cache
ROT_SSLDB_VOL=gh-accept-rot-ssldb
ROT_ADDR=172.31.0.1:3129
ROT_UNIT=gh-accept-rotation-none.service # not a real unit: ca-rotate.sh then leaves the systemd side alone
ROT_DIR=''
ROT_PID=''

# The client loops over one request every two seconds. curl retries for 20 s on any error, like the retry
# behaviour of pip, npm and mise: the 30 s the proxy is away during the switch must not fail a request.
read -r -d '' ROT_LOOP <<'EOF' || true
i=0
while ((i < 120)); do
  i=$((i + 1))
  code=$(curl -sv --retry 10 --retry-all-errors --retry-delay 2 -m 30 -o /dev/null -w '%{http_code}' https://nodejs.org/dist/index.json 2>/tmp/e) && rc=0 || rc=$?
  issuer=$(grep -i 'issuer:' /tmp/e | tail -n 1 | sed 's/^.*issuer: *//')
  echo "loop.$i=$code|$rc|$issuer"
  sleep 2
done
echo 'loop.done=1'
EOF

rot_ca() { # ca-rotate.sh on the throwaway base, with the throwaway volume and no systemd unit
  PROXY_CA_BASE=$ROT_DIR/ca PROXY_ALLOWLIST_FILE=$CONFIG_DIR/proxy/hosts.txt PROXY_UNIT=$ROT_UNIT \
    PROXY_SSLDB_VOLUME=$ROT_SSLDB_VOL "$REPO_DIR/proxy/ca-rotate.sh" "$@"
}
rot_gen() { basename "$(readlink -f "$ROT_DIR/ca/$1" 2>/dev/null)"; } # rot_gen active|staged: the generation id
rot_cn() { # rot_cn ID: the common name suffix of a generation's certificate (public part only)
  openssl x509 -in "$ROT_DIR/ca/gen/$1/ca.pem" -noout -subject 2>/dev/null | grep -o 'gh-runners proxy CA [0-9a-f]\{8\}' || true
}
rot_proxy_answers() {
  # shellcheck disable=SC2016
  nsenter --net=/run/netns/runners -- timeout 3 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "${ROT_ADDR%:*}" "${ROT_ADDR##*:}" 2>/dev/null
}
rot_proxy_start() { # runs host/runners-proxy.sh, the script of the live unit, with its own names and CA directory
  (
    load_env "$RUNNERS_ENV"
    export PROXY_ADDR=$ROT_ADDR PROXY_CA_BASE=$ROT_DIR/ca PROXY_CONTAINER_NAME=$ROT_PROXY \
      PROXY_CACHE_VOLUME=$ROT_CACHE_VOL PROXY_SSLDB_VOLUME=$ROT_SSLDB_VOL PROXY_CACHE_MB=200
    exec "$REPO_DIR/host/runners-proxy.sh"
  ) >>"$ROT_DIR/proxy.log" 2>&1 &
  ROT_PID=$!
  wait_until 90 2 rot_proxy_answers
}
rot_proxy_stop() {
  docker stop -t 20 "$ROT_PROXY" >/dev/null 2>&1 || true
  if [[ -n $ROT_PID ]]; then wait "$ROT_PID" 2>/dev/null || true; fi
  ROT_PID=''
}
rot_teardown() { # idempotent; does nothing when the scenario never started
  [[ -n $ROT_DIR ]] || return 0
  docker rm -f "$ROT_CLIENT" "$ROT_PROXY" >/dev/null 2>&1 || true
  if [[ -n $ROT_PID ]]; then wait "$ROT_PID" 2>/dev/null || true; fi
  docker volume rm -f "$ROT_CACHE_VOL" "$ROT_SSLDB_VOL" >/dev/null 2>&1 || true
  rm -rf "${ROT_DIR:?}"
  ROT_DIR=''
  ROT_PID=''
}
rot_seen() { # rot_seen CN N: the client logged at least N successful requests through the CA with this name
  [[ $(docker logs "$ROT_CLIENT" 2>&1 | grep -c "^loop\\.[0-9]*=200|0|.*$1") -ge $2 ]]
}

scenario_rotation() {
  local a b cn_a cn_b logs total good
  preflight_base || return 0
  if ! command -v openssl >/dev/null 2>&1; then
    fail 'openssl not found'
    return 0
  fi
  if [[ ! -r $CONFIG_DIR/proxy/hosts.txt ]]; then
    fail "$CONFIG_DIR/proxy/hosts.txt is missing (install.sh creates it)"
    return 0
  fi
  if [[ -z $(setting PROXY_IMAGE) ]]; then
    fail 'PROXY_IMAGE is not set in runners.env'
    return 0
  fi
  ROT_DIR=$OUT_DIR/rotation
  install -d -m 0700 "$ROT_DIR"
  note 'throwaway proxy, CA, volumes and client only: the live proxy, the real CA and the slots are not involved'

  section 'Throwaway CA: a first one (active at once) and a second one (staged)'
  show "$(rot_ca stage 2>&1)"
  a=$(rot_gen active)
  show "$(rot_ca stage 2>&1)"
  b=$(rot_gen staged)
  cn_a=$(rot_cn "$a")
  cn_b=$(rot_cn "$b")
  if [[ -n $a && -n $b && $a != "$b" && -n $cn_a && -n $cn_b ]]; then pass "two CAs: $cn_a (active), $cn_b (staged)"; else
    fail 'could not issue and stage two throwaway CAs'
    return 0
  fi
  if (($(find "$ROT_DIR/ca/trust" -name '*.crt' 2>/dev/null | wc -l) == 2)); then pass 'both certificates are in trust/ (jobs that start now trust both)'; else fail 'trust/ does not hold exactly the two certificates'; fi

  section "Throwaway proxy on $ROT_ADDR with the first CA"
  if rot_proxy_start; then pass 'the throwaway proxy answers'; else
    fail "the throwaway proxy does not answer (see $ROT_DIR/proxy.log, deleted at the end)"
    show "$(tail -n 5 "$ROT_DIR/proxy.log" 2>/dev/null)"
    return 0
  fi

  section 'A client that started after the stage: it runs on while the CA is switched under it'
  slot_opts PROXY_ADDR=$ROT_ADDR PROXY_CA_BASE="$ROT_DIR/ca" || return 0
  if ! docker run -d --name "$ROT_CLIENT" --privileged -v /var/lib/docker --cpus 1 --memory 1g \
    "${SLOT_OPTS[@]}" "$SLOT_IMAGE" bash -c "$ROT_LOOP" >/dev/null; then
    fail 'the client container could not be started'
    return 0
  fi
  if wait_until 180 3 rot_seen "$cn_a" 3; then pass "the client works through the first CA ($cn_a)"; else
    fail "the client has no 3 successful requests through $cn_a after 180 s"
    show "$(docker logs "$ROT_CLIENT" 2>&1 | grep -E '^(entrypoint:|loop\.)' | tail -n 6)"
    return 0
  fi
  if grep -q '^entrypoint: proxy: trusting 2 ' < <(docker logs "$ROT_CLIENT" 2>&1); then pass 'its entrypoint installed both certificates'; else fail 'its entrypoint did not report trusting 2 certificates'; fi

  section 'Activation under the running client (proxy stopped, its certificate cache wiped, second CA active, proxy started)'
  rot_proxy_stop
  show "$(rot_ca activate --force 2>&1)"
  if [[ $(rot_gen active) == "$b" ]]; then pass 'the second CA is the active one'; else fail 'activation did not make the second CA active'; fi
  if rot_proxy_start; then pass 'the throwaway proxy is back, now with the second CA'; else
    fail 'the throwaway proxy does not answer after the activation'
    show "$(tail -n 5 "$ROT_DIR/proxy.log" 2>/dev/null)"
    return 0
  fi
  if wait_until 180 3 rot_seen "$cn_b" 3; then pass "the same client works through the second CA ($cn_b), without a restart"; else
    fail "the client has no 3 successful requests through $cn_b after 180 s"
    show "$(docker logs "$ROT_CLIENT" 2>&1 | grep -E '^loop\.' | tail -n 6)"
  fi

  section 'The client over the whole switch'
  docker stop -t 5 "$ROT_CLIENT" >/dev/null 2>&1 || true
  logs=$(docker logs "$ROT_CLIENT" 2>&1 | grep '^loop\.[0-9]*=' || true)
  total=$(grep -c . <<<"$logs" || true)
  good=$(grep -c '^loop\.[0-9]*=200|0|' <<<"$logs" || true)
  note "requests: $total, successful: $good; through the first CA: $(grep -c "$cn_a" <<<"$logs" || true), through the second: $(grep -c "$cn_b" <<<"$logs" || true)"
  if ((total > 0 && good == total)); then pass 'no request failed over the switch (retries absorbed the restart, the trust was in place)'; else
    fail "$((total - good)) of $total request(s) failed"
    show "$(grep -v '^loop\.[0-9]*=200|0|' <<<"$logs" | head -n 5)"
  fi

  section 'Clean-up of the first CA'
  show "$(rot_ca cleanup 2>&1)"
  if (($(find "$ROT_DIR/ca/trust" -name '*.crt' 2>/dev/null | wc -l) == 1)); then pass 'only the second certificate is left in trust/'; else fail 'trust/ does not hold exactly one certificate after the clean-up'; fi
  if [[ ! -e $ROT_DIR/ca/gen/$a/ca.key ]]; then pass 'the first CA key is deleted'; else fail 'the first CA key is still there'; fi

  section 'Throwaway material'
  rot_teardown
  if [[ -z $(docker ps -aq --filter name=gh-accept-rot) && -z $(docker volume ls -q --filter name=gh-accept-rot) ]]; then pass 'the throwaway containers and volumes are gone'; else fail 'a throwaway container or volume is still there'; fi
  note "the live proxy, the real CA and the slots were not touched ($PROXY_UNIT was not restarted)"
}

summary() {
  section 'Summary'
  printf '%d passed, %d failed\n' "$PASS" "$FAIL"
  printf 'report saved to %s\n' "$REPORT"
}

usage() {
  echo "usage: sudo $0 proxied|degraded|cache|mise|rotation" >&2
  exit 2
}

main() {
  # The pipeline below runs main in a subshell: the trap must live here, and a signal must reach it.
  trap restore EXIT
  trap 'exit 130' INT TERM
  printf 'gh-runners Phase 7 acceptance (%s), %s\n' "$SCENARIO" "$(now)"
  printf 'checkout: %s (%s)\n' "$REPO_DIR" "$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo 'no git')"
  case $SCENARIO in
    proxied) scenario_proxied ;;
    degraded) scenario_degraded ;;
    cache) scenario_cache ;;
    mise) scenario_mise ;;
    rotation) scenario_rotation ;;
  esac
  summary
  ((FAIL == 0))
}

case $SCENARIO in
  proxied | degraded | cache | mise | rotation) ;;
  *) usage ;;
esac
install -d -m 0700 "$OUT_DIR"
main 2>&1 | mask | tee "$REPORT"
exit "${PIPESTATUS[0]}"
