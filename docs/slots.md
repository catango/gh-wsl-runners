# Runner slots: setup, acceptance and operations

Human steps, run inside the `gh-runners` distro unless stated. Paste the output of
`sudo scripts/check-phase3.sh` back after each step. Never paste the App key, a token, a JIT config
or the output of `docker inspect` of a slot container: while a slot waits for a job, its container
configuration holds the JIT config (`docker inspect` shows it to root and to the docker group).

## 1. Prerequisites

- The GitHub App exists, is installed only on your **private** repositories and its key is at
  `/etc/gh-runners/app.pem` (`docs/github-app-setup.md`). Do not install it on the public
  `gh-wsl-runners` repository.
- The runner image is published (`docs/runner-image.md`). You need its pin: the `RUNNER_IMAGE=` line
  from the job summary of the publishing workflow (`...:YYYY.MM.DD@sha256:<digest>`).
- A private smoke-test repository created from `examples/runner-smoke/`, with the App installed.

## 2. Configure

With `gh-runners.cmd setup --env FILE --key FILE` (`docs/windows-host-setup.md`) the Windows-side
files are installed for you and this section and section 3 run automatically; the commands below are
the manual route.

```bash
sudo install -d -m 0700 /etc/gh-runners
sudo install -o root -g root -m 0600 config/runners.env.example /etc/gh-runners/runners.env
sudo nano /etc/gh-runners/runners.env
```

Set `GITHUB_OWNER`, `GITHUB_REPO` (the private repository, name only), `GITHUB_APP_ID`,
`GITHUB_APP_INSTALLATION_ID`, `RUNNER_IMAGE` (the pin, with the digest) and `SLOT_COUNT`. The other
defaults fit the 32 GB budget in `CLAUDE.md`. Comments only on their own lines, no trailing
comments.

A slot can serve a different private repository: `/etc/gh-runners/slot-N.env` (root, `0600`) with
`GITHUB_REPO=<name>`. It overrides `runners.env` for slot N.

## 3. Deploy

```bash
git pull && sudo ./install.sh
```

`install.sh` installs the scripts and the unit, then enables and starts slots `1..SLOT_COUNT` only
if `runners.env` is complete (it says what is missing otherwise). It never restarts a slot that is
running, because that would kill its job. Check the state:

```bash
sudo scripts/check-phase3.sh
```

It reports PASS/FAIL for the installed files, the configuration (names only), the slot units, the
containers (`--cpus`, `--memory`, privileged, volume on `/var/lib/docker`, pinned image) and the
runners registered on GitHub, and saves the report under `/tmp`. It waits up to about 48 s for the
container of each active slot, so it can be run right after `install.sh`.

## 4. Acceptance

**4a. One slot, end to end.** Set `SLOT_COUNT=1` in `runners.env`, run `sudo ./install.sh`, then
start the smoke test from any machine with `gh`:

```bash
gh workflow run runner-smoke-test --repo <owner>/runner-smoke
```

Watch it with `sudo journalctl -u gh-runner@1 -f -o cat`. Expected: one job runs and succeeds
(`docker run` works inside it), the container exits, the slot registers a new runner with a new
name (the epoch changes) and waits again. The other five jobs of the matrix stay queued.

**4b. All slots.** Set `SLOT_COUNT=3`, run `sudo ./install.sh`, start the smoke test again.
Expected: three jobs run at the same time on three different runner names and hostnames, three
stay queued, `sudo scripts/check-phase3.sh` passes, and everything finishes as slots free up.

**4c. Stopping a slot removes its registration.** List the registered runners, stop slot 1, list
again (`wsl-1-...` must be gone within a few seconds), then start it again:

```bash
gh api repos/<owner>/<runner-smoke>/actions/runners --jq '.runners[].name'
sudo systemctl stop gh-runner@1
gh api repos/<owner>/<runner-smoke>/actions/runners --jq '.runners[].name'
sudo systemctl start gh-runner@1
```

**4d. A public repository is refused.** Point slot 3 at this public repository, restart it and read
the journal:

