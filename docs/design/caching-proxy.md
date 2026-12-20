# Phase 7 – Caching proxy (Squid, selective TLS interception)

**Status:** approved design, in implementation; summarised in `CLAUDE.md` as Phase 7 (which also
tracks progress). Reviewed drafts: `proxy/squid.conf.template`, `proxy/allowlist/hosts.txt`.

**Amendments** agreed when planning the implementation (each is folded into the sections below):

1. The slot probes the proxy from inside the `runners` namespace (`nsenter`), because the proxy is
   unreachable from the shared namespace where `slot-run.sh` runs.
2. The inner `dockerd` starts without the proxy variables.
3. Requests with an `Authorization` header are never cached.
4. Proxied mode requires the runner image label `gh-runners.proxy-trust=1`.
5. Java ignores `HTTPS_PROXY`: Maven and Gradle go direct.
6. CI checks the template with a throwaway CA generated in the job.
7. `PROXY_ENABLED=false` in the example config; the first CA issue activates immediately.
8. Every implementation step ships a `check-phase7.sh` part and, where state changes, an
   `accept-phase7.sh` scenario.
9. The proxy serves exactly the hosts its CA permits: each CA generation keeps a snapshot of the
   normalised allowlist, and the proxy container mounts that snapshot (`active/hosts.txt`), not
   `/etc/gh-runners/proxy/hosts.txt`. An allowlist edit takes effect with the rotation it triggers.
10. CA tooling details: generations in `gen/<id>/` with `active` and `staged` symlinks swapped
    atomically; an activation that cannot stop the proxy changes
    nothing and is retried; with no active or an expired CA the staged or a fresh CA is activated at
    once; the CA is only issued (and the timer enabled) once `PROXY_IMAGE` is set and pinned.
11. Squid decides to bump at step 1 (from the host name in the `CONNECT` request), not after a peek.
    After a peek Squid mimics the origin certificate and copies its subject alternative names
    (`npmjs.org` and `*.npmjs.org` for `registry.npmjs.org`, several hundred Google names for
    `proxy.golang.org`, `*.github.com` for the release-asset hosts), and the name constraints of the
    local CA reject every leaf that lists a name outside the allowlist: found by running the probes of
    `check-phase7.sh service` against the published image before step 4. A client-first bump names only
    the requested host. `scripts/smoke-proxy-image.sh` now issues its CA with `ca-rotate.sh` and
    verifies the leaf of every allowlisted host. This changed the proxy image, so a new image was
    published and `PROXY_IMAGE` re-pinned.
12. Leaf certificates come from our own helper, `proxy/sslcrtd-leaf.sh` (installed as
    `/usr/local/lib/squid/sslcrtd-leaf`, set as `sslcrtd_program`), not from Squid's
    `security_file_certgen`. Squid's leaves carry only a subject alternative name: no Authority Key
    Identifier, no key usage, no basic constraints. OpenSSL's strict mode, which Python 3.13+ turns on by
    default, rejects them (`Missing Authority Key Identifier`), so `urllib`, `requests`, `httpx` and
    `aiohttp` failed against every allowlisted host while `curl`, `git` and `pip` worked. Found by
    rehearsing the step 4 `proxied` scenario against the published image. The helper speaks Squid's
    certificate helper protocol (request `new_certificate <len> host=<name>`, `Sign=signTrusted`,
    `SignHash=SHA256`, then the signing CA certificate and key in PEM; reply `OK <len> <certificate
    key>` or `ERR <len> <message>`, each reply ending in `\001`) and mints an EC P-256 leaf with
    `CA:FALSE`, `digitalSignature`, `serverAuth`, subject and authority key identifiers and the host as
    its only name, valid exactly as long as the CA. It refuses (ERR) every host that is not an exact
    allowlist line and every request that is not `signTrusted`, and it only answers with a certificate
    that passes `openssl verify -x509_strict` against the CA that signed it, so a host outside the CA's
    name constraints or a CA without key identifiers produces an error, not a certificate. A request that
    cannot be framed ends the helper (Squid starts a new one). The CA key reaches it only on stdin and
    lives in shell variables and pipes: no file, no log line. The helper keeps no certificates on disk;
    the `squid-ssldb` volume no longer holds anything (removed in amendment 16). Squid still caches generated certificates in memory. Verified against the
    runner image's Python 3.14 with `urllib`, `requests`, `httpx`, `aiohttp`, `pip` and `curl`; the proxy
    smoke test and `check-phase7.sh service` now require strict verification for every decrypted host.
