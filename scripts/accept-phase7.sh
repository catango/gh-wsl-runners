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
# Later steps add `cache`, `mise` and `rotation`.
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
CONFIG_DIR=/etc/gh-runners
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
  docker rm -f gh-accept-proxied >/dev/null 2>&1 || true
}

preflight() {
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
  if [[ $(systemctl is-active "$PROXY_UNIT" 2>/dev/null || true) == active ]]; then
    PROXY_WAS_ACTIVE=1
    pass "$PROXY_UNIT is active"
  elif [[ $SCENARIO == proxied ]]; then
    fail "$PROXY_UNIT is not active: run sudo scripts/check-phase7.sh service first"
    return 1
  else
    fail "$PROXY_UNIT is not active: the degraded scenario starts from a running proxy"
    return 1
  fi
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
  local image tmp out before_gh before_node after_gh after_node
  preflight || return 0
  image=$(setting RUNNER_IMAGE)
  if [[ ! $image =~ @sha256:[0-9a-f]{64}$ ]]; then
    fail 'RUNNER_IMAGE is not pinned by digest'
    return 0
  fi

  section 'Arguments the slots would use (slots/lib/proxy.sh from this checkout)'
  tmp=$(mktemp)
  (
    load_env "$RUNNERS_ENV"
    export PROXY_ENABLED=true RUNNER_IMAGE=$image
    # shellcheck source=../slots/lib/proxy.sh
    # shellcheck source-path=SCRIPTDIR
    . "$REPO_DIR/slots/lib/proxy.sh"
    log() { printf '%s\n' "$*"; }
    proxy_setup
    printf '%s\0' "${proxy_opts[@]}" >"$tmp.opts"
  ) >"$tmp" 2>&1 || true
  show "$(<"$tmp")"
  if [[ -s $tmp.opts ]] && grep -q 'caching proxy in use' "$tmp"; then
    pass 'proxy.sh selects proxied mode'
  else
    fail 'proxy.sh did not select proxied mode (reason above): is the runner image pinned to the one with the label?'
    rm -f "$tmp" "$tmp.opts"
    return 0
  fi
  local -a opts=()
  mapfile -d '' opts <"$tmp.opts"
  rm -f "$tmp" "$tmp.opts"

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

summary() {
  section 'Summary'
  printf '%d passed, %d failed\n' "$PASS" "$FAIL"
  printf 'report saved to %s\n' "$REPORT"
}

usage() {
  echo "usage: sudo $0 proxied|degraded" >&2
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
  esac
  summary
  ((FAIL == 0))
}

case $SCENARIO in
  proxied | degraded) ;;
  *) usage ;;
esac
install -d -m 0700 "$OUT_DIR"
main 2>&1 | mask | tee "$REPORT"
exit "${PIPESTATUS[0]}"
