# gh-wsl-runners

Ephemeral, parallel GitHub Actions self-hosted runners for **private repositories**,
running in a dedicated WSL2 distro on a Windows host.
**This repository is public.** It holds the code and builds the runner image; it never runs jobs
on self-hosted runners. Read this whole file before changing anything.
Machine-specific facts live in `CLAUDE.local.md` (gitignored) when present.

## Goals (non-negotiable)

- **Private repos only.** Runners register per repository (personal-account model: no org,
  no runner groups). The slot scripts must **refuse to register** on a repository that is not
  private, checked through the API before every registration.
- **Ephemeral.** Every job runs in a fresh container that is destroyed afterwards, including its
  Docker state. Only the registry mirror and the caching proxy's cache (Phase 7: public artifacts
  only, jobs never write to it) survive between jobs. There is no shared tool volume.
- **Parallel.** A fixed number of slots (default 3), set by config.
- **Tooling close to `ubuntu-latest`**, which is Ubuntu 26.04 since the Oct–Nov 2026 migration.
  Full parity with GitHub's VM image is not a goal; parity for the tools our workflows use is.

## Public repository rules

- **No self-hosted runners for this repo.** No workflow here uses `self-hosted` or
  `wsl-ubuntu-26.04` labels. The GitHub App is not installed on this repo, and the slot guard would
  refuse it anyway. The smoke test lives in a separate private repo (template in `examples/`).
- **Workflows run on GitHub-hosted runners only.** Top-level `permissions: contents: read`.
  Publishing jobs trigger only on `push` to `main`, `schedule` and `workflow_dispatch`, and are the
  only jobs with `packages: write` / `id-token: write` / `attestations: write`.
  `pull_request` is allowed for lint jobs with read-only permissions. Never `pull_request_target`.
  Pin every action by full commit SHA.
- **Nothing environment-specific in committed files.** No account or repo names, App or
  installation IDs, hostnames, employer or device details. Use placeholders such as `<owner>`;
  real values belong in `/etc/gh-runners/*.env` on the host or in `CLAUDE.local.md`.
- **The runner image is public.** Never bake tokens, keys, internal URLs or personal config into it.

## Environment constraints

- Windows host **without PowerShell**. Windows-side steps use `cmd.exe` or the GUI and are done by
  the human (`docs/windows-host-setup.md`). Never generate PowerShell.
- All WSL2 distros share **one VM**: one kernel, one memory cap from `.wslconfig`, and **one network
  namespace**. The runner distro must coexist with other distros that may run their own
  Docker Engine. No Docker Desktop.
- Direct internet access assumed. No proxy, no TLS inspection.
- Runner host: distro `gh-runners` (Ubuntu 26.04, systemd enabled).
- Development (this repo, Claude Code) happens in a **separate dev distro**. Deployment is
  `git pull` + `sudo ./install.sh` inside `gh-runners`, run by the human.

## Architecture

1. `runners-netns.service` creates network namespace `runners`, a veth pair
   (10.200.0.1/30 shared side, 10.200.0.2/30 namespace side) and NAT out via `eth0`.
   Its only footprint in the shared namespace is three iptables rules that use no Docker chain names.
2. `docker.service` runs **inside** that namespace through a drop-in that starts `dockerd` behind
   `nsenter --net=/run/netns/runners`. It must not use `NetworkNamespacePath=`: systemd then gives
   `dockerd` a private mount namespace, `containerd` cannot see the container root filesystems it
   mounts, and every container fails with `executable file not found` (found on the real host).
   It has its own `docker0` (bip 172.31.0.1/24) and its own iptables. The Unix socket
   `/var/run/docker.sock` stays reachable from the shared namespace.
3. `runners-mirror.service`: Docker Hub pull-through cache container on the runner daemon,
   published on `172.31.0.1:5000`.
4. `gh-runner@N.service`: each slot is assigned to **one private repository**. Each start mints a
   GitHub App installation token, verifies the repository is private, requests a repo-level JIT
   runner config, and runs one `--privileged` container (runner + its own `dockerd`, i.e. DinD)
   with `--rm`, an anonymous volume on `/var/lib/docker`, and `--cpus`/`--memory` limits.
   The runner takes one job and exits; the container and its Docker state are removed;
   systemd restarts the slot with a new JIT config.
5. The runner image is built **here, on GitHub-hosted runners**, published as a public package
   `ghcr.io/<owner>/runner-ubuntu-26.04`, and pulled by the host **pinned by digest**. Nothing
   changes on the host until the human updates the digest in `runners.env`.
6. `runners-proxy.service` (Phase 7, complete and running on the host): a Squid caching proxy container on the runner daemon,
   published on `172.31.0.1:3128`. Slot containers use it for allowlisted public hosts only; see
   Phase 7.

### Repository assignment

A repo-level runner only takes jobs from the repository it registered to.

- **Now (Phase 3): static assignment.** `GITHUB_REPO` in `/etc/gh-runners/runners.env` is the
  default for all slots; `/etc/gh-runners/slot-N.env` overrides it for slot N.
- **Optional (Phase 6, accepted on the host 2026-12-19): demand-based assignment**, opt-in per slot with `ASSIGNMENT=dynamic` in `slot-N.env` and `RUNNER_REPOS` in `runners.env`; static slots stay as they are. See Phase 6 and `docs/slots.md` section 6.

### Decisions already made (ask before revisiting)

