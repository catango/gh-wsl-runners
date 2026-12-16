#!/usr/bin/env bash
# Name-constrained CA for the caching proxy (Phase 7): generation and staged rotation.
# Installed as /usr/local/sbin/runners-proxy-ca.sh. Run as root, by hand or by runners-proxy-ca.timer.
#
#   ca-rotate.sh status              what is issued, staged and trusted, and the next action (read-only)
#   ca-rotate.sh auto                advance the rotation by one step (what the timer runs)
#   ca-rotate.sh stage               issue a new CA and add its certificate to trust/ (no active CA: also activate)
#   ca-rotate.sh activate [--force]  make the staged CA the active one (needs 24 h since staging, or --force)
#   ca-rotate.sh cleanup             remove certificates and keys that are neither active nor staged
#
# Layout under $PROXY_CA_BASE (default /etc/gh-runners/proxy-ca):
#   gen/<id>/ca.key ca.pem hosts.txt meta   one directory per issued CA, <id> = 12 hex of the cert's SHA-256
#   active   -> gen/<id>                    mounted read-only into the proxy container (key 0640 root:proxy)
#   staged   -> gen/<id>                    present between stage and activate
#   trust/<id>.crt                          certificates the runner containers trust (active + staged)
# hosts.txt in a generation is the normalised allowlist the CA was issued for: the proxy serves exactly
# those hosts, so it can never intercept a host its CA does not permit.
#
# The CA: RSA 3072, 90 days, CA:TRUE pathlen:0, keyCertSign+cRLSign, and nameConstraints permitting
# exactly the allowlist (a name constraint also covers subdomains of a listed host). A stolen key can
# then only impersonate allowlisted public hosts.
#
# Rotation (a running job only trusts what its container loaded at start):
#   stage     new CA issued, its certificate added to trust/        (jobs started from now on trust both)
#   activate  at least 24 h later, longer than any job: the proxy is stopped, the squid-ssldb volume (leaf
#             certificates signed by the old CA) is wiped, `active` points to the new CA, the proxy starts
#   cleanup   on the next run: the old certificate leaves trust/, the old key is deleted
# With no active CA (first issue) or an expired one, nothing needs the old trust, so it activates at once.
# `auto` starts a rotation when the active CA expires in under 30 days or the allowlist changed.
#
# Exit codes: 0 ok; 78 configuration (allowlist invalid or missing, not root); 1 anything else.
# Never prints key material.
set -euo pipefail

BASE=${PROXY_CA_BASE:-/etc/gh-runners/proxy-ca}
ALLOWLIST=${PROXY_ALLOWLIST_FILE:-/etc/gh-runners/proxy/hosts.txt}
PROXY_UNIT=${PROXY_UNIT:-runners-proxy.service}
SSLDB_VOLUME=${PROXY_SSLDB_VOLUME:-squid-ssldb}
PROXY_GID=${PROXY_GID:-13}
# Policy values. The environment overrides exist for the tests (smaller key, shorter waits); the timer
# unit sets none of them.
RSA_BITS=${CA_RSA_BITS:-3072}
VALID_DAYS=${CA_DAYS:-90}
RENEW_DAYS=${CA_RENEW_DAYS:-30}
MIN_STAGE_SEC=${CA_MIN_STAGE_SEC:-86400}

log() { printf 'proxy-ca: %s\n' "$*"; }
warn() { printf 'proxy-ca: warning: %s\n' "$*" >&2; }
die() {
  printf 'proxy-ca: error: %s\n' "$*" >&2
  exit 1
}
die_config() {
  printf 'proxy-ca: error: %s\n' "$*" >&2
  exit 78
}

now() { printf '%s' "${CA_NOW:-$(date +%s)}"; }

TMP_GEN=''
cleanup() {
  [[ -z $TMP_GEN ]] || rm -rf "$TMP_GEN"
}
trap cleanup EXIT

# --- allowlist ---------------------------------------------------------------------------------
HOSTS=''     # normalised allowlist: one host per line, sorted, unique
HOSTS_SHA='' # its SHA-256

