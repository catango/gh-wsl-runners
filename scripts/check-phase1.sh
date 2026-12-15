#!/usr/bin/env bash
# Phase 1 acceptance checks for the runner host. Runs inside the gh-runners distro, as root,
# from a checkout of this repository:  sudo scripts/check-phase1.sh
#
# Prints PASS/FAIL per check with the evidence, then a diagnostics section, and saves the whole
# report to a file so it can be pasted back. Read-only: it changes nothing, except that the DNS
# check runs (and removes) a throwaway container, which pulls the pinned test image on first use.
# The report holds no tokens or keys. It does show network addresses and package versions.
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
REPORT=${REPORT:-/tmp/gh-runners-phase1-$(date +%Y%m%d-%H%M%S).txt}
NS=runners
# Throwaway image for the container checks (needs busybox applets incl. nslookup), pinned by
# tag and digest.
TEST_IMAGE='alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf'

PASS=0
FAIL=0
OUT=''
RC=0

pass() {
  printf '[PASS] %s\n' "$1"
  PASS=$((PASS + 1))
}
fail() {
  printf '[FAIL] %s\n' "$1"
  FAIL=$((FAIL + 1))
}
section() { printf '\n== %s\n' "$1"; }
indent() { sed 's/^/       /'; }

# run CMD...: capture combined output in OUT and the exit status in RC without aborting.
run() {
  RC=0
  OUT=$("$@" 2>&1) || RC=$?
}

# show TEXT: print captured evidence, indented. Nothing for empty text.
show() {
  [[ -z $1 ]] || printf '%s\n' "$1" | indent
}

# pin NAME: value of NAME='...' from install.sh, the single source of the Docker pins.
pin() {
  sed -n "s/^$1='\(.*\)'\$/\1/p" "$REPO_DIR/install.sh"
}

check_units() {
  section 'Units'
  local unit
  for unit in runners-netns.service docker.service docker.socket; do
    if systemctl is-active --quiet "$unit"; then
      pass "$unit is active"
    else
      fail "$unit is not active ($(systemctl is-active "$unit" || true))"
    fi
  done
  for unit in runners-netns.service docker.service; do
    if systemctl is-enabled --quiet "$unit"; then
      pass "$unit is enabled"
    else
      fail "$unit is not enabled"
    fi
  done
}