| Decision | Reason |
|---|---|
| Public code/image repo, private target repos | Free hosted builds, no pull credential on the host; runners still serve private repos only. |
| Image pinned by digest on the host | A compromised build in the public repo cannot silently change what runners execute. |
| Repository-level runners; static slot-to-repo assignment by default, optional demand-based assignment per slot (Phase 6, approved 2026-12-19) | Personal accounts have no org-level runners or runner groups, so a runner serves only the repository it registered to. A static slot registers on its fixed repository. A dynamic slot (`ASSIGNMENT=dynamic`) registers a fresh JIT runner on whichever repository in `RUNNER_REPOS` has an unmet queued job, so mixed mode keeps a warm static slot where latency matters. |
| Phase 6 dispatcher: one central polling service, explicit `RUNNER_REPOS` list by default and `RUNNER_REPOS=*` (every private repository the App is installed on) as an opt-in, explicit per-slot mode, no webhooks, no per-repository cap | Polling with conditional requests (a 304 is free) needs no inbound listener and no webhook secret. An explicit list means a newly created private repository with the App installed gets no runners until it is listed (approved 2026-12-19: `*` makes the App's repository selection the access list instead, for owners who prefer that; it is never the default); an explicit mode means forgetting `GITHUB_REPO` never switches a slot by accident. A dead dispatcher only stops dynamic slots from taking work (the snapshot is distrusted after `ASSIGN_MAX_AGE_SEC`); static slots and running jobs are unaffected. The private guard still runs before every registration. |
| Private-repo guard in code | Runner groups normally block public repos; without them, the scripts enforce it. |
| GitHub App, installed on selected private repos only | Short-lived tokens, scoped to chosen repos. |
| Fixed systemd slots, no autoscaler | Memory caps parallelism anyway. Avoids a third-party autoscaler holding credentials and the scale set API still in public preview. Uses only the GA JIT REST API. |
| No Kubernetes / k3s | Overhead without benefit on a single node. |
| Docker Engine, not Podman | Workflows rely on Docker: `container:`, `services:`, `docker build`, Docker container actions. |
| DinD inside each runner container, not the host socket | Parallel jobs must not share daemon state. One `--memory` limit covers runner and its `dockerd`. |
| Dedicated network namespace for the runner `dockerd` | Two `dockerd` instances in the shared WSL namespace fight over `docker0` and Docker's iptables chains. |
| Default WSL NAT networking (not mirrored) | Does not change behaviour for other distros; keeps listeners off the LAN. |
| Squid caching proxy with selective TLS interception (Phase 7) | Cuts the download volume of public artifacts (tool binaries, runtimes, package tarballs). Jobs never write to the cache; only upstream responses from allowlisted public hosts are stored, keyed by URL. |
| Interception limited to `proxy/allowlist/hosts.txt`; the local CA is name-constrained to exactly that list, valid 90 days, rotated in stages | A stolen CA key can only impersonate allowlisted public hosts. The allowlist is the single source for the Squid ACLs and the CA constraints. |
| `storage.googleapis.com` is decrypted but stored only for the Chrome for Testing archive shape (approved 2026-12-20) | The host serves every Cloud Storage bucket, public and private, so it is the one allowlisted host that is not "public only". Squid `cache deny`s it unless the path is `/chrome-for-testing-public/<version>/<platform>/<name>.zip`; query strings are never logged. Accepted cost: the CA's name constraints cover the whole host (a stolen CA key could impersonate any bucket to a runner) and a job's private Cloud Storage downloads pass through the proxy in clear, never stored. Undo: remove the host from `hosts.txt`. See `docs/proxy.md` and design amendment 17. |
| Everything off the allowlist is tunnelled, GitHub control plane / Actions storage / ghcr.io bypass the proxy | Private content (repo contents, private packages, Actions artifacts and caches) never passes through the cache. On allowlisted hosts, authenticated requests are not cached (next rows). Accepted residual risk: release assets of private repositories come from signed URLs on allowlisted hosts and are keyed by their unguessable UUID path (see `docs/proxy.md`). |
| Proxy settings only for the runner process and job steps, not for containers started inside jobs | Their images do not trust the local CA. Docker Hub pulls keep using the registry mirror. |
| Degraded mode: a broken or absent proxy never stops a slot | Jobs then run uncached, with a warning in the journal. The proxy is an optimisation, not a dependency. |
| The slot probes the proxy from inside the `runners` namespace and checks that the runner image supports the proxy | The proxy is published on `172.31.0.1`, which the shared namespace (where `slot-run.sh` runs) cannot reach by design, so a plain TCP connect would always fail. A runner image without the trust handling (image label `gh-runners.proxy-trust=1`) would fail TLS in proxied jobs, so it gets degraded mode instead. |
| Requests that carry an `Authorization` header are never cached | Allowlisted hosts such as `registry.npmjs.org` also serve private packages. The cache must not hand one repository's private content to another repository's job, whatever the upstream cache headers say. |
| Plain-HTTP caching of apt mirrors, list baked into the proxy image (`proxy/allowlist/http-hosts.txt`) | The first real traffic showed plain-HTTP `apt` as the largest download volume. No TLS is decrypted for it, so no CA constraint applies; keeping the list in the image (not a host file) means a change is reviewed and ships as a new digest. apt verifies signatures and hashes itself; `Authorization` requests are still never cached. |
| Proxy image built in this repo, pinned by tag and digest on the host (`PROXY_IMAGE`) | Same trust model as the runner image. The CA key is generated on the host and never enters an image or git. |
| A shared read-only mise tool store was considered and dropped | With the proxy, mise downloads are served locally and jobs keep running `mise install` unchanged. Do not add a mise store or any other shared tool volume. |

### Resource budget (example for a 32 GB host)

`.wslconfig`: `memory=22GB`, `processors=14`, `swap=8GB`. Per slot: `--cpus 4 --memory 5g`.
3 slots = 15 GB; platform (kernel, dockerd, mirror) ~3 GB, plus the Phase 7 proxy (`--memory 1g`,
`cache_mem 256 MB`) for ~4 GB; about 3 GB remain for other distros. Disk (Phase 7): the proxy cache
defaults to 40 GB (`PROXY_CACHE_MB`) on the `gh-runners` virtual disk; `install.sh` warns when free
space is below cache size plus 20 %.
Slot count and limits come from config, not code.

## Repository map

| Path | Status | Purpose |
|---|---|---|
| `host/runners-netns.sh` | done: ran on the host, `check-phase1.sh` 22 of 22 (Phase 1) | Idempotent netns + veth + NAT setup |
| `host/systemd/runners-netns.service` | done: ran on the host, `check-phase1.sh` 22 of 22 (Phase 1) | Oneshot unit running the script |
| `host/systemd/docker.service.d/netns.conf` | done: ran on the host, `check-phase1.sh` 22 of 22 (Phase 1) | Moves `dockerd` into the namespace |
| `host/docker/daemon.json` | done: ran on the host, `check-phase1.sh` 22 of 22 (Phase 1) | Runner daemon config (bip, pools, logs) |
| `image/docker-daemon.json` | done: inner dockerd verified on the host (Phase 2) | Inner DinD daemon config (mirror) |
| `slots/systemd/gh-runner@.service` | done: passes `systemd-analyze verify`, ran 3 slots on the host (2026-12-15) | Slot template unit with per-slot override file |
| `config/runners.env.example` | done: in use on the host | Shared settings; real file at `/etc/gh-runners/runners.env` |
| `config/slot.env.example` | done: in use on the host | Per-slot override; real files at `/etc/gh-runners/slot-N.env` |
| `examples/runner-smoke/` | done: the private smoke repository was created from it (Phase 5) | Template for the **private** smoke-test repo |
| `docs/*.md` | drafted | Windows-side setup, GitHub App setup, repo settings |
| `slots/lib/app-token.sh` | done: unit-tested with stubs, ran on the host (2026-12-15) | GitHub App JWT → installation token |
| `slots/lib/repo-guard.sh` | done: unit-tested with stubs; ran on the host, but its `private` check only in the unit tests (see Phase 3 status) | Fail unless the slot's repo is private and the App can access it |
| `slots/lib/jitconfig.sh` | done: unit-tested with stubs, ran on the host (2026-12-15) | Token → repo-level JIT config |
| `slots/lib/slot-run.sh` | done: unit-tested with stubs, ran on the host (2026-12-15); proxy wiring (Phase 7 step 4) ran on the host: `accept-phase7.sh proxied` and `degraded` 14 of 14 each (2026-12-16) | Guard, get JIT, `exec docker run` (plus the proxy arguments from `proxy.sh`) |
| `slots/lib/proxy.sh` | done: unit-tested with stubs (`scripts/test-slots.sh`), ran on the host (2026-12-16, `accept-phase7.sh proxied` and `degraded`) | Library sourced by `slot-run.sh` and `scripts/accept-phase7.sh`: proxied or degraded mode (flag, address, image label, trust certificates, probe from inside the `runners` namespace) and the `docker run` arguments; never fails the caller |
| `slots/lib/slot-cleanup.sh` | done: unit-tested with stubs, ran on the host (2026-12-15) | Delete the slot's runner registration on stop |
| `slots/lib/common.sh` | drafted, unit-tested | Shared helpers: API calls (Authorization on stdin, no redirects), exit-code classes (0 / 1 transient / 78 config), backoff |
| `scripts/test-slots.sh` | drafted | Tests of `slots/lib/*.sh` with stub `curl` and `docker` (part of `scripts/lint.sh`, runs in CI) |
| `image/Dockerfile`, `image/entrypoint.sh` | done: published, attested, tested on the real host and end to end with a JIT config (2026-12-15); the proxy trust handling and the label `gh-runners.proxy-trust=1` (Phase 7 step 4) are published and pinned on the host, `check-phase7.sh slots` 10 of 10 (2026-12-16) | Ubuntu 26.04 runner image with DinD; the entrypoint installs the CA certificates mounted at `/run/proxy-trust` before `dockerd` starts and falls back to no proxy if that fails |
| `scripts/test-image-entrypoint.sh` | drafted (part of `scripts/lint.sh`) | Tests of the entrypoint's proxy trust functions (sourced; real `openssl`, stub `update-ca-certificates` and `dockerd`) |
| `host/runners-mirror.sh`, `host/systemd/runners-mirror.service` | drafted, tests with stubs, not yet run on the host | Pull-through cache container (refuses an image not pinned by digest, exit 78) |
| `host/runners-prune.sh`, `host/systemd/runners-prune.{service,timer}` | drafted, tests with stubs, not yet run on the host | Weekly outer-daemon pruning: keeps the pinned runner and mirror images, never the mirror volume |
| `scripts/test-host.sh` | drafted | Tests of the mirror and prune scripts and `configure_mirror` (stub `docker`, `systemctl`; part of `scripts/lint.sh`) |
| `scripts/check-phase4.sh`, `docs/mirror.md` | drafted | Host-side mirror and prune report, and the setup, acceptance and operations steps |
| `install.sh` | Phases 1, 3 and 4 (netns, Docker, slot scripts and unit, enables slots 1..`SLOT_COUNT`, mirror and prune timer) | Idempotent deploy into `gh-runners` |
| `.github/workflows/lint.yml` | done: runs on every PR | shellcheck, actionlint, JSON, unit and policy checks on hosted runners (hadolint included) |
| `scripts/lint.sh`, `scripts/install-lint-tools.sh` | done: used locally and in CI | Lint entry point (local and CI) and pinned, checksum-verified CI tool installer |
| `gh-runners.cmd`, `host/bootstrap-distro.sh` | drafted, untested on Windows (the bash side is unit-tested in `scripts/test-host.sh`) | Full setup from `cmd.exe` with no shell in the distro: creates the `gh-runners` distro with `wsl.exe`, provisions it (wsl.conf, full package upgrade, unattended security updates with Docker blacklisted and held, admin user, git, clone), waits for systemd, installs `runners.env` and the App key from Windows files (BOM/CRLF stripped, validated, never echoed), runs `install.sh` and the check scripts |
| `scripts/accept-phase3.sh` | done: ran 4b-4d on the host (2026-12-15) | Automates acceptance scenarios 4b-4d on the host and writes a masked report (see `docs/slots.md`) |
| `scripts/check-phase3.sh`, `docs/slots.md` | done: ran on the host (49 checks, Phase 3) | Host-side slot state report (installed files, config shape, units, containers, registered runners) and the setup, acceptance and operations steps |
| `scripts/check-phase1.sh` | done: 22 of 22 on the host (Phase 1) | Host-side Phase 1 acceptance checks and diagnostics report (run as root in `gh-runners`) |
| `.github/workflows/image-check.yml` | drafted | Build-only PR check of the image plus a privileged dind smoke test (read-only, no push) |
| `.github/workflows/runner-image-build.yml` | done, ran from main | Weekly + on-change image build, push, smoke test of the pushed digest, provenance attestation, digest in the job summary |
| `scripts/smoke-image.sh` | drafted; ran locally against a locally built image, with a negative control for the dockerd environment check | Image smoke test shared by `image-check.yml` and the publishing workflow; also checks the proxy-trust label, the CA installation and that the inner `dockerd` inherits no proxy variable |
| `scripts/test-image-jit.sh`, `docs/runner-image.md` | done: the end-to-end JIT run took a job on the host (Phase 2) | Manual image tests: inner dockerd smoke test and an end-to-end run with a JIT config from your own `gh` login |
| `README.md`, `SECURITY.md`, `.mise.toml`, `.gitattributes` | done | Entry page and doc links, vulnerability reporting, pinned lint tools (keep in step with `scripts/install-lint-tools.sh`), CRLF rule for `*.cmd` |
| `docs/design/caching-proxy.md` | approved design | Phase 7 design; this file's Phase 7 section summarises it |
| `slots/lib/dispatcher.sh`, `host/systemd/runners-dispatcher.service`, `scripts/test-dispatcher.sh` | Phase 6 step 2: done: unit-tested with a stub `curl` that serves ETags (`scripts/test-dispatcher.sh`, mutation-checked, part of `scripts/lint.sh`); runs on the host (2026-12-19, `check-phase6.sh` and `accept-phase6.sh`) | Demand dispatcher: eligible repositories (`RUNNER_REPOS` ∩ installation ∩ private), queued jobs and idle runners per repository with conditional requests, atomic `/run/gh-runners/demand.json` (0600), removed on stop; two narrow tokens (`app-token.sh` `TOKEN_REPOSITORIES`); exit 78 for configuration trouble |
| `slots/lib/assign.sh`, `slots/lib/idle-watchdog.sh`, dynamic mode in `slots/lib/slot-run.sh`, claim removal in `slots/lib/slot-cleanup.sh` | Phase 6 step 3: done: unit-tested with stubs (`scripts/test-slots.sh`, mutation-checked); ran on the host with two dynamic slots (2026-12-19) | `assign.sh claim` waits under `flock` for demand in the dispatcher snapshot (`unmet = queued - idle runners - live claims`, oldest job first, stale snapshot not trusted) and prints the repository; `slot-run.sh` then takes the usual path (guard, JIT) with it; `idle-watchdog.sh` stops a runner that took no job within `RUNNER_IDLE_TIMEOUT_SEC`; static slots unchanged |
| `scripts/check-phase6.sh`, `scripts/accept-phase6.sh`, `install.sh` (`configure_dispatcher`, per-slot `ASSIGNMENT` checks), `config/*.example`, `docs/slots.md` section 6 | Phase 6 step 4: done: `install.sh` parts tested with a stub `systemctl` in `scripts/test-slots.sh`; `check-phase6.sh` 35 of 35 and `accept-phase6.sh` 23 of 23 on the host (2026-12-19) | `check-phase6.sh` (read-only: files, config, dispatcher unit, snapshot shape and age, claims, dynamic slots, the watchdog's narrow token against GitHub); `accept-phase6.sh` scenarios `idle`, `claim` (also records the fresh-runner offline window), `timeout`, `stale`, and `split` (two repositories, oldest first; passed 16 of 16 on the host, 2026-12-19); `install.sh` starts `runners-dispatcher.service` only when `RUNNER_REPOS` is valid and a slot is dynamic |
| `docs/design/dynamic-assignment.md` | approved design (2026-12-19), implemented and accepted on the host, results recorded in it | Phase 6 design (demand-based assignment) |
| `scripts/probe-queue.sh`, `examples/runner-smoke/.github/workflows/probe-queue.yml` | Phase 6 step 1: written, unit-tested with stubs (`scripts/test-slots.sh`, mutation-checked); ran against GitHub (results in the design doc) | Read-only probe of the queue API behaviour the dispatcher relies on (queued jobs in in_progress runs, `needs` jobs, labels, 304 and rate limit, App permission with `--app`) and the example workflow that leaves jobs queued on purpose |
| `scripts/test-proxy.sh` | drafted | Tests of the proxy entrypoint (stub `squid`), the StoreID helper, `proxy-stats.sh` and `ca-rotate.sh` (real `openssl`, including name-constraint violations and the stage/activate/clean-up cycle); later the proxy-service tests; part of `scripts/lint.sh` |
| `.github/workflows/proxy-image-check.yml`, `.github/workflows/proxy-image-build.yml` | done: ran on GitHub (PR check passed; `proxy-image-build` published and attested the image, 2026-12-16) | PR build-only check of the proxy image (throwaway CA, `entrypoint.sh check`, smoke test) and the publishing workflow (push to `main` on `proxy/**`, weekly, manual; same permissions, smoke test of the pushed digest and attestation as `runner-image-build.yml`) |
| `scripts/smoke-proxy-image.sh` | done: ran locally against a locally built image (2026-12-16, Squid 7.7) | Proxy image smoke test shared by both workflows: throwaway CA issued by the real `ca-rotate.sh` (name-constrained), a leaf verified for every allowlisted host, hardened start on empty volumes, decrypt vs tunnel, miss then hit, no caching with `Authorization` (negative control run), refused ports |
| `scripts/check-phase7.sh <part>`, `scripts/accept-phase7.sh <scenario>` | `image`, `ca`, `service` and `slots` passed on the real host (2026-12-16; 11 of 11, 28 of 28, 41 of 41, 10 of 10); `proxied` and `degraded` passed on the host (14 of 14 each); `cache` (8 of 8), `mise` (11 of 11) and `rotation` (12 of 12) passed on the host (2026-12-16); `stats` passed 6 of 6 after the probe fix (the first run failed on the `service` check's own `api.github.com` probe, now `raw.githubusercontent.com`; `service` 41 of 41 again); `all` not run | Per step: read-only PASS/FAIL report with evidence (parts `image`, `ca`, `service`, `slots`, `stats`, `all`) and the scenarios that change state (`proxied`, `degraded`, `cache` (the same download twice: miss then hit, the internet traffic into the `runners` namespace drops), `mise` (a pinned, checksum-verified mise release installs Node and a JDK through the proxy), `rotation` (a rehearsal of the staged CA rotation on a throwaway second proxy and CA under a running client)); both save a secret-free report under `/tmp` |
| `proxy/squid.conf.template`, `proxy/allowlist/hosts.txt`, `proxy/allowlist/http-hosts.txt` | reviewed; run in the smoke test (Squid 7.7) and on the host (`check-phase7.sh service` 43 of 43, 2026-12-17) | Squid config (selective client-first bump decided at step 1 from the `CONNECT` host, so leaf certificates name only the requested host and satisfy the CA's name constraints; cache rules, no caching with `Authorization`, pinger off) and the allowlist that drives both the bump/cache ACLs and the CA name constraints |
| `proxy/Dockerfile`, `proxy/entrypoint.sh` | done: built, smoke-tested, published and pulled on the host (`check-phase7.sh image`, 2026-12-17: 14 of 14), runs as the service | Proxy image: `ubuntu:26.04` by digest, `squid-openssl`, runs as `proxy`; entrypoint renders the template, initialises the cache dir; the entrypoint also validates the plain-HTTP mirror list, which the Dockerfile copies into the image (apt caching, design amendment 15) |
| `proxy/sslcrtd-leaf.sh` (installed as `sslcrtd-leaf`; tests in `scripts/test-proxy.sh`) | done: unit-tested with real `openssl` (mutation-checked), run in the smoke test and with Python 3.14 clients, and on the host (`check-phase7.sh service` 41 of 41, 2026-12-16) | Squid certificate helper: mints leaf certificates with key identifiers, `serverAuth` and the host as only name; only for exact allowlist hosts; every leaf must pass `openssl verify -x509_strict` against the signing CA before it is returned |
| `proxy/storeid-github-assets.sh` (installed as `storeid-github-assets`; tests in `scripts/test-proxy.sh`, part of `scripts/lint.sh`) | drafted, unit-tested; URL shapes not yet seen on the real host | StoreID helper: query-less cache key for GitHub release-asset URLs only, `ERR` for everything else |
| `proxy/ca-rotate.sh` (installed as `runners-proxy-ca.sh`), `host/systemd/runners-proxy-ca.{service,timer}` | drafted, unit-tested with real `openssl` and stub `docker`/`systemctl` (`scripts/test-proxy.sh`, `install.sh` parts in `scripts/test-host.sh`); ran on the host: first CA issued and timer enabled (`check-phase7.sh ca` 28 of 28), staged rotation rehearsed (`accept-phase7.sh rotation` 12 of 12, 2026-12-16); no real rotation yet (the first CA expires on 2027-03-16, the daily timer starts one 30 days before that) | Name-constrained CA generation and staged rotation (stage, activate, clean up); `install.sh` issues the first CA once `PROXY_IMAGE` is pinned and enables the daily timer |
| `host/runners-proxy.sh` (installed as `runners-proxy.sh`), `host/systemd/runners-proxy.service` | done: unit-tested with stub `docker` (`scripts/test-host.sh`, `install.sh` `configure_proxy`); runs on the host, `check-phase7.sh service` 39 of 41 on 2026-12-16 (the 2 failures were a bug in the check, fixed) | Runs the hardened proxy container on the runner daemon (refuses with exit 78 an unpinned `PROXY_IMAGE`, a `PROXY_ADDR` outside `172.31.0.x`, a bad cache size, no active CA or an `ca.key` that others can read); optional `PROXY_CONTAINER_NAME` and `PROXY_CACHE_VOLUME` (validated names) exist only for the rotation rehearsal of `accept-phase7.sh` |
| `proxy/proxy-stats.sh` (tests in `scripts/test-proxy.sh`), `docs/proxy.md` | done: unit-tested with log lines from a real Squid 7.7 run (`scripts/test-proxy.sh`, mutation-checked); ran on the host (`check-phase7.sh stats`, and inside `accept-phase7.sh cache` and `mise`, 2026-12-16) | Hit ratio, bytes and requests per host from the journal (host names only, tunnelled hosts only with `--tunnelled`); setup, acceptance, operations, residual risks and lockfile advice for the private repos |

## Implementation phases

Work one phase at a time. Each phase ends with its acceptance checks passing on the real host
(the human runs privileged commands and pastes output back).

**Phase 1 – Host networking, Docker, lint CI.** `install.sh` installs Docker Engine from Docker's apt
repo, the netns script, units, drop-in and `daemon.json`; enables `runners-netns` and `docker`.
Add `lint.yml` (hosted runners, `pull_request` + `push`, read-only).
Acceptance:
- `sudo ip netns exec runners curl -sI https://api.github.com | head -1` returns HTTP 200.
- A container resolves github.com: `sudo docker run --rm alpine nslookup github.com`
  (`scripts/check-phase1.sh` uses a pinned alpine). Verified on the host: no `"dns"` entry needed
  with the WSL DNS tunnel. If it ever fails, add `"dns"` to `daemon.json`.
- `dockerd` shares the host mount namespace (`readlink /proc/1/ns/mnt` equals
  `readlink /proc/$(systemctl show docker -p MainPID --value)/ns/mnt`).
- `sudo ip netns exec runners ip addr show docker0` shows 172.31.0.1.
- `sudo iptables -S | grep 172.31` in the shared namespace prints nothing.
- Restarting Docker in another distro does not break containers here, and vice versa.
- `lint.yml` passes on GitHub.

**Status: complete.** Verified on the real host: 22/22 automated checks of `scripts/check-phase1.sh`,
plus the manual isolation check (restarting Docker in another distro and here, neither side's
containers break).

Known harmless log noise: `dockerd` logs warnings about `/sys/class/net/docker0/...` (for example
`Failed to read stp_state`, `waiting for 20ms`). `dockerd` runs in its own network namespace and
Docker's own code retries and handles it. Do not chase these, and do not treat them as a failure.

**Phase 2 – Runner image and publishing.** `FROM ubuntu:26.04`. Pinned Actions runner release with
SHA-256 check; Docker Engine, containerd, buildx and compose for the inner daemon; user `runner`
with passwordless sudo (matches hosted runners); baseline tools: build-essential, git, git-lfs,
curl, jq, unzip, zip, gh, python3, pip, openssl, netcat. Optional: `pwsh` (Linux), language
runtimes via `/opt/hostedtoolcache`. `entrypoint.sh` starts `dockerd`, waits for it, then
`exec ./run.sh --jitconfig "$JITCONFIG"`. Inner daemon uses `image/docker-daemon.json`.
`runner-image-build.yml`: hosted runner, triggers `push` to `main` (paths `image/**`), weekly
`schedule`, `workflow_dispatch`; tags `YYYY.MM.DD` plus `sha-<commit>`; pushes with `GITHUB_TOKEN`;
generates a build provenance attestation; prints the digest in the job summary.
Acceptance: package is public; `docker pull` works without login; `gh attestation verify
oci://ghcr.io/<owner>/runner-ubuntu-26.04@<digest> --owner <owner>` succeeds; image runs a manual
JIT config locally and `docker info` works inside.

**Status: complete** (2026-12-15). Verified: the publishing workflow ran from `main` (push, smoke test of
the pushed digest, provenance attestation); package public; `docker pull` by digest works without a login;
`gh attestation verify` succeeds (built by `runner-image-build.yml` on a GitHub-hosted runner); a manual JIT
run via `scripts/test-image-jit.sh` took one job in the private smoke repo, `docker run` worked inside it, the
container exited and the runner registration disappeared. Inner dockerd on the real host: cgroup v2 with all
controllers delegated, inner `--memory` container, DNS and iptables fine. Harmless `dockerd` log lines:
containerd config migration notice and `failed check for fsverity support`.

Notes from Phase 2:
- The host has no buildx plugin, so `docker build` there uses the legacy builder: no `COPY --chmod` and other
  BuildKit-only Dockerfile features.
- `gh attestation verify` prints nothing on success when stdout is not a terminal: check the exit code or
  use `--format json`. It needs `gh` 2.49 or newer (the Debian `gh` in the dev distro is too old; use
  `mise exec gh@<version> -- gh ...`).
- Same-day rebuilds move the `YYYY.MM.DD` tag; the digest is the identity. The host pins tag and digest.

**Phase 3 – Slots.** Scripts, unit and `install.sh` are written (PRs: scripts, then unit and install); the
acceptance runs on the real host with the GitHub App, see `docs/slots.md`.
Requirements:
- Slot repo = `GITHUB_REPO` after loading `runners.env` then `slot-N.env`.
- Before every registration, `repo-guard.sh` calls `GET /repos/{owner}/{repo}` and exits with code
  78 unless `private` is `true` (`RestartPreventExitStatus=78` stops the slot); log the reason.
- JIT config never in unit files, environment of long-lived processes, or logs. Pass it to
  `docker run` via `--env-file` from a `0600` file under `/run/gh-runners/`, deleted right after start.
- Runner name: `${RUNNER_NAME_PREFIX}-${SLOT}-$(date +%s)`; record runner id and repo in
  `/run/gh-runners/slot-${SLOT}.id` for cleanup.
- Container name `gh-runner-${SLOT}`; remove a leftover container before starting.
- API errors and rate limits back off via systemd `RestartSec` and `StartLimit*`, no tight loops.
Acceptance: one slot completes a job end to end; then all slots; `systemctl stop gh-runner@1`
removes its registration; pointing a slot at a public repo (e.g. this one) stops the slot with the
guard message and registers nothing.

**Status: complete** (2026-12-15). Verified on the real host with the GitHub App:
- One slot, end to end (4a): six probe jobs on six distinct runner names, about 27 s per job cycle, each
  runner removed itself after its job.
- All slots (4b, `scripts/accept-phase3.sh`, run twice): three jobs started in the same second on three
  slots, three more followed as slots re-registered; 6 of 6 jobs succeeded on 6 distinct runner names and
  6 distinct container host names, `docker run` worked in every job. `scripts/check-phase3.sh` passed
  with all slots waiting (49 checks).
- `systemctl stop gh-runner@1` removes the registration and the container (4c, by hand and by the script);
  the slot comes back with a new runner.
- A slot pointed at this public repo ends `failed` with exit code 78, is not restarted, and registers
  nothing (4d). The refusal came at the installation token request (`HTTP 422`, the App is not installed on
  this repo), not at the `private` check: that check is verified only by `scripts/test-slots.sh`.

Notes from Phase 3:
- GitHub does not let you download an App private key again. A bad key file means generating a new key in
  the App settings. `app-token.sh` refuses a key file that group or others can read (exit 78).
- A deliberate `systemctl stop gh-runner@N` left the unit `failed` (`docker run` exits 143 on SIGTERM and
  the unit did not list that as success). Cleanup still ran and the slot started again normally; it only
  looked alarming in `systemctl status` and in `scripts/check-phase3.sh`. The unit now has
  `SuccessExitStatus=143`; `scripts/accept-phase3.sh 4c` checks the result (inactive, `Result=success`).

Design notes (Phase 3):
- Exit codes of the slot scripts: 0 ok; 1 transient (network, 5xx, rate limit), after sleeping
  `FAILURE_BACKOFF_SEC` or Retry-After (max 5 min); 78 configuration or policy (not private, App cannot
  reach the repo, bad credentials, unpinned image), which stops the slot.
- Tokens and JIT configs stay in shell variables and 0600 files under `/run/gh-runners`. `curl` gets the
  Authorization header on stdin, never on argv. While a slot waits for a job, the JIT config is part of
  the container configuration (`--env-file`), so `docker inspect` of a slot container shows it to
  root and the docker group: never paste that output.
- `slot-cleanup.sh` runs after every exit (ExecStopPost), not only on stop; the 404 on the delete is
  normal for an ephemeral runner that already removed itself.
- Start limit: `RestartSec=10`, 30 starts per 600 s. Each job is a restart, so the burst has to stay
  above what the shortest jobs produce (about 24 cycles per 10 minutes at the fastest).
- Slot count comes from `SLOT_COUNT` in `runners.env`; `install.sh` enables `1..N`, starts slots
  that are not running (never restarts one: that would kill its job) and disables slots above N.
- The `private` check in `repo-guard.sh` is covered by `scripts/test-slots.sh`; on the host the App is not
  installed on the public repo, so a slot pointed at it is refused one step earlier, at the token request.

**Phase 4 – Mirror and housekeeping.** Official `registry` image, pinned, with
`REGISTRY_PROXY_REMOTEURL=https://registry-1.docker.io`, data on a named volume, published on
`172.31.0.1:5000`. Weekly prune timer for the outer daemon (keep the pinned runner image).
Acceptance: second pull of a Docker Hub image inside a job is served by the mirror.

Status: scripts, units, `install.sh` step, `scripts/check-phase4.sh` and `docs/mirror.md` are written and
tested with stubs; the acceptance runs on the real host (`docs/mirror.md`). The image is `registry` 3.1.3,
pinned by digest in `MIRROR_IMAGE` (approved 2026-12-15; its image was pushed 2026-12-04, so it is 14 days
old on 2026-12-18: deploy from then on). 3.1.3 and 3.1.4 fix pull-through cache security issues that 3.1.2 lacks; move to 3.1.4 or
later once it is 14 days old.

Design notes (Phase 4):
- `MIRROR_IMAGE` lives in `runners.env`, not in code: `runners-mirror.sh` refuses (exit 78, no restart) an
  image that is not pinned by digest or a `MIRROR_ADDR` on all interfaces. `install.sh` starts the mirror
  only when it is set and pinned, and restarts it when the unit or the image changed (that only
  interrupts the cache; the inner daemons fall back to Docker Hub, which is Docker's documented behaviour
  and is not yet tested here).
- The prune script removes images one by one with `docker image rm` and never forces: `docker image prune
  -a` would remove the runner image in the ten seconds between two jobs of a slot. Volumes: only
  `docker volume prune` without `--all`, so the mirror's named volume is never touched.
- Measured on the host (2026-12-20): no volume leak. After `accept-phase6.sh timeout` (the idle watchdog stopped
  three containers) `docker volume ls -f dangling=true` listed nothing, and `docker system df` showed only the
  two named volumes (mirror and proxy cache), both active: `docker run --rm` removes the anonymous
  `/var/lib/docker` volume with the container. `slot-cleanup.sh` keeps `docker rm -f` without `-v`; the prune
  timer would collect a volume left by a daemon crash.

**Phase 5 – Smoke test.** The human creates a **private** repo from `examples/runner-smoke/`,
installs the App on it, and assigns all slots to it.
Acceptance: with 3 slots, 3 jobs run, 3 queue, 6 distinct hostnames, `docker run` works in every job.

**Status: complete** (2026-12-15). The private smoke repository exists (created from the template), the App is
installed on it and all three slots are assigned to it, since Phase 3. The acceptance is what scenario 4b of
`scripts/accept-phase3.sh` measures, and it passed twice on the real host (the smoke workflow, 6 matrix jobs):
three jobs started in the same second on the three slots, the other three queued and started about 26 s
later as the slots re-registered, 6 distinct runner names and 6 distinct container host names in each run, and
every job succeeded, including its `docker run --rm hello-world` step. These runs were made before the mirror
was enabled: once Phase 4 is accepted, run `sudo scripts/accept-phase3.sh 4b` again to confirm nothing changed
with the mirror in the path.

**Phase 6 – Demand-based assignment (optional; design approved and all 4 steps done, accepted on the host 2026-12-19).** Full design:
[`docs/design/dynamic-assignment.md`](docs/design/dynamic-assignment.md). Summary: a central
`runners-dispatcher.service` polls the eligible repositories (`RUNNER_REPOS` ∩ App installation ∩
private) every 15 s with conditional requests, scanning both queued and in-progress runs for queued
jobs whose labels match, and writes a demand snapshot. Slots with `ASSIGNMENT=dynamic` claim the repo
with the oldest unmet job under a lock, then take the existing path (token, `repo-guard.sh`, JIT,
`docker run`); idle dynamic slots hold no container. A runner not busy after
`RUNNER_IDLE_TIMEOUT_SEC` is stopped. Needs the App permission Actions: read. Static slots are
unchanged (mixed mode). The private guard still runs per registration.
Step 1 is written (probe script and workflow, `Actions: read` in `docs/github-app-setup.md`, ETag/304 support in
`common.sh`, `TOKEN_PERMISSIONS` in `app-token.sh`); the probe runs against a real queued workload are the
human's (`docs/design/dynamic-assignment.md`, "Verification before implementation").
Step 2 (dispatcher, unit, tests) is written: `slots/lib/dispatcher.sh` writes the demand snapshot; `slots/lib/assign.sh` (claim under flock), `slots/lib/idle-watchdog.sh` and the `ASSIGNMENT=dynamic` mode of `slot-run.sh` (step 3) read it; `install.sh` and the config example do not know the new settings and the unit is not enabled yet (step 4).
Step 3 (slot claim, dynamic mode, idle watchdog) is written and unit-tested with stubs; static slots behave as before.
Step 4 (`install.sh`, config examples, `scripts/check-phase6.sh`, `scripts/accept-phase6.sh`, `docs/slots.md` section 6) is written; accepted on the host (2026-12-19): `check-phase6.sh` 35 of 35, `accept-phase6.sh` `idle`, `claim`, `timeout`, `stale` 23 of 23 (two dynamic slots and one static slot, three repositories in `RUNNER_REPOS`). Six of six smoke jobs ran on dynamic runners, a claim followed the dispatch after 26 s, the idle watchdog stopped runners that took no job, a stopped dispatcher stopped claims and they resumed 8 s after it started. Findings: a fresh JIT runner is first listed as offline (the idle window of `RUNNER_IDLE_TIMEOUT_SEC` + 60 s is needed), and a token limited to `administration:read,metadata:read` works for the watchdog. Any-repository mode (`RUNNER_REPOS=*`, opt-in, 2026-12-19) ran on the host: `check-phase6.sh` 34 of 34 with three dynamic slots, four private repositories served, one of them never listed; `accept-phase6.sh` `idle`, `claim`, `timeout` and `stale` passed 23 of 23 in that mode (six jobs on six distinct runners, three at once, 68 s); `split` passed 16 of 16 (the older demand served first, 12 jobs on 12 distinct runners, at most three at once, 144 s). Not measured on the host: a listed repository turned public, a latency comparison with static slots. Slots 1 and 2 stay dynamic on the host. The decisions table was updated on the human's approval (2026-12-19).

**Phase 7 – Caching proxy (complete, 2026-12-16).** Full design:
[`docs/design/caching-proxy.md`](docs/design/caching-proxy.md); this section is the summary, the
design doc has the detail. Squid caches immutable public artifacts (tool binaries, runtimes,
package tarballs) to cut download volume. Jobs never write to the cache; only upstream responses from
allowlisted public hosts are stored, keyed by URL.

Traffic model:
- *Intercept + cache:* hosts in `proxy/allowlist/hosts.txt`, TLS decrypted with the local CA, GET/HEAD cached.
- *Plain-HTTP cache:* apt mirrors in `proxy/allowlist/http-hosts.txt` (baked into the proxy image), GET/HEAD cached over port 80.
- *Tunnel:* every other host, `CONNECT` spliced and never decrypted, not cached.
- *Bypass:* GitHub control plane, Actions storage, ghcr.io via `NO_PROXY`, direct.
- Containers started inside jobs (`docker run`, `docker build`) get no proxy settings and go direct.

Components:
- **Proxy image** `ghcr.io/<owner>/runner-proxy` (public), built, attested and published like the runner
  image by the image workflow (same publish-only triggers and permissions as above), pinned by tag and
  digest in `PROXY_IMAGE`. `ubuntu:26.04` by digest, `squid-openssl`, runs as Squid's `proxy` user.
  `entrypoint.sh` renders the template into `/run/squid/squid.conf`, creates the cache
  dir when empty, then `exec squid -N`. The StoreID helper answers `OK store-id=<scheme+host+path
  without query>` only for the exact GitHub release-asset path patterns on
  `release-assets.githubusercontent.com` and `objects.githubusercontent.com`, `ERR` otherwise. Leaf
  certificates for the intercepted hosts come from `sslcrtd-leaf` (set as `sslcrtd_program`), not from
  Squid's `security_file_certgen`: its leaves lack an Authority Key Identifier, which OpenSSL strict
  mode (Python 3.13+ default) rejects. See design amendment 12.
- **Allowlist:** exact hostnames, no wildcards. `install.sh` copies it to
  `/etc/gh-runners/proxy/hosts.txt` unless a local file exists. Any change needs a CA reissue.
- **CA** in `/etc/gh-runners/proxy-ca/` (`active` mounted into the proxy, `trust/` mounted read-only
  into runner containers), made by `proxy/ca-rotate.sh` (installed as `runners-proxy-ca.sh`): RSA 3072,
  90 days, `CA:TRUE,pathlen:0`, `keyCertSign,cRLSign`, `nameConstraints` permitting exactly the
  allowlist. Each issued CA is a generation `gen/<id>/` (`ca.key`, `ca.pem`, `hosts.txt`, `meta`; `<id>` =
  12 hex of the certificate fingerprint); `active` and `staged` are symlinks to a generation, swapped
  atomically. `hosts.txt` in a generation is the normalised allowlist the CA was issued for, and **the
  proxy mounts that snapshot, not `/etc/gh-runners/proxy/hosts.txt`**, so it can never intercept a host
  its CA does not permit while an allowlist edit waits for its rotation. Staged rotation: stage (new
  cert into `trust/`), activate at least 24 h later (stop the proxy, repoint
  `active`, start the proxy), clean up on the next run (old cert out of `trust/`, old key deleted).
  An activation that cannot stop the proxy changes nothing and is
  retried. With no active CA, or an expired one, nothing needs the old trust: it activates at once.
  `runners-proxy-ca.timer` runs daily (`runners-proxy-ca.sh auto`, one step per run) and starts a
  rotation when the active CA expires in under 30 days or the normalised allowlist (comments and order
  ignored) differs from the one recorded at issue. `install.sh` issues the first CA and enables the
  timer only once `PROXY_IMAGE` is pinned (no key on hosts that do not use the proxy) and never
  advances a rotation itself. The CA is never installed in `gh-runners` itself, other distros, Windows
  or any image.
- **`runners-proxy.service`** (runs `host/runners-proxy.sh`, installed as `runners-proxy.sh`): `docker run` on the runner daemon with `--user 13:13 --read-only
  --cap-drop ALL --security-opt no-new-privileges --memory 1g --pids-limit 256`, a tmpfs on
  `/run/squid`, the volume `squid-cache`, the active CA and its allowlist snapshot
  (`active/hosts.txt`) read-only (`proxy` is
  UID 13 in the image, which asserts it at build time), published on
  `172.31.0.1:3128`. No Docker socket, no other mounts. `Restart=always`.
- **Slot wiring (`slots/lib/proxy.sh`, called by `slot-run.sh`):** *proxied mode* when `PROXY_ENABLED=true`, the runner image carries
  the label `gh-runners.proxy-trust=1`, and a TCP connect to `PROXY_ADDR` works **from inside the
  `runners` namespace** (`nsenter --net=/run/netns/runners`; `slot-run.sh` runs in the shared
  namespace, which cannot reach `172.31.0.1`): mount `trust/` read-only at `/run/proxy-trust`, set `HTTP(S)_PROXY` (upper
  and lower case), `NO_PROXY`, and CA bundle variables (`SSL_CERT_FILE`, `REQUESTS_CA_BUNDLE`,
  `PIP_CERT`, `CARGO_HTTP_CAINFO`, `NODE_EXTRA_CA_CERTS`). Java ignores `HTTPS_PROXY`, so Maven and
  Gradle go direct and need no CA (documented in `docs/proxy.md`). *Degraded mode* otherwise: none of
  that, a journal warning, the job runs uncached. The runner image entrypoint installs the mounted
  trust certificates (`update-ca-certificates`) before starting `dockerd` and the runner, starts the
  inner `dockerd` **without** the proxy variables (`env -u`), and adds no proxy settings to the Docker
  client config.
- **Config** (`config/runners.env.example`): `PROXY_ENABLED` (example value `false`: switch it on only
  after the proxy runs and `RUNNER_IMAGE` has the trust handling), `PROXY_ADDR` (`172.31.0.1:3128`),
  `PROXY_IMAGE` (tag and digest), `PROXY_CACHE_MB` (40000), `PROXY_NO_PROXY`.
- **First CA issue:** with no active CA there is nothing to wait for, so the first run stages and
  activates in one go; the 24 h gap applies to every later rotation.
- **Squid cache rules:** besides the allowlist, `cache deny` for requests with an `Authorization`
  header (see the decisions table).
- **Observability:** `proxy/proxy-stats.sh` summarises the access log from the journal for a time
  window: requests, hit ratio (`TCP_HIT`, `TCP_MEM_HIT`, `TCP_REFRESH_UNMODIFIED` vs `TCP_MISS`) and
  bytes per host (host names only, never paths or query strings).
- **CI:** `lint.yml` also covers `proxy/` (shellcheck, hadolint, StoreID helper tests; done).
  `proxy-image-check.yml` builds the image and runs `entrypoint.sh check` (`squid -k parse` on the
  rendered template) with a throwaway CA generated by `openssl` in the job; it also confirms that
  `cache_dir aufs` is supported by the Ubuntu build (fallback: `ufs`).
- **Acceptance scripts:** every step ships `scripts/check-phase7.sh <part>` (read-only, PASS/FAIL with
  evidence) and, where state changes, `scripts/accept-phase7.sh <scenario>`; reports go to `/tmp`, hold
  no tokens or key material, and never print `docker inspect` output of slot containers.

Security requirements: the proxy is part of the trusted core, so a compromise must stay contained.
Container hardening as above; clients restricted to `172.31.0.0/24`; ports 80 and 443 only, `CONNECT`
only to 443; cache manager from localhost only; upstream certificate verification never relaxed;
reachable only inside the `runners` namespace (never from the shared WSL namespace or the LAN); image
rebuilt weekly and pinned by digest; watch Squid advisories. The cache is disposable (`docker volume
rm squid-cache` plus a CA rotation). The proxy is not an egress control: jobs can still go direct.

Acceptance (human, on the real host):
1. In a runner container, `curl -sv https://nodejs.org/dist/index.json -o /dev/null` shows the local CA
   as issuer; `curl -sv https://example.com -o /dev/null` shows the real issuer (tunnelled).
2. `curl -sI https://api.github.com` from a runner container does not appear in the proxy log.
3. `openssl x509 -in /etc/gh-runners/proxy-ca/active/ca.pem -noout -ext nameConstraints` lists exactly
   the allowlist; a test leaf for `github.com` signed by the CA fails `openssl verify` with a
   name-constraint violation.
4. Running the same workflow twice: the second run shows hits for artifact downloads in
   `proxy-stats.sh`, and the bytes entering the `runners` namespace from the internet drop accordingly
   (the job itself receives the same bytes from a hit or a miss).
5. `MISE_LOG_HTTP=1 mise install` works through the proxy; Node, pip, cargo and mise's own JDK
   downloads from allowlisted hosts succeed with the local CA (Maven and Gradle do not use the proxy).
6. Stopping `runners-proxy`: the next jobs start in degraded mode, succeed, and log a warning.
7. `docker inspect runners-proxy` shows a non-root user, read-only root filesystem, `CapDrop: ALL`;
   `ca.key` is `0640` root:`<proxy UID>`.
8. From the shared WSL namespace, `172.31.0.1:3128` is unreachable.
9. Staged rotation dry run: stage, then activate while a long job runs; the job is unaffected.

Not pursued: a shared read-only mise tool store (see the decisions table). Jobs should still pass
`GITHUB_TOKEN` to mise steps, because mise's GitHub API lookups bypass the proxy and are rate-limited
per IP when unauthenticated. Advice for the private target repos (`docs/proxy.md`, not code): commit
lockfiles with hashes (`mise.lock`, npm integrity, `pip --require-hashes`, Gradle dependency
verification) so a poisoned cache entry fails verification.

Status: steps 0 and 1 are done (2026-12-16): PR 23 merged, `proxy-image-check` and `proxy-image-build`
ran on GitHub, the image `ghcr.io/<owner>/runner-proxy:2026.12.16` is public and attested, and
`check-phase7.sh image` passed on the real host (11 of 11; the attestation was verified in the dev
distro, `gh` is not installed in `gh-runners`). Step 2 (CA tooling) is done: merged, deployed, and
`check-phase7.sh ca` passed 28 of 28 on the host (2026-12-16; CA issued, daily timer enabled). Step 3
(`runners-proxy.service`) is done: merged (PR 25) and running on the host, `check-phase7.sh service`
passed 39 of 41 (2026-12-16); the two failures were a bug in the check (a bind mount has no volume name,
which shifted the awk columns), fixed afterwards. Its local rehearsal found that the step 1 image did
not work with the name-constrained CA: Squid mimicked the origin certificate and copied its alternative
names. Fixed in `proxy/squid.conf.template` (bump at step 1) and covered by the smoke test, which now
verifies a leaf for every allowlisted host; the re-pinned image (digest `…2d1a`) passes on the host: all 8
allowlisted hosts verify, other hosts are tunnelled, a second request is a cache hit, requests with
`Authorization` are never cached, and the proxy is unreachable from the shared namespace. A rehearsal of
step 4 then showed that Python 3.13+ rejects Squid's leaf certificates (no Authority Key Identifier):
fixed by our own certificate helper `proxy/sslcrtd-leaf.sh` (design amendment 12), which needs yet
another new proxy image and a re-pin of `PROXY_IMAGE` (done on the host, 2026-12-16: `check-phase7.sh
service` 41 of 41, with strict verification required for all 8 decrypted hosts). It also requires
strict verification. Step 4 (slot wiring, runner image trust handling) is done: merged (PR 28), the runner
image was re-pinned on the host, `check-phase7.sh slots` passed 10 of 10 and `accept-phase7.sh proxied` and
`degraded` 14 of 14 each (2026-12-16); `PROXY_ENABLED=true` has been on since, so real jobs use the proxy. Plan, one
reviewable step each, with its check script: (0) docs and design fixes, done; (1) proxy image CI and
publishing, plus the `Authorization` cache rule, done; (2) CA tooling and its timer, done; (3)
`runners-proxy.service`, `install.sh` and config, done; (4) slot wiring (`slots/lib/proxy.sh`), runner
image entrypoint and label, done; (5) `proxy-stats.sh`, `check-phase7.sh stats`, the scenarios `cache`, `mise`
and `rotation`, `docs/proxy.md` and the README link: done (PR 29, design amendment 14). On the host (2026-12-16):
`cache` 8 of 8 (miss then hit, 28.7 MiB in then 0.2 MiB in, checksums match), `mise` 11 of 11 (mise, Node and a JDK
through the proxy with the local CA, Node's own TLS and npm included) and `rotation` 12 of 12 (a client that trusts
both CAs kept working through the switch, the old key was deleted). The first `stats` run found 5 of 6: the proxy
log cannot tell a probe from a job (every client appears as `172.31.0.1`), so the `service` check's own
`api.github.com` probe looked like a job bypassing `NO_PROXY`; the probe now uses `raw.githubusercontent.com`.
After the fix, `service` passed 41 of 41 and `stats "30 minutes ago"` 6 of 6, which completes Phase 7. In that
window the proxy answered 1260 requests; `deb.debian.org` was 1221 of them and 691 MiB, more than every cached host together.
Plain-HTTP apt caching (design amendment 15, PR 33) is done (2026-12-17): the new proxy image
(`runner-proxy:2026.12.17`) was published, attested (verified) and pinned on the host, `check-phase7.sh image` passed 14 of 14
and `service` 43 of 43, including a cached package from a listed apt mirror (miss, then hit) and no caching of plain HTTP
to other hosts. First real traffic (`proxy-stats.sh`, about 1 h after the rollout): `deb.debian.org` 955 requests, 79.0 % hits,
567.5 MiB of 723.1 MiB served from the cache; over all hosts 78.5 % of cacheable requests and 75.2 % of the bytes. The window
includes the acceptance check's own requests. The vestigial `squid-ssldb` volume was removed (design amendment 16, PR 35), deployed on the host with the new image
(2026-12-17): `check-phase7.sh image` 14 of 14, `service` 42 of 42 with exactly three mounts (the volume was deleted by hand),
and `rotation` 12 of 12 again, so a CA activation that only stops and starts the proxy keeps a running client working.
The first `service` run failed 41 of 42 on the `example.com` tunnelling probe: its CDN resets TLS handshakes from this
machine's egress address (with and without the proxy, also from the dev distro); the TLS probes now use `pypi.org` (PR 36).

## Conventions

- Bash: `#!/usr/bin/env bash`, `set -euo pipefail`, `shellcheck`-clean, idempotent.
- Systemd units must pass `systemd-analyze verify`. Workflows must pass `actionlint`.
  Dockerfile must pass `hadolint`.
- Pin every external version (apt repo packages where practical, runner release, base images by tag
  **and** digest, actions by commit SHA). Choose releases at least 14 days old.
- All tunables come from `/etc/gh-runners/runners.env` and `/etc/gh-runners/slot-N.env`
  (templates in `config/`). systemd `EnvironmentFile` does not allow trailing comments.
- Logs go to the journal. Never print tokens, JIT configs or key material.

## Boundaries for Claude Code

- Do **not** run `sudo` or anything that changes the host. Write the code and the exact commands;
  the human runs them inside `gh-runners`.
- Do **not** read, create or print private keys or tokens. The App key lives only at
  `/etc/gh-runners/app.pem` (root, `0600`) in the `gh-runners` distro.
- Do **not** commit anything from `CLAUDE.local.md` or real config values.
- Do **not** touch Windows-side configuration or other WSL distros. No PowerShell.
- Ask before `git push`, before adding a new external dependency, and before changing any
  decision in the table above.

## API reference (repository scope)

- Installation token: sign a JWT (RS256, `iat` = now − 60 s, `exp` ≤ now + 10 min, `iss` = App ID or
  Client ID), then `POST /app/installations/{installation_id}/access_tokens`. Optionally narrow the
  token with `repositories: [<slot repo>]`.
- Private check: `GET /repos/{owner}/{repo}` → `private` must be `true`.
- JIT config: `POST /repos/{owner}/{repo}/actions/runners/generate-jitconfig`
  with `name`, `runner_group_id: 1` (Default group), `labels`, `work_folder`.
  Response: `runner.id`, `encoded_jit_config`.
- Remove runner: `DELETE /repos/{owner}/{repo}/actions/runners/{runner_id}`.
- App permissions: repository **Administration: read & write** only (Metadata read is implicit).
  It also covers repository settings, so the key is a high-value secret.
- GitHub removes offline ephemeral runners automatically after one day; cleanup on stop just keeps
  the list tidy.

<!-- vibe-env:begin -->
## Environment (vibe-env)

- Disposable Debian on WSL2 (created by vibe-env). Windows is not reachable from here.
- Repos live under `~/projects`. This project is `~/projects/gh-wsl-runners`.
- You have no root. Do not use `sudo` or `apt`. Install tools and runtimes with
  mise: add them to `.mise.toml`, then run `mise install`.
- `git` and `gh` are logged in. Never print or read credentials.
- If Docker was set up it is rootless (`docker context use rootless`).

## Working rules (vibe-env)

- Work in small steps and commit often with clear messages.
- Delete branches after merging, on GitHub and locally: `gh pr merge --delete-branch`,
  then `git switch main && git pull --prune && git branch -d <branch>`.
- Anything not pushed is lost when the environment is destroyed. Push before
  you finish: `git push`.
- Keep this file up to date with build, test and run commands.
<!-- vibe-env:end -->

## Commands (dev distro)

- `mise install` installs the lint tools pinned in `.mise.toml`.
- `scripts/lint.sh [all|shell|json|units|actions|docker|test]` runs the checks CI runs (shellcheck, `jq`, hadolint, the slot script tests,
  `systemd-analyze verify` on a staged root, actionlint, and a check that no workflow in this repo
  targets self-hosted runners). Keep it green before every commit.
- Versions in `scripts/install-lint-tools.sh` (CI) and `.mise.toml` (local) must stay in step.
- Create and deploy the runner distro (human, Windows `cmd.exe`): `gh-runners.cmd setup <repo-url> --env <runners.env> --key <app.pem>` (no shell in the distro needed; rerun to update; `--no-deploy`, `--no-password`). `*.cmd` files must stay CRLF (`.gitattributes`); `host/bootstrap-distro.sh` is the Linux side.
- Deploy (human, inside `gh-runners`): `git pull && sudo ./install.sh`. Docker Engine is pinned in
  `install.sh` and held with `apt-mark hold`; change the pins there to upgrade.
- Phase 3 (human, inside `gh-runners`): fill `/etc/gh-runners/runners.env`, `git pull && sudo ./install.sh`, then `sudo scripts/check-phase3.sh`; scenarios in `docs/slots.md`.
- Phase 4 (human, inside `gh-runners`): add `MIRROR_IMAGE` to `runners.env` (`config/runners.env.example`), `git pull && sudo ./install.sh`, then `sudo scripts/check-phase4.sh`; acceptance job in `docs/mirror.md`.
- Phase 6 (human, inside `gh-runners`, optional): set `RUNNER_REPOS` in `runners.env` and `ASSIGNMENT=dynamic` in the `slot-N.env` of the slots to make dynamic, `git pull && sudo ./install.sh`, restart those slots while idle, then `sudo scripts/check-phase6.sh` and `sudo scripts/accept-phase6.sh [idle|claim|timeout|stale|split]`; details in `docs/slots.md` section 6. `RUNNER_REPOS=*` serves every private repository the App is installed on (opt-in).
- Phase 7 (human, inside `gh-runners`): per step, `git pull && sudo ./install.sh` where the step installs
  something, then `sudo scripts/check-phase7.sh <part>` (read-only) and, for state-changing checks,
  `sudo scripts/accept-phase7.sh <scenario>`. Step 1: `sudo scripts/check-phase7.sh image <PROXY_IMAGE>`.
  Step 2 (set `PROXY_IMAGE` in `runners.env` first, `install.sh` then issues the first CA):
  `sudo scripts/check-phase7.sh ca`; rotation by hand: `sudo runners-proxy-ca.sh status|auto|stage|activate|cleanup`.
  Step 3 (`install.sh` starts `runners-proxy.service`): `sudo scripts/check-phase7.sh service`.
  Step 4 (new runner image pinned in `RUNNER_IMAGE`, `install.sh`): `sudo scripts/check-phase7.sh slots`, then with
  `PROXY_ENABLED=true` `sudo scripts/accept-phase7.sh proxied` and `sudo scripts/accept-phase7.sh degraded`.
  Step 5: `sudo scripts/check-phase7.sh stats` (after jobs ran through the proxy; `sudo proxy/proxy-stats.sh` for the
  report), `sudo scripts/accept-phase7.sh cache`, `mise` (several minutes) and `rotation`; details in `docs/proxy.md`.
  Local runner image test: `docker build -t runner-test:dev image && scripts/smoke-image.sh runner-test:dev`.
  Local proxy image test in the dev distro (rootless Docker): `docker build -t runner-proxy:dev proxy &&
  scripts/smoke-proxy-image.sh runner-proxy:dev` (needs internet; not part of `scripts/lint.sh`).
- Phase 1 acceptance (human, inside `gh-runners`, after `install.sh`): `sudo scripts/check-phase1.sh`.
  Read-only; prints PASS/FAIL with evidence plus diagnostics, saves the report under `/tmp` and
  prints its path. Paste the output back. The other-distro isolation check stays manual.