```bash
echo 'GITHUB_REPO=gh-wsl-runners' | sudo tee /etc/gh-runners/slot-3.env >/dev/null
sudo chmod 600 /etc/gh-runners/slot-3.env
sudo systemctl restart gh-runner@3
sudo journalctl -u gh-runner@3 -n 20 -o cat
systemctl show gh-runner@3 -p ActiveState,Result,ExecMainStatus
```

Expected: the slot ends in `failed` with `ExecMainStatus=78`, it is not restarted, and no runner
appears for it. Because the App is not installed on this public repository, the refusal normally
comes one step earlier, from the installation token request ("HTTP 404/422"), not from the
`private` check; the `private` check itself is covered by `scripts/test-slots.sh`. Either way
nothing is registered. Clean up:

```bash
sudo rm /etc/gh-runners/slot-3.env
sudo systemctl reset-failed gh-runner@3
sudo systemctl start gh-runner@3
```

### Running 4b to 4d automatically

`scripts/accept-phase3.sh` does 4b, 4c and 4d in that order and records the evidence. It needs
`SLOT_COUNT=3` with all three slots on the smoke repository and your own `gh` login (it runs `gh`
as the user who called `sudo`):

```bash
sudo scripts/accept-phase3.sh          # or name scenarios: sudo scripts/accept-phase3.sh 4c
```

It starts one smoke workflow run, stops and starts slot 1, and during 4d points slot 3 at the
public repository (`PUBLIC_REPO`, default `gh-wsl-runners`) and puts it back, also on Ctrl-C. Run it
while no other jobs are queued; it refuses to start 4b and 4d otherwise. Paste `report.txt` from the
output directory it prints (host and owner are masked). `jobs.json` holds repository URLs: keep it
local. The script takes a few minutes: it waits for all slots to listen, for the run to finish and
for slot 3 to come back.

## 5. Operations

- **Change the count:** edit `SLOT_COUNT`, run `sudo ./install.sh`. Slots above the new count are
  disabled and stopped (a running job on them ends).
- **New image:** put the new pin into `RUNNER_IMAGE`. Each slot picks it up when it restarts after
  its current job. Restarting a slot yourself ends its job.
- **A slot stopped with exit code 78** needs a human: fix the cause (not private, App not installed
  on that repository, bad `GITHUB_REPO`, key problem), then
  `sudo systemctl reset-failed gh-runner@N && sudo systemctl start gh-runner@N`.
- **Logs:** `sudo journalctl -u gh-runner@N -o cat`. They never contain tokens or JIT configs.
- **Rate limits and outages** make a slot wait `FAILURE_BACKOFF_SEC` (or GitHub's `Retry-After`,
  at most 5 minutes) and try again.

## 6. Demand-based slots (Phase 6, optional)

A slot with `ASSIGNMENT=dynamic` has no fixed repository. It registers no runner and holds no
container until one of the repositories in `RUNNER_REPOS` has a queued job its labels can take; it
then serves the repository whose oldest job has waited longest, takes one job like any slot, and
goes back to waiting. Static slots are unchanged, so the two kinds can be mixed: keep a warm static
slot for a repository whose jobs must start at once (a dynamic slot needs one poll interval, 15 s,
plus about 25 s to register and start; a chain of short jobs pays that at every link). Design and
trade-offs: `docs/design/dynamic-assignment.md`.

**Prerequisites:** the App has the permission **Actions: read** and the installation owner accepted
it (`docs/github-app-setup.md`, "Adding Actions read"); the repositories are private and the App is
installed on them.

**Enable:**

1. In `/etc/gh-runners/runners.env` set `RUNNER_REPOS` (names under `GITHUB_OWNER`, comma separated;
   the App being installed on a repository never enables it by itself), or `RUNNER_REPOS=*` to serve
   **every private repository the App is installed on** (any-repository mode, see below). The other settings
   (`ASSIGN_POLL_SEC`, `ASSIGN_MAX_AGE_SEC`, `CLAIM_TTL_SEC`, `RUNNER_IDLE_TIMEOUT_SEC`) have defaults;
   see `config/runners.env.example`.
2. In `/etc/gh-runners/slot-N.env` (root, 0600) of each slot you want dynamic: `ASSIGNMENT=dynamic`.
   `GITHUB_REPO` is not needed and is ignored there.