check_installed_files() {
  section 'Installed files match this checkout (a mismatch usually means git pull or install.sh was skipped)'
  local pair src dest
  for pair in \
    'host/runners-netns.sh:/usr/local/sbin/runners-netns.sh' \
    'host/systemd/runners-netns.service:/etc/systemd/system/runners-netns.service' \
    'host/systemd/docker.service.d/netns.conf:/etc/systemd/system/docker.service.d/netns.conf' \
    'host/docker/daemon.json:/etc/docker/daemon.json'; do
    src=$REPO_DIR/${pair%%:*}
    dest=${pair#*:}
    if cmp -s "$src" "$dest"; then
      pass "$dest"
    else
      fail "$dest differs from ${pair%%:*} or is missing"
    fi
  done
}

check_docker_pins() {
  section 'Docker packages'
  local want_ce want_containerd have held
  want_ce=$(pin DOCKER_CE_VERSION)
  want_containerd=$(pin CONTAINERD_VERSION)
  have=$(dpkg-query -W -f='${Version}' docker-ce 2>/dev/null || true)
  if [[ -n $want_ce && $have == "$want_ce" ]]; then pass "docker-ce $have"; else fail "docker-ce is '${have:-missing}', pinned '$want_ce'"; fi
  have=$(dpkg-query -W -f='${Version}' containerd.io 2>/dev/null || true)
  if [[ -n $want_containerd && $have == "$want_containerd" ]]; then pass "containerd.io $have"; else fail "containerd.io is '${have:-missing}', pinned '$want_containerd'"; fi
  held=$(apt-mark showhold 2>/dev/null | grep -cxE 'docker-ce|docker-ce-cli|containerd.io' || true)
  if [[ $held -eq 3 ]]; then pass 'docker-ce, docker-ce-cli and containerd.io are held'; else fail "$held of 3 Docker packages are held"; fi
}

check_namespace() {
  section 'Namespace and dockerd placement'
  local pid where
  local host_mnt dockerd_mnt
  pid=$(systemctl show docker.service -p MainPID --value)
  where=''
  if [[ -n $pid && $pid != 0 ]]; then where=$(ip netns identify "$pid" 2>/dev/null || true); fi
  if [[ $where == "$NS" ]]; then pass "dockerd (pid $pid) runs in namespace $NS"; else fail "dockerd (pid ${pid:-none}) is in namespace '${where:-the shared one}'"; fi

  # A private mount namespace hides the container root filesystems that dockerd mounts from
  # containerd and runc: every container then fails to find its executables.
  host_mnt=$(readlink /proc/1/ns/mnt 2>/dev/null || true)
  dockerd_mnt=''
  if [[ -n $pid && $pid != 0 ]]; then dockerd_mnt=$(readlink "/proc/$pid/ns/mnt" 2>/dev/null || true); fi
  if [[ -n $host_mnt && $dockerd_mnt == "$host_mnt" ]]; then
    pass 'dockerd shares the host mount namespace (containerd sees the root filesystems it mounts)'
  else
    fail "dockerd mount namespace '${dockerd_mnt:-unknown}' differs from the host's '${host_mnt:-unknown}': containers will not start"
  fi

  run ip netns exec "$NS" ip -4 -o addr show docker0
  show "$OUT"
  if [[ $OUT == *172.31.0.1/24* ]]; then pass 'docker0 in the namespace has 172.31.0.1/24'; else fail 'docker0 in the namespace does not have 172.31.0.1/24'; fi

  run docker network inspect bridge --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}'
  if [[ $OUT == 172.31.0.0/24 ]]; then pass 'default bridge subnet is 172.31.0.0/24'; else fail "default bridge subnet is '$OUT'"; fi
}

check_container() {
  section 'Containers'
  # Absolute path: no $PATH search, so a failure means the root filesystem or runtime is broken.
  run timeout 180 docker run --rm "$TEST_IMAGE" /bin/busybox echo ok
  if ((RC == 0)) && [[ $(tail -n 1 <<<"$OUT") == ok ]]; then
    pass 'a container starts and runs an executable by absolute path'
  else
    show "$OUT"
    fail 'a container cannot start or run its executable'
  fi
}