13. Slot wiring details (step 4). The decision between proxied and degraded mode lives in
    `slots/lib/proxy.sh`, a library sourced by `slot-run.sh` and by `scripts/accept-phase7.sh`, so the
    acceptance script exercises the code the slots run. It validates `PROXY_ADDR`, reads the image label
    (pulling the pinned image first when it is not local yet), requires a certificate in `trust/`, and
    probes the proxy inside the `runners` namespace; any failure is a journal warning and an empty
    argument list, never a failed start. The trust directory is mounted at `/run/proxy-trust`; the runner
    entrypoint validates every certificate with `openssl x509`, installs it with
    `update-ca-certificates` and writes the bundle `NODE_EXTRA_CA_CERTS` points at
    (`/etc/ssl/gh-runners-proxy-ca.pem`). If that fails the entrypoint unsets the proxy variables for the
    container and carries on: degraded mode also inside the container. The inner `dockerd` is started
    without any proxy or CA variable. `gh-runner@.service` is ordered `After=runners-proxy.service` (it
    does not require it).
14. Observability and the last acceptance scenarios (step 5). `proxy/proxy-stats.sh` reads the access
    log (Squid's native format, which the container writes to its standard output and
    `runners-proxy.service` forwards to the journal) and prints host names only, never a path or query
    string; tunnelled hosts only with `--tunnelled`, because they can name private services. Acceptance
    check 4 originally said the job's `rx_bytes` drops: that cannot be, the job receives the same bytes
    from a hit or a miss. The scenario `accept-phase7.sh cache` therefore compares the bytes that enter
    the `runners` namespace from the internet (`/proc/net/dev` of `veth-rn` read inside the namespace)
    with the file size, and takes the access log's verdict as the hard assertion. Check 9 (rotation) is a
    rehearsal on a throwaway second proxy (its own container name, volumes, port 3129, CA directory), so
    the live CA is never rotated just to test: `host/runners-proxy.sh` takes optional container and
    volume names for that, `ca-rotate.sh` runs on a temporary base with no systemd unit, and `activate
    --force` stands in for the 24 hours. The `mise` scenario brings its own pinned, checksum-verified
    mise release because the runner image has no mise.

15. Plain-HTTP caching of apt mirrors (decided after step 5). The first day of real traffic showed that the
    largest download volume was plain-HTTP `apt` from `deb.debian.org` (1221 of 1260 requests and 691 MiB
    in 30 minutes), which the proxy passed through uncached. Squid now also caches `GET`/`HEAD` over plain
    HTTP for the hosts in `proxy/allowlist/http-hosts.txt` (`deb.debian.org`, `security.debian.org`,
    `archive.ubuntu.com`, `security.ubuntu.com`). That list is **baked into the proxy image**, not mounted
    from the host: no TLS is decrypted for these hosts, so no CA constraint limits it, and a change must go
    through review and a new, digest-pinned image (the entrypoint validates it like the allowlist). apt
    verifies the signed metadata and the package hashes itself, so a poisoned entry fails verification;
    requests with `Authorization` are still never cached, and HTTPS to these hosts is tunnelled. Freshness:
    `.deb` and `.udeb` files are immutable (same rule as the other archives), `by-hash` files never change,
    and metadata under `dists/` follows the mirror's own `max-age` or `s-maxage` (Debian 120 s, Ubuntu 55
    min) and is revalidated every time when the response carries none; apt's own `Cache-Control: max-age=0`
    reloads revalidate (no `ignore-reload`; `override-expire` does not force a revalidation against an
    explicit expiry, which the smoke test showed). The cache has one disk and LRU replacement, so a busy apt
    workload can evict tool binaries earlier; `proxy-stats.sh` shows the volume per host.