3. `git pull && sudo ./install.sh` installs and starts `runners-dispatcher.service` (it only runs
   while `RUNNER_REPOS` is set and a slot is dynamic).
4. A slot reads its settings when it starts. Restart each slot you changed **while it is idle**
   (`sudo systemctl restart gh-runner@N`): a restart ends a running job.
5. `sudo scripts/check-phase6.sh` (read-only). It also tries the narrow token the idle watchdog uses
   (administration and metadata read) against GitHub: this is the first time that permission subset
   is exercised, so a failure there is worth a look before the scenarios.

**Any-repository mode (`RUNNER_REPOS=*`).** The dispatcher then serves every repository of the installation
under `GITHUB_OWNER` that is private; the App's repository selection (GitHub: Settings, Applications,
Configure) becomes the access list. Install the App on a new private repository and its jobs get a
runner without touching the host; the dispatcher notices it at its next eligibility check (hourly), or
restart `runners-dispatcher` to pick it up at once. A repository the App can reach that is public is
never served (named once in the journal), and `repo-guard.sh` still checks before every registration.
It only applies to dynamic slots: static slots keep their `GITHUB_REPO`. To keep a repository away, do
not install the App on it, or list the repositories explicitly. `*` cannot be mixed with names.
The repositories need the workflow labels (`RUNNER_LABELS`, for example `wsl-ubuntu-26.04`) like
before. With `*`, `accept-phase6.sh` needs `SMOKE_REPO` (and `SPLIT_REPO` for `split`).

**Acceptance:** `sudo scripts/accept-phase6.sh` runs `idle`, `claim`, `timeout` and `stale` in that
order (name scenarios to run fewer, or `split`, which is not in the default list). For the run, make every slot that could serve the smoke
repository dynamic; a static slot on it would take the jobs first, and the script refuses to start
then. It needs your own `gh` login, like `accept-phase3.sh`, starts and cancels smoke workflow runs
and stops and starts the dispatcher during `stale` and `split` (restored also on Ctrl-C). It reports the offline
window of a fresh runner as a note. Paste `report.txt`.

`split` checks demand in two repositories at once (oldest first). It needs a second repository in
`RUNNER_REPOS` (`SPLIT_REPO`, default: the first other entry) with no static slot on it and the smoke
workflow copied there from `examples/runner-smoke/` (on its default branch). The App must be installed on it and it must be private: the scenario first checks that the demand snapshot lists it, and stops there if not (a repository the App cannot see never gets a runner). It stops the dispatcher,
queues one smoke run in the second repository, waits `SPLIT_GAP` (30 s), queues one in the smoke
repository, starts the dispatcher, and then checks that the first claims went to the older demand, that
all jobs of both runs succeeded on distinct dynamic runners, that no more ran at once than there are
dynamic slots, and that at most (dynamic slots - 1) jobs of the older run started after the first job
of the newer one (the last jobs of the older run are already covered by claims). The dispatcher is
restored also on Ctrl-C.

**Operate:**

- `sudo journalctl -u runners-dispatcher -o cat`: one line per change of demand, what is not served
  (not installed for the App, not private) and rate-limit warnings.
- `cat /run/gh-runners/demand.json` (root): the snapshot, names and counts only. A dynamic slot
  distrusts it after `ASSIGN_MAX_AGE_SEC` and then waits with a warning: a stopped dispatcher stops
  dynamic slots from taking work, never running jobs or static slots.
- Dynamic slots idle while a job is queued: look at the age of the snapshot (`now - generated_at`) and at
  the dispatcher journal. `polling <repo> was refused (HTTP 4xx)` drops that repository until the next
  eligibility check (hourly, or restart the dispatcher to check at once); `the polling token was refused
  (HTTP 401): minting a new one` is the dispatcher recovering by itself. A repository the App was just
  installed on is also only picked up at the next check.
- A dynamic slot stopped with exit code 78 (the private guard refused the repository it claimed, a
  config error) needs a human exactly like a static one.
- Going back to static: remove `ASSIGNMENT=dynamic` from the slot's file (and set `GITHUB_REPO` if
  runners.env has no default), restart the idle slot, run `sudo ./install.sh`; the dispatcher is
  disabled once no slot is dynamic.
