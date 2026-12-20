# Caching proxy (Phase 7)

Human steps, run inside the `gh-runners` distro unless stated. Paste the output of each check back.
The design and its amendments are in [`design/caching-proxy.md`](design/caching-proxy.md); this page is
the operating manual.

## 1. What it is

One Squid container (`runners-proxy`, started by `runners-proxy.service`) on the runner daemon, published
on `172.31.0.1:3128`. That address exists only inside the `runners` network namespace: the shared WSL
namespace and the LAN cannot reach it. Slot containers use it so that public artifacts (tool binaries,
language runtimes, package tarballs) are downloaded once instead of once per job.

| Traffic | What the proxy does |
|---|---|
| Hosts in the allowlist (`/etc/gh-runners/proxy/hosts.txt`, source: `proxy/allowlist/hosts.txt`) | Decrypts HTTPS with the local CA and caches `GET` and `HEAD`. |
| `storage.googleapis.com` (in the allowlist, but special) | Decrypted like the others, because it serves every Cloud Storage bucket; **only** the versioned Chrome for Testing archives (`/chrome-for-testing-public/<version>/<platform>/<name>.zip`, used by Selenium Manager, Puppeteer and others) are stored. Every other object on that host is answered and never cached. |
| apt mirrors on port 80 (`proxy/allowlist/http-hosts.txt`, baked into the proxy image) | Caches `GET` and `HEAD` of plain HTTP. No TLS is involved, so no CA constraint applies. Packages and `by-hash` files are kept for a long time; `InRelease`, `Packages` and other `dists/` metadata follow the mirror's own freshness and are revalidated when `apt` asks. |
| Every other host (`CONNECT` to port 443) | Tunnels the connection untouched. Nothing is decrypted or cached. |
| GitHub control plane, Actions storage, `ghcr.io` (`PROXY_NO_PROXY`) | Never reaches the proxy: the job connects directly. |
| Containers started inside a job (`docker run`, `docker build`) | No proxy settings, they go direct. Docker Hub pulls use the registry mirror. |

Rules that keep private content out of the cache:

- Only the allowlisted public hosts are decrypted. A request that carries an `Authorization` header is
  **never** cached, whatever the server says (`registry.npmjs.org` also serves private packages).
- `storage.googleapis.com` is the one allowlisted host that also serves private content (private buckets,
  signed URLs). Squid stores a response from it only when the URL path has the shape of a Chrome for Testing
  archive (`proxy/squid.conf.template`, `gcs_cft_archive`); the rest is passed through. Query strings are
  never logged (`strip_query_terms on`), so a signed URL does not reach the journal.
- Jobs cannot write to the cache. Only upstream responses to allowlisted GETs are stored, keyed by URL.
- The local CA is name-constrained to exactly the allowlist (RSA 3072, 90 days). A stolen CA key can only
  impersonate those public hosts. The key never leaves the host and is never in an image or in git.
- A broken or absent proxy never stops a slot: the job then runs uncached ("degraded mode", with a warning
  in the journal).

## 2. Configure and deploy

The settings are in `config/runners.env.example`; copy any that are missing into
`/etc/gh-runners/runners.env` (a file made before Phase 7 has none of them, and `check-phase7.sh slots`
fails on a missing `PROXY_NO_PROXY`):

| Setting | Meaning |
|---|---|
| `PROXY_IMAGE` | `ghcr.io/<owner>/runner-proxy:<tag>@sha256:<digest>`, from the job summary of `proxy-image-build`. Tag **and** digest, or the unit refuses to start (exit 78). |
| `PROXY_ADDR` | `172.31.0.1:3128`: an address on the runner daemon's `docker0`, never all interfaces. |
| `PROXY_CACHE_MB` | Cache size on disk (default 40000). `install.sh` warns when free space is below it plus 20 %. |
| `PROXY_NO_PROXY` | Hosts that bypass the proxy. Keep GitHub, Actions storage and `ghcr.io` in it. |
| `PROXY_ENABLED` | `true` makes slots use the proxy. Slots read it at each start (each job). Keep `false` until the checks below pass. |

Rollout order, one step each, with its check:

```bash
git pull && sudo ./install.sh
sudo scripts/check-phase7.sh image      # the published proxy image (once per new PROXY_IMAGE)
sudo scripts/check-phase7.sh ca         # the CA, its name constraints, trust directory, timer
sudo scripts/check-phase7.sh service    # the proxy container, hardening, interception, cache hit
sudo scripts/check-phase7.sh slots      # the slot wiring and the runner image label
```

