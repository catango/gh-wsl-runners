#!/usr/bin/env bash
# Squid store_id helper (installed in the proxy image as /usr/local/lib/squid/storeid-github-assets).
#
# GitHub release assets are served from signed URLs whose query string changes on every request.
# Without help, Squid would key each download separately and never hit. This helper answers with a
# cache key made of scheme, host and path WITHOUT the query string, for release-asset URLs only:
#
#   https://release-assets.githubusercontent.com/github-production-release-asset/<repo-id>/<uuid>?sp=...
#   https://objects.githubusercontent.com/github-production-release-asset-<hex>/<repo-id>/<uuid>?X-Amz-...
#
# The asset path contains a UUID that identifies one blob, so two URLs with the same path are the
# same file. Everything else gets ERR (Squid then keys by the full URL). The patterns are
# deliberately exact: a looser match could let two different files share one cache key.
#
# Protocol (store_id_children ... concurrency=0): one request per line, "URL [key=value ...]";
# the answer is one line, "OK store-id=<id>" or "ERR", written immediately.
set -u

readonly HOSTS='(release-assets|objects)\.githubusercontent\.com'
readonly UUID='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
readonly ASSET_PATH="/github-production-release-asset(-[0-9a-f]{6,})?/[0-9]+/${UUID}"
# 1 = host, 2 = path (query string, if any, is dropped)
readonly RE="^https://(${HOSTS})(:443)?(${ASSET_PATH})(\\?[^[:space:]]*)?\$"

while read -r url _; do
  if [[ $url =~ $RE ]]; then
    printf 'OK store-id=https://%s%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[4]}"
  else
    printf 'ERR\n'
  fi
done
