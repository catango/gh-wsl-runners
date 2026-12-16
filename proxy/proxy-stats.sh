#!/usr/bin/env bash
# Summary of the caching proxy's access log (Phase 7): requests, hit ratio and bytes, per host.
#
# Usage (inside gh-runners, from a checkout; reading the journal needs root or the systemd-journal group):
#   proxy/proxy-stats.sh [--since TIME] [--until TIME] [--top N] [--tunnelled] [--kv]
#   proxy/proxy-stats.sh --file FILE|-   [--top N] [--tunnelled] [--kv]
#
#   --since, --until  a journalctl time ("1 hour ago", "2026-12-16 09:00"). Default: --since "24 hours ago".
#   --top N           hosts listed in a table (default 15).
#   --tunnelled       also list the hosts of tunnelled connections. Off by default: those are the hosts the
#                     jobs talk to outside the allowlist, which can name private services.
#   --kv              machine-readable `key=value` lines instead of the report (used by check-phase7.sh).
#   --file FILE       read Squid access log lines from FILE (`-` is standard input) instead of the journal.
#                     The whole file counts: --since and --until do not apply.
#
# The proxy container logs Squid's native access log format to its standard output, which
# runners-proxy.service forwards to the journal:
#     time elapsed client CODE/status bytes METHOD URL ident hierarchy type
# Other lines in the same stream (Squid's own messages, the certificate helper) are ignored.
#
# What the numbers mean:
#   request   a decrypted HTTPS request or a plain HTTP request the proxy answered (not a CONNECT).
#   hit       served from the cache: TCP_HIT, TCP_MEM_HIT, TCP_IMS_HIT, TCP_NEGATIVE_HIT and
#             TCP_REFRESH_UNMODIFIED (revalidated, the body came from the cache). Everything else that is
#             not refused is a miss.
#   refused   TCP_DENIED: the proxy's own access rules said no (a port other than 80 or 443, a client
#             outside 172.31.0.0/24).
#   bytes     as logged by Squid: what was sent to the client, headers included.
#   tunnelled TCP_TUNNEL: a CONNECT spliced to the real server, never decrypted and never cached.
#   intercepted  CONNECT lines of allowlisted hosts that were decrypted: one per client connection,
#             the requests inside it are the lines counted as requests.
# Only host names are ever printed: never a path or a query string, which can hold signed URLs.
set -euo pipefail

UNIT=runners-proxy.service
SINCE='24 hours ago'
UNTIL=''
TOP=15
TUNNELLED=0
KV=0
FILE=''

usage() { sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() {
  printf 'proxy-stats.sh: %s\n' "$*" >&2
  exit 2
}

while (($#)); do
  case $1 in
    --since) SINCE=${2:?--since needs a value}; shift 2 ;;
    --until) UNTIL=${2:?--until needs a value}; shift 2 ;;
    --top) TOP=${2:?--top needs a number}; shift 2 ;;
    --tunnelled) TUNNELLED=1; shift ;;
    --kv) KV=1; shift ;;
    --file) FILE=${2:?--file needs a path or -}; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done
[[ $TOP =~ ^[0-9]+$ ]] || die "--top needs a number, got '$TOP'"

read_log() {
  if [[ -n $FILE ]]; then
    if [[ $FILE == - ]]; then cat; else cat -- "$FILE"; fi
    return
  fi
  local args=(-u "$UNIT" --no-pager -o cat --since "$SINCE")
  [[ -z $UNTIL ]] || args+=(--until "$UNTIL")
  journalctl "${args[@]}"
}

# The aggregation. Output: `key=value` lines for the totals, then `H<TAB>...` host rows and
# `T<TAB>...` tunnelled-host rows (host, count, bytes) for the shell to sort and format.
aggregate() {
  awk '
    # CODE/status, bytes, method and URL must all look right: anything else is not an access log line.
    $1 ~ /^[0-9]{9,11}\.[0-9]{3}$/ && $4 ~ /^[A-Z_]+\/[0-9]{3}$/ && $5 ~ /^[0-9]+$/ && $6 ~ /^[A-Z]+$/ && NF >= 7 {
      split($4, cs, "/")
      code = cs[1]
      status = cs[2] + 0
      bytes = $5 + 0
      method = $6
      url = $7
      sub(/_ABORTED$/, "", code)

      host = url
      sub(/^[a-z]+:\/\//, "", host)
      sub(/[\/?].*$/, "", host)
      sub(/:[0-9]+$/, "", host)
      host = tolower(host)

      if (method == "CONNECT") {
        if (code == "TCP_TUNNEL") {
          tunnelled++
          tun_bytes += bytes
          th_n[host]++
          th_b[host] += bytes
        } else if (code ~ /DENIED/) {
          refused_connect++
        } else {
          intercepted++
        }
        next
      }

      requests++
      total_bytes += bytes
      hr[host]++
      hb[host] += bytes
      if (code ~ /DENIED/) {
        refused++
        hrefused[host]++
      } else if (code ~ /^TCP_(MEM_|IMS_|NEGATIVE_)?HIT$/ || code == "TCP_REFRESH_UNMODIFIED") {
        hits++
        hit_bytes += bytes
        hh[host]++
        hhb[host] += bytes
      } else {
        misses++
        if (status >= 500) errors++
      }
    }
    END {
      printf "requests=%d\nhits=%d\nmisses=%d\nrefused=%d\nerrors=%d\n", requests, hits, misses, refused, errors
      printf "bytes=%.0f\nbytes_hit=%.0f\n", total_bytes, hit_bytes
      printf "tunnelled=%d\ntunnelled_bytes=%.0f\nintercepted=%d\nrefused_connect=%d\n", tunnelled, tun_bytes, intercepted, refused_connect
      for (h in hr) printf "H\t%s\t%d\t%d\t%.0f\t%.0f\t%d\n", h, hr[h], hh[h], hb[h], hhb[h], hrefused[h]
      for (h in th_n) printf "T\t%s\t%d\t%.0f\n", h, th_n[h], th_b[h]
    }'
}

human() { # human BYTES
  awk -v b="$1" 'BEGIN {
    split("B KiB MiB GiB TiB", u, " ")
    i = 1
    while (b >= 1024 && i < 5) { b /= 1024; i++ }
    if (i == 1) printf "%d %s", b, u[i]; else printf "%.1f %s", b, u[i]
  }'
}
pct() { awk -v a="$1" -v b="$2" 'BEGIN { if (b > 0) printf "%.1f %%", 100 * a / b; else printf "n/a" }'; }