# Same rule as proxy/entrypoint.sh: exact lower-case hostnames, no wildcards.
load_allowlist() {
  [[ -r $ALLOWLIST ]] || die_config "$ALLOWLIST is missing or not readable (install.sh creates it)"
  local line n=0 hosts=()
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    [[ -z $line || $line == '#'* ]] && continue
    [[ $line =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] \
      || die_config "$ALLOWLIST line $n is not an exact lower-case hostname"
    hosts+=("$line")
  done <"$ALLOWLIST"
  ((${#hosts[@]} > 0)) || die_config "$ALLOWLIST has no hosts"
  HOSTS=$(printf '%s\n' "${hosts[@]}" | sort -u)
  HOSTS_SHA=$(printf '%s\n' "$HOSTS" | sha256sum | cut -d' ' -f1)
}

# --- state -------------------------------------------------------------------------------------
# link_id NAME: the generation id a symlink under $BASE points to, empty when there is none
link_id() {
  local target
  target=$(readlink "$BASE/$1" 2>/dev/null || true)
  if [[ -n $target ]]; then basename "$target"; fi
}
meta_get() { { sed -n "s/^$2=//p" "$BASE/gen/$1/meta" 2>/dev/null || true; } | tail -n 1; }
cert_enddate() { # ID -> epoch of notAfter
  local s
  s=$(openssl x509 -in "$BASE/gen/$1/ca.pem" -noout -enddate)
  date -d "${s#notAfter=}" +%s
}
trust_ids() {
  local f
  for f in "$BASE"/trust/*.crt; do
    [[ -e $f ]] || continue
    basename "$f" .crt
  done
}
gen_ids() {
  local d
  for d in "$BASE"/gen/*/; do
    [[ -d $d ]] || continue
    basename "$d"
  done
}
fmt_epoch() { date -u -d "@$1" +%Y-%m-%dT%H:%MZ; }

# decide: prints "<action> <reason>". Actions: init reissue takeover restage wait activate cleanup
# stage none.
decide() {
  local active staged id extra=0 enddate left staged_age usable=1
  active=$(link_id active)
  staged=$(link_id staged)
  # No active CA, or an expired one: nothing needs the old trust, so there is nothing to wait for.
  if [[ -z $active ]]; then
    usable=0
    enddate=0
  else
    enddate=$(cert_enddate "$active")
    ((enddate > $(now))) || usable=0
  fi
  if ((usable == 0)); then
    local why='no active CA'
    [[ -z $active ]] || why="the active CA expired at $(fmt_epoch "$enddate")"
    if [[ -n $staged && $(meta_get "$staged" ALLOWLIST_SHA256) == "$HOSTS_SHA" ]] \
      && (($(cert_enddate "$staged") > $(now))); then
      echo "takeover $why; the staged CA is used right away"
    elif [[ -z $active ]]; then
      echo "init $why"
    else
      echo "reissue $why"
    fi
    return
  fi
  if [[ -n $staged ]]; then
    if [[ $(meta_get "$staged" ALLOWLIST_SHA256) != "$HOSTS_SHA" ]]; then
      echo 'restage the allowlist changed after the staged CA was issued'
      return
    fi
    staged_age=$(($(now) - $(meta_get "$staged" ISSUED_AT)))
    if ((staged_age < MIN_STAGE_SEC)); then
      echo "wait the staged CA is $((staged_age / 3600)) h old; activation needs $((MIN_STAGE_SEC / 3600)) h"
    else
      echo "activate the staged CA is $((staged_age / 3600)) h old"
    fi
    return
  fi
  for id in $(trust_ids) $(gen_ids); do
    [[ $id == "$active" ]] || extra=1
  done
  if ((extra)); then
    echo 'cleanup a retired CA is still in trust/ or gen/'
    return
  fi
  left=$(((enddate - $(now)) / 86400))
  if ((enddate - $(now) < RENEW_DAYS * 86400)); then
    echo "stage the active CA expires in $left days (renew under $RENEW_DAYS)"
  elif [[ $(meta_get "$active" ALLOWLIST_SHA256) != "$HOSTS_SHA" ]]; then
    echo 'stage the allowlist changed since the active CA was issued'
  else
    echo "none the active CA is current ($left days left, allowlist unchanged)"
  fi
}

# --- operations --------------------------------------------------------------------------------
# set_perms DIR: generation directory modes; the key is readable by the proxy's group only
set_perms() {
  local dir=$1
  chmod 0750 "$dir"
  chmod 0640 "$dir/ca.key"
  chmod 0644 "$dir/ca.pem" "$dir/hosts.txt" "$dir/meta"
  if ((EUID == 0)); then
    chown "root:$PROXY_GID" "$dir" "$dir/ca.key" "$dir/ca.pem" "$dir/hosts.txt" "$dir/meta"
  fi
}

# issue: generate a CA for the current allowlist into gen/<id>; sets ISSUED_ID
ISSUED_ID=''
issue() {
  local dir conf i=0 host id suffix
  mkdir -p "$BASE/gen"
  TMP_GEN=$(mktemp -d "$BASE/gen/.new.XXXXXX")
  dir=$TMP_GEN
  chmod 0700 "$dir"
  suffix=$(openssl rand -hex 4)
  conf=$dir/openssl.cnf
  {
    printf '[req]\ndistinguished_name = dn\nprompt = no\nx509_extensions = v3_ca\n'
    printf '[dn]\nO = gh-runners\nCN = gh-runners proxy CA %s\n' "$suffix"
    printf '[v3_ca]\nbasicConstraints = critical,CA:TRUE,pathlen:0\n'
    printf 'keyUsage = critical,keyCertSign,cRLSign\nsubjectKeyIdentifier = hash\n'
    printf 'nameConstraints = critical,@nc\n[nc]\n'
    while IFS= read -r host; do
      i=$((i + 1))
      printf 'permitted;DNS.%d = %s\n' "$i" "$host"
    done <<<"$HOSTS"
  } >"$conf"
  openssl genpkey -algorithm RSA -pkeyopt "rsa_keygen_bits:$RSA_BITS" -out "$dir/ca.key" 2>/dev/null
  openssl req -x509 -new -key "$dir/ca.key" -sha256 -days "$VALID_DAYS" -config "$conf" \
    -out "$dir/ca.pem"
  rm -f "$conf"
  # The pair must belong together and the certificate must verify as a self-signed CA.
  [[ $(openssl pkey -in "$dir/ca.key" -pubout | sha256sum) == "$(openssl x509 -in "$dir/ca.pem" -pubkey -noout | sha256sum)" ]] \
    || die 'the new key does not match the new certificate'
  openssl verify -CAfile "$dir/ca.pem" "$dir/ca.pem" >/dev/null || die 'the new CA does not verify'
  id=$(openssl x509 -in "$dir/ca.pem" -noout -fingerprint -sha256 | sed 's/.*=//' | tr -d ':' | tr 'A-F' 'a-f' | cut -c1-12)
  printf '%s\n' "$HOSTS" >"$dir/hosts.txt"
  printf 'ISSUED_AT=%s\nALLOWLIST_SHA256=%s\n' "$(now)" "$HOSTS_SHA" >"$dir/meta"
  set_perms "$dir"
  [[ ! -e $BASE/gen/$id ]] || die "generation $id already exists"
  mv "$dir" "$BASE/gen/$id"
  TMP_GEN=''
  ISSUED_ID=$id
}

add_trust() { # ID
  install -d -m 0755 "$BASE/trust"
  install -m 0644 "$BASE/gen/$1/ca.pem" "$BASE/trust/.$1.tmp"
  mv "$BASE/trust/.$1.tmp" "$BASE/trust/$1.crt"
}

# set_link NAME ID: atomic symlink replace
set_link() {
  ln -s "gen/$2" "$BASE/.$1.tmp"
  mv -T "$BASE/.$1.tmp" "$BASE/$1"
}

do_stage() {
  local old_staged id
  old_staged=$(link_id staged)
  issue
  id=$ISSUED_ID
  add_trust "$id"
  set_link staged "$id"
  if [[ -n $old_staged ]]; then
    rm -f "$BASE/trust/$old_staged.crt"
    rm -rf "${BASE:?}/gen/$old_staged"
    log "dropped the earlier staged CA $old_staged"
  fi
  log "staged CA $id for $(printf '%s\n' "$HOSTS" | wc -l) hosts, valid until $(fmt_epoch "$(cert_enddate "$id")")"
}

# proxy_unit_known: runners-proxy.service is installed (step 3 of Phase 7 installs it)
proxy_unit_known() { systemctl cat "$PROXY_UNIT" >/dev/null 2>&1; }

# wipe_ssldb: the leaf certificates in squid-ssldb are signed by the old CA. Stops the proxy first
# (a volume in use cannot be removed). Returns 1 without having changed anything but the proxy's
# state, which it restores.
PROXY_WAS_ACTIVE=0
wipe_ssldb() {
  PROXY_WAS_ACTIVE=0
  docker info >/dev/null 2>&1 || {
    warn 'the runner Docker daemon is not reachable: activation is postponed'
    return 1
  }
  if proxy_unit_known && systemctl is-active --quiet "$PROXY_UNIT"; then
    PROXY_WAS_ACTIVE=1
    systemctl stop "$PROXY_UNIT" || {
      warn "could not stop $PROXY_UNIT"
      return 1
    }
  fi
  if docker volume inspect "$SSLDB_VOLUME" >/dev/null 2>&1; then
    if ! docker volume rm "$SSLDB_VOLUME" >/dev/null; then
      warn "could not remove the volume $SSLDB_VOLUME"
      return 1
    fi
    log "wiped the volume $SSLDB_VOLUME"
  fi
}

restart_proxy() {
  if ((PROXY_WAS_ACTIVE)); then
    systemctl start "$PROXY_UNIT" || warn "could not start $PROXY_UNIT; start it by hand"
  fi
}

do_activate() {
  local force=${1:-0} staged active enddate age
  staged=$(link_id staged)
  [[ -n $staged ]] || die 'no staged CA (run: stage)'
  [[ $(meta_get "$staged" ALLOWLIST_SHA256) == "$HOSTS_SHA" ]] \
    || die 'the allowlist changed after the staged CA was issued: run stage again'
  enddate=$(cert_enddate "$staged")
  ((enddate > $(now))) || die "the staged CA $staged has expired: run stage again"
  [[ $(openssl pkey -in "$BASE/gen/$staged/ca.key" -pubout | sha256sum) == "$(openssl x509 -in "$BASE/gen/$staged/ca.pem" -pubkey -noout | sha256sum)" ]] \
    || die "the staged key does not match its certificate"
  age=$(($(now) - $(meta_get "$staged" ISSUED_AT)))
  active=$(link_id active)
  if ((age < MIN_STAGE_SEC && force == 0)); then
    die "the staged CA is only $((age / 3600)) h old; running jobs may not trust it yet. Wait, or use --force for a dry run"
  fi
  if ! wipe_ssldb; then
    restart_proxy
    die 'activation aborted, nothing was changed; it is retried on the next run'
  fi
  printf 'ACTIVATED_AT=%s\n' "$(now)" >>"$BASE/gen/$staged/meta"
  set_link active "$staged"
  rm -f "$BASE/staged"
  restart_proxy
  log "activated CA $staged${active:+ (replacing $active)}; the old one stays in trust/ until the next run"
}

do_cleanup() {
  local active staged id removed=0
  active=$(link_id active)
  staged=$(link_id staged)
  for id in $(trust_ids); do
    if [[ $id != "$active" && $id != "$staged" ]]; then
      rm -f "$BASE/trust/$id.crt"
      log "removed $id from trust/"
      removed=1
    fi
  done
  for id in $(gen_ids); do
    if [[ $id != "$active" && $id != "$staged" ]]; then
      rm -rf "${BASE:?}/gen/$id"
      log "deleted the retired CA $id (certificate and key)"
      removed=1
    fi
  done
  rm -rf "$BASE"/gen/.new.* 2>/dev/null || true
  ((removed)) || log 'nothing to clean up'
}

# first issue or a replacement for an expired CA: nothing needs the old trust
do_init() {
  do_stage
  do_activate 1
}

do_status() {
  local active staged id enddate
  active=$(link_id active)
  staged=$(link_id staged)
  printf 'allowlist: %s (%d hosts, sha256 %s)\n' "$ALLOWLIST" "$(printf '%s\n' "$HOSTS" | wc -l)" "${HOSTS_SHA:0:12}"
  if [[ -n $active ]]; then
    enddate=$(cert_enddate "$active")
    printf 'active:    %s, valid until %s (%d days), allowlist %s\n' "$active" "$(fmt_epoch "$enddate")" \
      $(((enddate - $(now)) / 86400)) \
      "$([[ $(meta_get "$active" ALLOWLIST_SHA256) == "$HOSTS_SHA" ]] && echo current || echo CHANGED)"
  else
    printf 'active:    none\n'
  fi
  if [[ -n $staged ]]; then
    printf 'staged:    %s, issued %s, allowlist %s\n' "$staged" "$(fmt_epoch "$(meta_get "$staged" ISSUED_AT)")" \
      "$([[ $(meta_get "$staged" ALLOWLIST_SHA256) == "$HOSTS_SHA" ]] && echo current || echo CHANGED)"
  else
    printf 'staged:    none\n'
  fi
  printf 'trusted:  '
  for id in $(trust_ids); do printf ' %s' "$id"; done
  printf '\nnext:      %s\n' "$(decide)"
}

do_auto() {
  local action reason
  read -r action reason <<<"$(decide)"
  log "$action: $reason"
  case $action in
    init | reissue) do_init ;;
    takeover) do_activate 1 ;;
    restage | stage) do_stage ;;
    activate) do_activate 0 ;;
    cleanup) do_cleanup ;;
    wait | none) ;;
  esac
}

usage() {
  sed -n '5,9p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 78
}

main() {
  local cmd=${1:-}
  case $cmd in
    status | auto | stage | activate | cleanup) ;;
    *) usage ;;
  esac
  if [[ $cmd != status ]]; then
    if ((EUID != 0)) && [[ -z ${CA_ALLOW_NONROOT:-} ]]; then
      die_config 'run as root: sudo runners-proxy-ca.sh ...'
    fi
    install -d -m 0755 "$BASE"
    exec 9>"$BASE/.lock"
    flock -n 9 || die 'another run is in progress'
  fi
  command -v openssl >/dev/null 2>&1 || die 'openssl not found'
  load_allowlist
  case $cmd in
    status) do_status ;;
    auto) do_auto ;;
    stage)
      if [[ -z $(link_id active) ]]; then do_init; else do_stage; fi
      ;;
    activate)
      [[ ${2:-} == '' || ${2:-} == --force ]] || usage
      do_activate "$([[ ${2:-} == --force ]] && echo 1 || echo 0)"
      ;;
    cleanup) do_cleanup ;;
  esac
}

main "$@"
