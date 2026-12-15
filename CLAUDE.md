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
  Docker state. Only the registry mirror and a read-only tool cache survive between jobs.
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

### Repository assignment

A repo-level runner only takes jobs from the repository it registered to.

- **Now (Phase 3): static assignment.** `GITHUB_REPO` in `/etc/gh-runners/runners.env` is the
  default for all slots; `/etc/gh-runners/slot-N.env` overrides it for slot N.
- **Later, only if needed (Phase 6): demand-based assignment.** See Phase 6.

### Decisions already made (ask before revisiting)

| Decision | Reason |
|---|---|
| Public code/image repo, private target repos | Free hosted builds, no pull credential on the host; runners still serve private repos only. |
| Image pinned by digest on the host | A compromised build in the public repo cannot silently change what runners execute. |
| Repository-level runners, static slot-to-repo assignment | Personal accounts have no org-level runners or runner groups. |
| Private-repo guard in code | Runner groups normally block public repos; without them, the scripts enforce it. |
| GitHub App, installed on selected private repos only | Short-lived tokens, scoped to chosen repos. |
| Fixed systemd slots, no autoscaler | Memory caps parallelism anyway. Avoids a third-party autoscaler holding credentials and the scale set API still in public preview. Uses only the GA JIT REST API. |
| No Kubernetes / k3s | Overhead without benefit on a single node. |
| Docker Engine, not Podman | Workflows rely on Docker: `container:`, `services:`, `docker build`, Docker container actions. |
| DinD inside each runner container, not the host socket | Parallel jobs must not share daemon state. One `--memory` limit covers runner and its `dockerd`. |
| Dedicated network namespace for the runner `dockerd` | Two `dockerd` instances in the shared WSL namespace fight over `docker0` and Docker's iptables chains. |
| Default WSL NAT networking (not mirrored) | Does not change behaviour for other distros; keeps listeners off the LAN. |

### Resource budget (example for a 32 GB host)

`.wslconfig`: `memory=22GB`, `processors=14`, `swap=8GB`. Per slot: `--cpus 4 --memory 5g`.
3 slots = 15 GB; platform (kernel, dockerd, mirror) ~3 GB; remainder covers other distros.
Slot count and limits come from config, not code.

## Repository map