main() {
  local raw k v host n hits hb bytes refused line
  local requests=0 hit=0 miss=0 refusd=0 errors=0 bytes_all=0 bytes_hit=0 tun=0 tun_bytes=0 icpt=0 refused_connect=0
  local hosts=() tunhosts=()

  raw=$(read_log | aggregate) || die 'could not read the access log'

  while IFS= read -r line; do
    case $line in
      H$'\t'*) hosts+=("${line#H$'\t'}") ;;
      T$'\t'*) tunhosts+=("${line#T$'\t'}") ;;
      *=*)
        k=${line%%=*}
        v=${line#*=}
        case $k in
          requests) requests=$v ;;
          hits) hit=$v ;;
          misses) miss=$v ;;
          refused) refusd=$v ;;
          errors) errors=$v ;;
          bytes) bytes_all=$v ;;
          bytes_hit) bytes_hit=$v ;;
          tunnelled) tun=$v ;;
          tunnelled_bytes) tun_bytes=$v ;;
          intercepted) icpt=$v ;;
          refused_connect) refused_connect=$v ;;
          *) ;;
        esac
        ;;
      *) ;;
    esac
  done <<<"$raw"

  if ((KV)); then
    printf '%s=%s\n' requests "$requests" hits "$hit" misses "$miss" refused "$refusd" errors "$errors" \
      bytes "$bytes_all" bytes_hit "$bytes_hit" tunnelled "$tun" tunnelled_bytes "$tun_bytes" \
      intercepted "$icpt" refused_connect "$refused_connect"
    return 0
  fi

  if [[ -n $FILE ]]; then
    printf 'Caching proxy statistics: %s\n' "$([[ $FILE == - ]] && echo 'standard input' || echo "file $(basename -- "$FILE")")"
  else
    printf 'Caching proxy statistics: %s since "%s"%s\n' "$UNIT" "$SINCE" "${UNTIL:+ until \"$UNTIL\"}"
  fi
  if ((requests + tun + icpt + refused_connect == 0)); then
    printf '\nNo access log lines in this window. Is the proxy running (systemctl status %s) and do jobs use it?\n' "$UNIT"
    return 0
  fi

  printf '\nRequests answered by the proxy (decrypted HTTPS and plain HTTP): %d\n' "$requests"
  printf '  cache hits   %7d  (%s of %d cacheable requests)\n' "$hit" "$(pct "$hit" $((hit + miss)))" $((hit + miss))
  printf '  cache misses %7d  (of which server errors, 5xx: %d)\n' "$miss" "$errors"
  printf '  refused      %7d\n' "$refusd"
  printf 'Bytes sent to clients: %s, of which from the cache: %s (%s)\n' \
    "$(human "$bytes_all")" "$(human "$bytes_hit")" "$(pct "$bytes_hit" "$bytes_all")"
  printf '\nConnections: %d intercepted (allowlisted hosts, decrypted), %d tunnelled (%s, never decrypted or cached), %d refused\n' \
    "$icpt" "$tun" "$(human "$tun_bytes")" "$refused_connect"

  if ((${#hosts[@]})); then
    printf '\nPer host (by bytes, top %d):\n' "$TOP"
    printf '  %-34s %8s %8s %7s %12s %12s\n' host requests hits 'hit %' bytes 'from cache'
    while IFS=$'\t' read -r host n hits bytes hb refused; do
      printf '  %-34s %8d %8d %7s %12s %12s\n' "$host" "$n" "$hits" "$(pct "$hits" $((n - refused)) | sed 's/ %//')" \
        "$(human "$bytes")" "$(human "$hb")"
    done < <(printf '%s\n' "${hosts[@]}" | awk -F'\t' '{ print $4 "\t" $0 }' | sort -t$'\t' -k1,1nr | head -n "$TOP" |
      awk -F'\t' '{ print $2 "\t" $3 "\t" $4 "\t" $5 "\t" $6 "\t" $7 }')
  fi

  if ((TUNNELLED && ${#tunhosts[@]})); then
    printf '\nTunnelled hosts (by bytes, top %d; these are hosts outside the allowlist):\n' "$TOP"
    printf '  %-34s %12s %12s\n' host connections bytes
    while IFS=$'\t' read -r host n bytes; do
      printf '  %-34s %12d %12s\n' "$host" "$n" "$(human "$bytes")"
    done < <(printf '%s\n' "${tunhosts[@]}" | awk -F'\t' '{ print $3 "\t" $0 }' | sort -t$'\t' -k1,1nr | head -n "$TOP" |
      awk -F'\t' '{ print $2 "\t" $3 "\t" $4 }')
  fi
}

main