`RUNNER_IMAGE` must be an image with the label `gh-runners.proxy-trust=1`; a slot with an older image runs
degraded. Pull the pinned image once (`sudo docker pull <RUNNER_IMAGE>`) before `check-phase7.sh slots`.

## 3. Acceptance

`check-phase7.sh` parts are read-only. `accept-phase7.sh` scenarios start throwaway containers; each
restores what it changed, also after Ctrl-C. Reports go to `/tmp` and hold no tokens or key material.

| Design check | Command |
|---|---|
| 1. Local CA is the issuer for an allowlisted host, the real issuer for others | `sudo scripts/accept-phase7.sh proxied` |
| 2. `api.github.com` never reaches the proxy | `proxied` (one container), `check-phase7.sh stats` (all jobs) |
| 3. CA name constraints list exactly the allowlist, a `github.com` leaf fails | `sudo scripts/check-phase7.sh ca` |
| 4. A second download is a hit and costs no internet traffic | `sudo scripts/accept-phase7.sh cache` |
| 5. `MISE_LOG_HTTP=1 mise install`, Node, npm, pip with the local CA | `sudo scripts/accept-phase7.sh mise`, and `proxied` for pip and Python |
| 6. Proxy stopped: slots run degraded and succeed, with a warning | `sudo scripts/accept-phase7.sh degraded` (needs `PROXY_ENABLED=true` and an idle slot) |
| 7. Container hardening, `ca.key` mode | `sudo scripts/check-phase7.sh service` |
| 8. Not reachable from the shared WSL namespace | `check-phase7.sh service` |
| 9. Staged rotation while a client runs | `sudo scripts/accept-phase7.sh rotation` |

Notes on the scenarios:

- `cache` downloads one 28 MB Node tarball twice and leaves it in the cache. The traffic comparison counts
  bytes entering the `runners` namespace, so run it when no job is downloading anything.
- `mise` downloads a pinned, checksum-verified mise release (`MISE_VERSION` and `MISE_SHA256` at the top of
  its section in `scripts/accept-phase7.sh`) plus a Node and a JDK, about 300 MB, and takes minutes. When
  you move the pin, take a release at least 14 days old and its checksum from the release's
  `SHASUMS256.txt`. Cargo, Go and Maven are not covered: the runner image has none of them.
- `rotation` is a rehearsal on a throwaway second proxy (port 3129, own volumes) with a throwaway CA. It
  proves the mechanics: a client that started after the stage keeps working while the CA is switched under
  it, and the clean-up retires the old CA. It does not touch the live proxy, the real CA or any slot, and it
  does not wait the 24 hours between stage and activate (`activate --force`).

## 4. Operations

**Statistics.** `proxy/proxy-stats.sh` (run from the checkout) summarises the access log from the journal: requests, hit ratio and
bytes per host. It prints host names only, never paths or query strings.

```bash
sudo proxy/proxy-stats.sh                      # the last 24 hours
sudo proxy/proxy-stats.sh --since "2 hours ago" --top 30
sudo proxy/proxy-stats.sh --since "2026-12-16 09:00" --until "2026-12-16 10:00" --tunnelled
sudo scripts/check-phase7.sh stats             # the same data with PASS/FAIL checks
```

A *hit* is `TCP_HIT`, `TCP_MEM_HIT`, `TCP_IMS_HIT` or `TCP_REFRESH_UNMODIFIED`. `--tunnelled` also lists the
hosts of tunnelled connections (outside the allowlist), which can name private services: leave it off
when you paste a report.

**Degraded mode.** `journalctl -u 'gh-runner@*' | grep 'caching proxy'` shows, per slot start, either
`caching proxy in use at <addr>` or `caching proxy not used, this job runs uncached (<reason>)`. The reason
is one of: `PROXY_ENABLED` is not `true`, a bad `PROXY_ADDR`, the runner image lacks the label, no CA
certificate in `trust/`, no answer from the proxy. To switch the proxy off for all slots set
`PROXY_ENABLED=false`; slots pick it up at their next start. Running jobs are not touched.

**CA rotation.** `runners-proxy-ca.timer` runs daily (`runners-proxy-ca.sh auto`, one step per run) and starts
a rotation when the active CA expires in under 30 days or the allowlist differs from the one the CA was
issued for. The steps are *stage* (the new certificate goes into `trust/`, jobs started from now on trust
both), *activate* at least 24 hours later (the proxy restarts with the new CA and mints its leaf certificates again) and *clean up* on the next run (the old certificate leaves `trust/`, the old key is deleted).
`sudo runners-proxy-ca.sh status` shows where it stands; `stage`, `activate` and `cleanup` run a step by
hand. A job that started before a stage and is still running at the activation does not trust the new CA:
the 24 hours exist for that, and no job runs that long.