16. The vestigial `squid-ssldb` volume is removed (decided after amendment 15). Since amendment 12 the
    certificate helper keeps nothing on disk and Squid caches generated certificates in memory only, so the
    volume held nothing. The image no longer creates `ssl_db`, `runners-proxy.sh` mounts three things (the cache
    volume, the active CA generation and its `hosts.txt`), and an activation only stops the proxy, repoints
    `active` and starts it: stopping the proxy is what retires the old leaf certificates. The activation no
    longer needs Docker. Hosts that ran the earlier image keep an unused `squid-ssldb` volume until it is
    removed by hand (`docker volume rm squid-ssldb`); the weekly prune keeps named volumes.

## Goal

Cut the internet download volume of runner jobs by caching immutable public artifacts
(tool binaries, language runtimes, package tarballs) in a local Squid proxy.

Jobs stay ephemeral: they never write to the cache. Only upstream responses from allowlisted
public hosts are stored, keyed by URL.

## Traffic model

| Class | Hosts | Path | Cached |
|---|---|---|---|
| Intercept + cache | `proxy/allowlist/hosts.txt` | Via proxy, TLS decrypted with the local CA | Yes (GET/HEAD) |
| Plain-HTTP cache | `proxy/allowlist/http-hosts.txt` (apt mirrors), baked into the image | Via proxy, port 80, no TLS involved | Yes (GET/HEAD) |
| Tunnel | Everything else | Via proxy, `CONNECT` spliced, never decrypted | No |
| Bypass | GitHub control plane, Actions storage, ghcr.io | `NO_PROXY`, direct | No |

- Private content (repo contents, private packages, Actions artifacts and caches) never passes
  through the cache: it is either bypassed or tunnelled.
- Containers started *inside* jobs (`docker run`, `docker build`) get **no** proxy settings and go
  direct, because their images do not trust the local CA. Docker Hub pulls keep using the
  registry mirror.

## Components

### Proxy image (built in this public repo)

- `proxy/Dockerfile`: `FROM ubuntu:26.04` pinned by digest; Ubuntu packages `squid-openssl` and `openssl`;
  the StoreID helper; the certificate helper (amendment 12); `entrypoint.sh`; `squid.conf.template`. Runs as Squid's `proxy` user —
  verify its UID in the image (13 on Ubuntu) and use that UID for file ownership on the host.
- Built, attested and published by the image workflow as `ghcr.io/<owner>/runner-proxy`
  (public), same rules as the runner image. The host pins it by tag **and** digest in `PROXY_IMAGE`.
- `entrypoint.sh`:
  1. Render the template into `/run/squid/squid.conf` (substitute `PROXY_CACHE_MB`).
  2. If the cache directory is empty: `squid -z -f /run/squid/squid.conf`.
  3. `exec squid -N -f /run/squid/squid.conf`.
  `entrypoint.sh check` renders the template and runs `squid -k parse` (used by CI with a throwaway
  CA; also confirms that `cache_dir aufs` exists in the Ubuntu build, fallback `ufs`).
- StoreID helper `/usr/local/lib/squid/storeid-github-assets` (no concurrency):
  reads one line per request (`URL [key=value ...]`), answers `OK store-id=<id>` for GitHub
  release-asset URLs and `ERR` for everything else, flushing after every line.
  The id is scheme + host + path **without the query string**. Match only the exact release-asset
  path patterns on `release-assets.githubusercontent.com` and `objects.githubusercontent.com`;
  anything looser could let two different files share one cache key. Include unit tests.