| Path | Status | Purpose |
|---|---|---|
| `host/runners-netns.sh` | drafted, reviewed | Idempotent netns + veth + NAT setup |
| `host/systemd/runners-netns.service` | drafted, reviewed | Oneshot unit running the script |
| `host/systemd/docker.service.d/netns.conf` | drafted, reviewed | Moves `dockerd` into the namespace |
| `host/docker/daemon.json` | drafted, reviewed | Runner daemon config (bip, pools, logs) |
| `image/docker-daemon.json` | drafted, reviewed | Inner DinD daemon config (mirror) |
| `slots/systemd/gh-runner@.service` | done: passes `systemd-analyze verify`, ran 3 slots on the host (2026-12-15) | Slot template unit with per-slot override file |
| `config/runners.env.example` | drafted | Shared settings; real file at `/etc/gh-runners/runners.env` |
| `config/slot.env.example` | drafted | Per-slot override; real files at `/etc/gh-runners/slot-N.env` |
| `examples/runner-smoke/` | drafted | Template for the **private** smoke-test repo |
| `docs/*.md` | drafted | Windows-side setup, GitHub App setup, repo settings |
| `slots/lib/app-token.sh` | done: unit-tested with stubs, ran on the host (2026-12-15) | GitHub App JWT → installation token |
| `slots/lib/repo-guard.sh` | done: unit-tested with stubs; ran on the host, but its `private` check only in the unit tests (see Phase 3 status) | Fail unless the slot's repo is private and the App can access it |
| `slots/lib/jitconfig.sh` | done: unit-tested with stubs, ran on the host (2026-12-15) | Token → repo-level JIT config |
| `slots/lib/slot-run.sh` | done: unit-tested with stubs, ran on the host (2026-12-15) | Guard, get JIT, `exec docker run` |
| `slots/lib/slot-cleanup.sh` | done: unit-tested with stubs, ran on the host (2026-12-15) | Delete the slot's runner registration on stop |
| `slots/lib/common.sh` | drafted, unit-tested | Shared helpers: API calls (Authorization on stdin, no redirects), exit-code classes (0 / 1 transient / 78 config), backoff |
| `scripts/test-slots.sh` | drafted | Tests of `slots/lib/*.sh` with stub `curl` and `docker` (part of `scripts/lint.sh`, runs in CI) |
| `image/Dockerfile`, `image/entrypoint.sh` | done: published, attested, tested on the real host and end to end with a JIT config (2026-12-15) | Ubuntu 26.04 runner image with DinD |
| `host/runners-mirror.sh`, `host/systemd/runners-mirror.service` | drafted, tests with stubs, not yet run on the host | Pull-through cache container (refuses an image not pinned by digest, exit 78) |
| `host/runners-prune.sh`, `host/systemd/runners-prune.{service,timer}` | drafted, tests with stubs, not yet run on the host | Weekly outer-daemon pruning: keeps the pinned runner and mirror images, never the mirror volume |
| `scripts/test-host.sh` | drafted | Tests of the mirror and prune scripts and `configure_mirror` (stub `docker`, `systemctl`; part of `scripts/lint.sh`) |
| `scripts/check-phase4.sh`, `docs/mirror.md` | drafted | Host-side mirror and prune report, and the setup, acceptance and operations steps |
| `install.sh` | Phases 1, 3 and 4 (netns, Docker, slot scripts and unit, enables slots 1..`SLOT_COUNT`, mirror and prune timer) | Idempotent deploy into `gh-runners` |
| `.github/workflows/lint.yml` | drafted | shellcheck, actionlint, JSON, unit and policy checks on hosted runners (hadolint included) |
| `scripts/lint.sh`, `scripts/install-lint-tools.sh` | drafted | Lint entry point (local and CI) and pinned, checksum-verified CI tool installer |
| `gh-runners.cmd`, `host/bootstrap-distro.sh` | drafted, untested on Windows (the bash side is unit-tested in `scripts/test-host.sh`) | Full setup from `cmd.exe` with no shell in the distro: creates the `gh-runners` distro with `wsl.exe`, provisions it (wsl.conf, full package upgrade, unattended security updates with Docker blacklisted and held, admin user, git, clone), waits for systemd, installs `runners.env` and the App key from Windows files (BOM/CRLF stripped, validated, never echoed), runs `install.sh` and the check scripts |
| `scripts/accept-phase3.sh` | done: ran 4b-4d on the host (2026-12-15) | Automates acceptance scenarios 4b-4d on the host and writes a masked report (see `docs/slots.md`) |
| `scripts/check-phase3.sh`, `docs/slots.md` | drafted | Host-side slot state report (installed files, config shape, units, containers, registered runners) and the setup, acceptance and operations steps |
| `scripts/check-phase1.sh` | drafted | Host-side Phase 1 acceptance checks and diagnostics report (run as root in `gh-runners`) |
| `.github/workflows/image-check.yml` | drafted | Build-only PR check of the image plus a privileged dind smoke test (read-only, no push) |
| `.github/workflows/runner-image-build.yml` | done, ran from main | Weekly + on-change image build, push, smoke test of the pushed digest, provenance attestation, digest in the job summary |
| `scripts/smoke-image.sh` | drafted | Image smoke test shared by `image-check.yml` and the publishing workflow |
| `scripts/test-image-jit.sh`, `docs/runner-image.md` | drafted | Manual image tests: inner dockerd smoke test and an end-to-end run with a JIT config from your own `gh` login |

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
- Suspected, not measured: `slot-cleanup.sh` runs `docker rm -f` without `-v`, so a slot killed on timeout
  may leave its anonymous volume behind. The prune timer collects such volumes; measure on the host
  (`docker system df`, `docker volume ls`) before changing the script.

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

**Phase 6 – Demand-based assignment (optional, ask first).** Shared pool across `RUNNER_REPOS`:
an idle slot polls queued jobs (`GET /repos/{owner}/{repo}/actions/runs?status=queued`, then the
run's jobs filtered to `status=queued` and matching labels), registers a JIT runner on the repo
with the oldest matching job, and deregisters it if no job is taken within a timeout. Poll about
every 15 s per slot with conditional requests (ETag). The private guard still runs per registration.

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
- Phase 1 acceptance (human, inside `gh-runners`, after `install.sh`): `sudo scripts/check-phase1.sh`.
  Read-only; prints PASS/FAIL with evidence plus diagnostics, saves the report under `/tmp` and
  prints its path. Paste the output back. The other-distro isolation check stays manual.