**Changing the allowlist.** Edit `/etc/gh-runners/proxy/hosts.txt` (exact lower-case host names, no
wildcards; `install.sh` copies the repository's list only once and tells you when the two differ). The next
timer run notices the change and starts a rotation: the proxy only intercepts the hosts its CA permits, so
a new host takes effect after the activation. Check the new host with `check-phase7.sh service` afterwards.

**`storage.googleapis.com` needs the right order.** The path rule that limits what is stored from it is part
of the proxy image. Pin a `PROXY_IMAGE` that has it (the image built after design amendment 17) and run
`sudo ./install.sh` **before** the host goes into `/etc/gh-runners/proxy/hosts.txt`: an older image with that
host on its allowlist would store every public object of every bucket. `install.sh` does not overwrite the
host's `hosts.txt`, so add the line by hand.

**Cache.** The cache is disposable. To empty it:

```bash
sudo systemctl stop runners-proxy.service
sudo docker volume rm squid-cache
sudo systemctl start runners-proxy.service
```

**New proxy image.** `proxy-image-build` publishes weekly and on changes under `proxy/`. Put the new tag and
digest in `PROXY_IMAGE`, run `git pull && sudo ./install.sh` (it restarts the proxy; slots meanwhile run
degraded or keep their connections) and `sudo scripts/check-phase7.sh image && sudo scripts/check-phase7.sh service`.
Watch the Squid security advisories: a fixed Squid release means a rebuild and a re-pin.

## 5. Residual risks

- **Release assets of private repositories.** They are downloaded from signed URLs on allowlisted hosts
  (`release-assets.githubusercontent.com`, `objects.githubusercontent.com`). The cache key for those is the
  asset path without the signature, which contains an unguessable UUID. Another repository's job that
  already knows the UUID could get the cached bytes. Accepted; keep private release assets out of
  workflows that run untrusted code.
- **`storage.googleapis.com` is decrypted as a whole.** The path rule limits what is *stored*, not what is
  *decrypted*: a job's own downloads from a private bucket, on that host, pass through the proxy in clear
  (never stored, and the log has no query string), and the name constraints of the CA now permit that host,
  so a stolen CA key could impersonate any Cloud Storage bucket to a runner. Accepted for the gain (the
  Chrome for Testing archives are a large download that every Selenium or Puppeteer job repeats); take the
  host out of `hosts.txt` to undo it. Buckets addressed as `<bucket>.storage.googleapis.com` are other host
  names and stay tunnelled. Whether Selenium Manager trusts the local CA through `SSL_CERT_FILE` or the system
  store was not verified on a host: check the first Selenium job with `proxy-stats.sh` (hits for
  `storage.googleapis.com`).
- **A poisoned cache entry.** The proxy verifies upstream certificates, but a compromised upstream or a bug
  could still put bad bytes in the cache. Lockfiles with hashes make that fail verification instead of
  running (section 6).
- **apt through the plain-HTTP cache.** `apt` verifies the signed metadata and the package hashes itself, so a
  poisoned entry fails verification there. The list of mirrors is in the proxy image, so a change is reviewed and
  ships as a new digest. HTTPS requests to those hosts are tunnelled, not cached.
- **Disk share.** The cache is one LRU store: a large volume of `.deb` files can evict tool binaries earlier.
  Watch the hit ratio per host with `proxy-stats.sh`; raise `PROXY_CACHE_MB` if needed.
- **The CA key is on the host** (`/etc/gh-runners/proxy-ca/gen/<id>/ca.key`, `0640` root:`13`). The
  name constraints limit what it can sign. It is never installed in `gh-runners` itself, in other distros,
  on Windows or in an image.
- **The proxy is not an egress control.** Jobs can still connect anywhere directly.
- **Tools that ignore `HTTPS_PROXY`** (Java: Maven, Gradle) go direct and need no CA. Containers started
  inside a job go direct too, and do not trust the local CA.

## 6. Advice for the private repositories

Documentation, not code:

- Commit lockfiles with hashes: `mise.lock`, npm `package-lock.json` (integrity), `pip install
  --require-hashes`, Gradle dependency verification. Without them a job relies on the cache alone.
- Pass `GITHUB_TOKEN` to steps that run `mise`: mise's GitHub API lookups bypass the proxy and are rate
  limited per IP when unauthenticated.
- Nothing needs to change in the workflows: `mise install`, `npm ci`, `pip install` and `curl` work through
  the proxy because the slot sets the proxy and certificate variables for the runner process.
- Do not add a shared tool volume or a shared mise store: the cache replaces both.