17. `storage.googleapis.com` is decrypted, with caching limited to the Chrome for Testing archives (decided
    2026-12-20, after the tunnelled traffic showed it among the largest hosts and the human named Selenium
    and Playwright as users of Chrome for Testing). It serves every Cloud Storage bucket, so the allowlist alone
    would have cached any public object and decrypted private traffic for nothing. The Squid template adds
    `cache deny` for that host unless the URL path matches
    `^/chrome-for-testing-public/<a.b.c.d>/<platform>/<name>.zip$` (no dots but the version's and the
    extension, no percent sign; Squid unescapes the path once before matching, as Cloud Storage does). Cost,
    accepted: the CA's name constraints now cover the whole host, so a stolen CA key could impersonate any
    Cloud Storage bucket to a runner, and a job's own private Cloud Storage downloads pass through the proxy
    in clear (never stored; `strip_query_terms on` keeps signed URLs out of the log). Alternatives rejected:
    allowlisting the host with the generic rules (stores private-adjacent content), baking Chrome into the
    runner image (Google's apt repository offers only the current version, which conflicts with pinning).
    Tested in `scripts/test-proxy.sh` (the pattern, mutation-checked) and `scripts/smoke-proxy-image.sh` (a
    stored archive and an unstored object of another bucket, with a negative control).

### Allowlist

- `proxy/allowlist/hosts.txt`: exact hostnames, one per line, comments allowed, no wildcards.
- Single source for the Squid bump/cache ACLs **and** the CA name constraints.
- `install.sh` copies it to `/etc/gh-runners/proxy/hosts.txt` unless a local file already exists
  (local additions are allowed and stay out of git).
- Any change requires reissuing the CA (staged rotation below).
- `storage.googleapis.com` is the exception to "everything on the list is cached": Squid stores only the Chrome
  for Testing archive shape from it (amendment 17).
- Allowlisted hosts can also serve private content (private npm packages on `registry.npmjs.org`).
  Squid therefore has `cache deny` for requests with an `Authorization` header, independent of the
  upstream cache headers. Release assets of private repositories use signed URLs (no header) and are
  keyed by their UUID path: an accepted, documented residual risk (the path cannot be guessed, all
  repositories belong to one owner).

### CA

- Location in `gh-runners`: `/etc/gh-runners/proxy-ca/`
  - `gen/<id>/` — one directory per issued CA (`<id>` = first 12 hex of the certificate's SHA-256):
    `ca.key` (root:`<proxy UID>`, `0640`), `ca.pem` (`0644`), `hosts.txt` (the normalised allowlist
    it was issued for) and `meta` (issue time, allowlist hash, activation time). The directory is
    `0750` root:`<proxy UID>`.
  - `active` — symlink to the generation in use. It is mounted read-only into the proxy container as
    `/etc/squid/ca`; its `hosts.txt` is mounted as the proxy's allowlist (amendment 9). `staged` —
    symlink to the generation waiting for activation, present only during a rotation. Both are
    swapped atomically (`ln -s` + `mv -T`), so the proxy never sees a half-written CA.
  - `trust/<id>.crt` — certificates runner containers trust (active, plus staged during rotation),
    mounted read-only into runner containers.
- Generated by `proxy/ca-rotate.sh` (run as root by the human or the timer):
  RSA 3072, 90 days validity, `basicConstraints=critical,CA:TRUE,pathlen:0`,
  `keyUsage=critical,keyCertSign,cRLSign`, and
  `nameConstraints=critical,permitted;DNS:<host>` for **every** host in the allowlist.
  Even a stolen key can then only impersonate allowlisted hosts.
- **Staged rotation** (a running job only trusts what it loaded at start):
  1. *Stage:* generate the new CA and add its certificate to `trust/`.
  2. *Activate* (at least 24 h later, longer than any job): stop `runners-proxy` (the leaf
     certificates it minted, signed by the old CA, live in its memory only), repoint `active`, start
     `runners-proxy` again (only if it was running). If the proxy cannot be stopped, nothing is changed
     and the proxy is restarted: the
     next run retries. The very first issue has no old CA and no job that must keep trusting one, so
     it stages and activates in one run; so does the replacement of an expired CA, or the takeover
     of a staged CA when the active one has expired.
  3. *Clean up:* remove the old certificate from `trust/` and delete the old generation (certificate
     and key) on the next run.
- `runners-proxy-ca.timer` runs daily and advances the rotation by one step when the active CA
  expires in under 30 days or the allowlist (normalised: comments and order ignored) no longer
  matches the one recorded at issue time. A second allowlist change while a CA is staged drops that
  staged CA and stages a new one.
- `install.sh` copies the allowlist, installs script and units, and — only when `PROXY_IMAGE` is set
  and pinned — enables the timer and issues the first CA. A deploy never advances a rotation.
- The CA is never installed in `gh-runners` itself, other distros, Windows, or any image.

### Proxy service `runners-proxy.service`

Runs the proxy container on the runner Docker daemon (inside the `runners` network namespace):

```
docker run --name runners-proxy --rm \
  --user proxy --read-only --cap-drop ALL --security-opt no-new-privileges \
  --memory 1g --pids-limit 256 --tmpfs /run/squid:uid=<proxy UID> \
  -e PROXY_CACHE_MB \
  -v squid-cache:/var/spool/squid \
  -v /etc/gh-runners/proxy-ca/active:/etc/squid/ca:ro \
  -v /etc/gh-runners/proxy-ca/active/hosts.txt:/etc/squid/allowlist/hosts.txt:ro \
  -p 172.31.0.1:3128:3128 "$PROXY_IMAGE"
```

`After=`/`Requires=docker.service`, `Restart=always`. No Docker socket, no other mounts.

### Slot wiring (`slot-run.sh`)

- **Proxied mode** when `PROXY_ENABLED=true`, the runner image has the label
  `gh-runners.proxy-trust=1` (`docker image inspect`; an older image would fail TLS), **and** a TCP
  connect to `PROXY_ADDR` succeeds. The probe runs inside the `runners` namespace (for example
  `nsenter --net=/run/netns/runners`, bash `/dev/tcp`, short timeout), because `slot-run.sh` runs in
  the shared namespace, which cannot reach `172.31.0.1` by design (acceptance check 8):
  - mount `/etc/gh-runners/proxy-ca/trust` read-only into the runner container;
  - set `HTTP_PROXY`, `HTTPS_PROXY`, `http_proxy`, `https_proxy` to `http://$PROXY_ADDR`;
  - set `NO_PROXY` and `no_proxy` to `$PROXY_NO_PROXY`;
  - set `SSL_CERT_FILE`, `REQUESTS_CA_BUNDLE`, `PIP_CERT`, `CARGO_HTTP_CAINFO` to
    `/etc/ssl/certs/ca-certificates.crt`, and `NODE_EXTRA_CA_CERTS` to a bundle of the mounted
    trust certificates;
  - Java: nothing to do. Java ignores `HTTPS_PROXY`, so Maven and Gradle go direct and never see the
    local CA. mise's own JDK download goes through the proxy like any other mise download.
- **Degraded mode** otherwise: none of the above, a warning in the journal, and the job still runs
  (uncached). A broken proxy must never stop the runners.
- Runner image entrypoint: if the trust directory is mounted, copy its certificates into
  `/usr/local/share/ca-certificates/` and run `update-ca-certificates` **before** starting
  `dockerd` and the runner. Do not add proxy settings to the Docker client config, and start the
  inner `dockerd` with the proxy variables removed (`env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy
  -u https_proxy`, as it already does for `JITCONFIG`): it would otherwise inherit them from the
  container environment and route its registry pulls through the proxy.
- The runner image carries the label `gh-runners.proxy-trust=1` once it has this handling.
- Rollout order: deploy the proxy, deploy a runner image with the label, then set
  `PROXY_ENABLED=true`.

### Config additions (`config/runners.env.example`)

```
# Switch on only after the proxy runs and RUNNER_IMAGE carries the label gh-runners.proxy-trust=1
PROXY_ENABLED=false
PROXY_ADDR=172.31.0.1:3128
# Public proxy image built by this repo; pin tag AND digest
PROXY_IMAGE=
PROXY_CACHE_MB=40000
PROXY_NO_PROXY=github.com,.github.com,api.github.com,.actions.githubusercontent.com,.blob.core.windows.net,ghcr.io,pkg-containers.githubusercontent.com,localhost,127.0.0.1,172.31.0.1
```


### Observability

`proxy/proxy-stats.sh`: summarise the proxy's access log from the journal for a time window —
requests, hit ratio (`TCP_HIT`, `TCP_MEM_HIT`, `TCP_REFRESH_UNMODIFIED` vs `TCP_MISS`) and bytes
per host.

### CI (public repo)

- `lint.yml` also covers `proxy/` (shellcheck, hadolint, helper unit tests, via `scripts/lint.sh`).
- `proxy-image-check.yml` (pull requests, read-only) builds the image and runs
  `entrypoint.sh check` (`squid -k parse` on the rendered template) with a throwaway CA generated by
  `openssl` in the job, plus a smoke test.
- `proxy-image-build.yml` publishes the proxy image like `runner-image-build.yml` (push to `main` on
  `proxy/**`, weekly schedule, manual; same permissions, smoke test of the pushed digest, attestation).

### Acceptance scripts

Each implementation step ships `scripts/check-phase7.sh <part>` (read-only: PASS/FAIL with evidence;
parts `image`, `ca`, `service`, `slots`, `stats`, `all`) and, for checks that change state,
`scripts/accept-phase7.sh <scenario>` (`proxied`, `degraded`, `cache`, `mise`, `rotation`; each
restores what it changed). Reports go under `/tmp`, hold no tokens or key material, never print
`docker inspect` output of slot containers, and never read the CA key (permissions only). Both are
modelled on `check-phase4.sh` and `accept-phase3.sh`.

## Security requirements

- The proxy is part of the trusted core: harden it so a compromise stays contained.
- CA with name constraints limited to the allowlist (above); short validity; staged rotation.
- Container: unprivileged user, read-only root filesystem, no capabilities,
  `no-new-privileges`, memory and PID limits, only the listed mounts.
- Squid: clients restricted to `172.31.0.0/24`; ports 80/443 only; `CONNECT` only to 443;
  cache manager reachable only from localhost; upstream certificate verification never relaxed.
- Reachable only inside the `runners` namespace (published on `172.31.0.1`), never from the shared
  WSL namespace or the LAN.
- Squid image rebuilt weekly and pinned by digest; watch Squid security advisories.
- The cache is disposable: `docker volume rm squid-cache` plus a CA rotation is the recovery path.
- The proxy is not an egress control: jobs can still reach the internet directly.

## Resource budget

Proxy container: 1 GB memory limit (`cache_mem 256 MB`). The platform estimate rises by about
1 GB. Cache disk: default 40 GB on the `gh-runners` virtual disk; `install.sh` warns when free
space is below cache size plus 20 %.

## Acceptance checks

1. In a runner container, `curl -sv https://nodejs.org/dist/index.json -o /dev/null` shows the
   local CA as issuer; `curl -sv https://example.com -o /dev/null` shows the real issuer (tunnelled).
2. `curl -sI https://api.github.com` from a runner container does **not** appear in the proxy log.
3. `openssl x509 -in /etc/gh-runners/proxy-ca/active/ca.pem -noout -ext nameConstraints`
   lists exactly the allowlist; a test leaf for `github.com` signed by the CA fails
   `openssl verify` with a name-constraint violation.
4. Running the same workflow twice: the second run shows hits for artifact downloads in
   `proxy-stats.sh`, and the bytes entering the `runners` namespace from the internet drop accordingly
   (amendment 14).
5. `MISE_LOG_HTTP=1 mise install` works through the proxy; Node, pip, cargo and mise's own JDK
   downloads from allowlisted hosts succeed with the local CA (Maven and Gradle do not use the proxy).
6. Stopping `runners-proxy`: the next jobs start in degraded mode, succeed, and log a warning.
7. `docker inspect runners-proxy` shows non-root user, read-only root filesystem, `CapDrop: ALL`;
   `ca.key` is `0640` root:`<proxy UID>`.
8. From the shared WSL namespace, `172.31.0.1:3128` is unreachable.
9. Staged rotation dry run: stage, then activate while a long job runs; the job is unaffected.

## Recommendations for the private target repos (documentation, not code)

Commit lockfiles with hashes so a poisoned cache entry fails verification instead of running:
`mise.lock`, npm `package-lock.json` integrity, `pip install --require-hashes`, Gradle dependency
verification. Repos installing without lockfiles rely on the cache alone.

## Not pursued

A shared read-only mise tool store was considered and dropped: with the proxy, mise downloads are
served locally, and jobs keep running `mise install` unchanged. Do not add a mise store or any
other shared tool volume. Jobs should still pass `GITHUB_TOKEN` to mise steps, because mise's
GitHub API lookups bypass the proxy and are rate-limited per IP when unauthenticated.