check_connectivity() {
  section 'Connectivity'
  local code
  code=$(ip netns exec "$NS" curl -s -o /dev/null -m 20 -w '%{http_code}' https://api.github.com 2>/dev/null || true)
  if [[ $code == 200 ]]; then pass 'namespace reaches https://api.github.com (HTTP 200)'; else fail "namespace to https://api.github.com returned '${code:-no response}'"; fi

  run ip netns exec "$NS" getent hosts github.com
  if ((RC == 0)); then pass 'namespace resolves github.com'; else fail 'namespace cannot resolve github.com'; fi
  show "$OUT"

  run timeout 180 docker run --rm "$TEST_IMAGE" nslookup github.com
  show "$OUT"
  if ((RC == 0)) && [[ $OUT == *'Name:'* ]]; then
    pass 'container resolves github.com'
  elif [[ $OUT == *'OCI runtime'* || $OUT == *'executable file not found'* ]]; then
    fail 'container DNS not tested: the container did not start (see the Containers check)'
  else
    fail 'container cannot resolve github.com (if the namespace can, add "dns" to host/docker/daemon.json)'
  fi
}

check_shared_namespace_footprint() {
  section 'Shared namespace stays clean'
  local rules leaked ours
  rules=$(iptables-save 2>&1) || {
    fail "iptables-save failed: $rules"
    return
  }
  leaked=$(grep -E '172\.3[01]\.' <<<"$rules" || true)
  if [[ -z $leaked ]]; then
    pass 'no iptables rule mentions 172.30.x or 172.31.x'
  else
    fail 'iptables in the shared namespace mentions the runner Docker subnets:'
    show "$leaked"
  fi
  ours=$(grep -E 'veth-rh|10\.200\.0\.0/30' <<<"$rules" || true)
  show "$ours"
  if [[ -n $ours && $(wc -l <<<"$ours") -eq 3 ]]; then pass 'exactly three runner rules (NAT and two FORWARD)'; else fail 'expected exactly three runner rules (see above)'; fi
}

diagnostics() {
  section 'Diagnostics'
  local cmd
  printf '%s\n' "kernel: $(uname -r)"
  printf '%s\n' "systemd: $(systemctl is-system-running || true)"
  printf '\n-- failed units (explains a "degraded" systemd state)\n'
  { systemctl --failed --no-legend --no-pager || true; } 2>&1 | indent
  printf '%s\n' "os: $(. /etc/os-release && printf '%s' "${PRETTY_NAME:-unknown}")"
  printf '\n-- docker\n'
  docker version --format 'client {{.Client.Version}}, server {{.Server.Version}}' 2>&1 | indent || true
  docker info --format 'storage={{.Driver}} cgroup={{.CgroupDriver}}/v{{.CgroupVersion}} root={{.DockerRootDir}} containers={{.Containers}} images={{.Images}}' 2>&1 | indent || true
  printf '\n-- netns list\n'
  { ip netns list || true; } 2>&1 | indent
  printf '\n-- addresses and routes in namespace %s\n' "$NS"
  { ip netns exec "$NS" ip -br addr || true; ip netns exec "$NS" ip route || true; } 2>&1 | indent
  printf '\n-- resolv.conf nameservers (what dockerd and containers inherit)\n'
  { grep -E '^nameserver' /etc/resolv.conf || echo '(none)'; } | indent
  printf '\n-- shared namespace FORWARD and nat POSTROUTING rules\n'
  { iptables -S FORWARD || true; iptables -t nat -S POSTROUTING || true; } 2>&1 | indent
  # The machine name is replaced so the report can be pasted without identifying the device.
  local host
  host=$(hostname)
  for cmd in runners-netns docker; do
    printf '\n-- journal: %s (last 15 lines)\n' "$cmd"
    { journalctl -u "$cmd" -n 15 --no-pager -o short 2>&1 || true; } | sed "s|$host|<host>|g" | indent
  done
}

manual_checks() {
  section 'Manual check (not automated): isolation from other distros'
  cat <<'EOF'
  1. In another distro that runs Docker:  docker run -d --name probe busybox sleep 600
  2. Restart Docker there, then confirm here:  docker ps   (nothing in gh-runners is affected)
  3. Here:  sudo systemctl restart docker   then in the other distro:  docker ps   (probe still runs)
  4. Clean up the probe:  docker rm -f probe   (in the other distro)
  Report the outcome of 2 and 3.
EOF
}

main() {
  printf 'gh-runners Phase 1 checks, %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'checkout: %s (%s)\n' "$REPO_DIR" "$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo 'no git')"
  check_units
  check_installed_files
  check_docker_pins
  check_namespace
  check_container
  check_connectivity
  check_shared_namespace_footprint
  diagnostics
  manual_checks
  section 'Summary'
  printf '%d passed, %d failed\n' "$PASS" "$FAIL"
  printf 'report saved to %s\n' "$REPORT"
  ((FAIL == 0))
}

if [[ $EUID -ne 0 ]]; then
  echo 'error: run as root inside gh-runners: sudo scripts/check-phase1.sh' >&2
  exit 1
fi
for tool in ip iptables-save docker curl systemctl; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "error: $tool not found; has install.sh run?" >&2
    exit 1
  }
done

# Tee through a pipe so the report file is complete when the script exits.
main 2>&1 | tee "$REPORT"
exit "${PIPESTATUS[0]}"
