# Phase 6 – Demand-based runner assignment

**Status:** approved design (2026-12-19), written in four steps (see "Implementation plan") and accepted on the host on 2026-12-19 (see "Results on the host"). `CLAUDE.md` (Phase 6) summarises it
once approved and tracks progress. Nothing in this document changes the behaviour of a host until a
slot is switched to `dynamic` mode in its `slot-N.env`.

## Goal

Let the fixed pool of slots serve several private repositories without assigning each slot to one
repository by hand. A slot takes a job for whichever eligible repository has waited longest, and
holds nothing while there is no work.

Non-goals: more slots than the memory budget allows, org-level runners or runner groups (personal
accounts have neither), autoscaling containers, reducing the start latency of a pre-registered slot.

## Why, and what it costs

Static assignment (`GITHUB_REPO` per slot) wastes capacity when load is uneven: a slot pinned to a
quiet repository idles while another repository queues jobs.

| | Static (today) | Dynamic (this design) |
|---|---|---|
| Job pick-up when a slot is free | about 1–2 s (runner already registered, waiting) | one poll interval (default 15 s) plus about 25 s to register and start the container |
| Idle cost | one container per slot | none: no container, no registration |
| Utilisation with uneven load | slots pinned to a quiet repo idle | any free slot serves any eligible repo |
| API usage | none while waiting | a poll every 15 s (conditional requests) |
| Moving parts | slot scripts | slot scripts, one more service, one more App permission |

Mixed mode is supported and is the intended upgrade path: a slot with `ASSIGNMENT=static` (the
default) behaves exactly as today, so a latency-sensitive repository keeps a warm slot while the
others share the dynamic ones.

## Eligibility

A repository is served only when **all** of these hold:

1. It is listed in `RUNNER_REPOS` (comma separated names under `GITHUB_OWNER`). Installing the App on
   a repository never enables it by itself. Exception, opt-in only (amendment, 2026-12-19): with
   `RUNNER_REPOS=*` every repository of the installation under `GITHUB_OWNER` passes this step, so the
   App's repository selection is the access list; steps 2 and 3 apply unchanged.
2. The App installation can access it (`GET /installation/repositories`).
3. It is private (`private` is `true` in that response).

`repo-guard.sh` still checks (3) before **every** registration, so a repository that turned public
after the last poll is refused with exit 78 exactly as today. The dispatcher's filter only keeps it
from being polled. A listed repository that fails 2 or 3 is logged by name in the journal and
ignored; it never stops the dispatcher.

## Architecture

```
GitHub API <── runners-dispatcher.service ──> /run/gh-runners/demand.json   (atomic, 0600)
                                                    │ read under flock
        gh-runner@N.service (ASSIGNMENT=dynamic) ───┤ claims a repo, writes claims/slot-N
                                                    ▼
                  existing path: token → repo-guard → JIT → docker run (one job) → cleanup
```

### Dispatcher (`runners-dispatcher.service`)

A long-running script, no Docker access and no JIT configs. Hardened unit (`NoNewPrivileges`,
`ProtectSystem=strict`, `ReadWritePaths=/run/gh-runners`, `PrivateTmp`, `ProtectHome`), `Restart=always`.
It runs as root only because the App key is root-only.

Tokens, both held in shell variables and refreshed before they expire (about every 50 minutes):

- **Eligibility token:** `permissions: {metadata: read}`, no repository list. Used once at start and
  hourly for `GET /installation/repositories`.
- **Poll token:** narrowed to the eligible repositories and to `permissions: {actions: read,
  administration: read, metadata: read}` (the App must be granted Actions read, see below; the probe verified
  exactly this combination). It is minted by `app-token.sh` with `TOKEN_REPOSITORIES` and
  `TOKEN_PERMISSIONS`. This is the only credential the long-lived process holds, and it can neither register
  runners nor change settings.

Every poll cycle (`ASSIGN_POLL_SEC`, default 15), for each eligible repository:

1. `GET /repos/{r}/actions/runs?status=queued` **and** `?status=in_progress`. The probe saw a run with
   one job in progress and others queued listed under `queued` (see "Results so far"), so the queued
   scan is the one that matters; the `in_progress` scan is kept as a cheap safeguard until a queued
   job inside an `in_progress` run has been seen or ruled out. A third list, the 30 newest runs without a
   status filter (the ones not completed count), covers a run that the filtered lists leave out (see "Failure
   behaviour").
2. For each run that changed, `GET /repos/{r}/actions/runs/{id}/jobs` and keep the jobs that are
   `status=queued`, have no runner assigned (`runner_id` null or 0), and whose `labels` are a non-empty subset of
   `RUNNER_LABELS` (GitHub compares labels case-insensitively). Jobs for GitHub-hosted labels,
   jobs `waiting` for an environment approval and completed jobs fall out here.
3. `GET /repos/{r}/actions/runners`: our idle runners are those named
   `<RUNNER_NAME_PREFIX>-<slot>-<epoch>`, not busy, and either online or created within
   `RUNNER_IDLE_TIMEOUT_SEC` plus 60 s (a JIT runner shows as offline until its container's listener
   connects, and must not be forgotten in that window). The epoch in the name is the creation time.

All three use conditional requests (`ETag`, `If-None-Match`); a 304 does not count against the
primary rate limit. With three repositories that is roughly 10 requests per cycle while idle.

Output, written to a temporary file and renamed so a reader never sees a partial file:

```json
{"generated_at": 1766000000,
 "repos": {"repo-a": {"queued": 4, "idle_runners": 1, "oldest_queued_at": 1765999900}}}
```

Names, counts and timestamps only: no tokens, no job names, no paths. The journal gets one summary
line per change, not per cycle.

A transient API error keeps the previous snapshot (it ages), logs, and retries with the existing
backoff (`Retry-After`, capped at 5 minutes). A configuration error (App cannot reach the API,
permission missing) exits 78 and the unit stays stopped.

### Slot claim (`slots/lib/assign.sh`, called by `slot-run.sh` in dynamic mode)

A dynamic slot has no `GITHUB_REPO`; the mode is explicit (`ASSIGNMENT=dynamic`), so forgetting
`GITHUB_REPO` can never switch a slot by accident. The slot loops:

1. Take `flock` on `/run/gh-runners/claims.lock`.
2. Read `demand.json`. If it is older than `ASSIGN_MAX_AGE_SEC` (default 60), release the lock,
   log a warning (at most once a minute) and wait: the dispatcher is down or the API is failing.
3. For each repository compute `unmet = queued − idle_runners − live claims`. A claim counts from
   the moment it is written until a snapshot newer than the claim's registration exists (the
   runner is then visible through `idle_runners`), or until `CLAIM_TTL_SEC` (default 90) for a slot
   that died. Claims are files `claims/slot-N` with the repository and two timestamps.
4. Pick the repository with `unmet > 0` whose oldest queued job is oldest (oldest first across
   repositories; no per-repository cap in the first version). Write the claim, release the lock,
   continue into the existing path: installation token narrowed to that repository, `repo-guard.sh`,
   `jitconfig.sh`, `docker run`. With no candidate: release the lock, sleep 5 s, repeat.

Waiting costs nothing: no container, no registration, no API call from the slot. `GITHUB_REPO` for
the token narrowing, `slot-N.id` and `slot-cleanup.sh` work unchanged because the claim sets
`GITHUB_REPO` before the existing code runs.

### Idle timeout

A registered runner whose job was taken by another runner, or cancelled, would wait forever and keep
its slot away from real work. `slot-run.sh` starts a watchdog, in the same way it already starts the
env-file deleter, before `exec docker run`:

- After `RUNNER_IDLE_TIMEOUT_SEC` (default 120) it mints a short-lived token and reads
  `GET /repos/{r}/actions/runners/{id}`.
- `404` (the runner already removed itself after a job) or `busy: true`: exit, the job runs to its
  end with no further timeout.
- `busy: false`: read it once more, then `docker stop` the container. The runner exits idle,
  `slot-cleanup.sh` removes the registration, systemd starts the slot, which claims again.

Residual race: a job assigned between the second read and the stop is lost with the runner and
GitHub re-queues or fails it after its own timeout. The window is milliseconds, and the timeout path
is only reached when the job the claim was made for has gone away, so a job arriving in that window
is rare. Accepted and documented rather than engineered away.

## Configuration

`config/runners.env.example` gains (all with defaults, none required unless a slot is dynamic):

| Variable | Default | Meaning |
|---|---|---|
| `RUNNER_REPOS` | empty | Eligible repositories (names under `GITHUB_OWNER`), or `*` for every private repository of the installation; required by dynamic slots and the dispatcher |
| `ASSIGNMENT` | `static` | `static` or `dynamic`; set per slot in `slot-N.env` |
| `ASSIGN_POLL_SEC` | 15 | Dispatcher poll interval |
| `ASSIGN_MAX_AGE_SEC` | 60 | A snapshot older than this is not trusted |
| `CLAIM_TTL_SEC` | 90 | Lifetime of a claim of a slot that never registered |
| `RUNNER_IDLE_TIMEOUT_SEC` | 120 | A registered runner that is not busy by then is stopped |

`install.sh` installs `runners-dispatcher.service` always, and enables and starts it only when `RUNNER_REPOS`
lists valid names and at least one slot is dynamic (it disables it again when none is). It restarts a
running dispatcher only when its unit or code changed: that is harmless (the snapshot disappears and
dynamic slots wait for the next poll; jobs and static slots are not affected). A static slot needs a
`GITHUB_REPO` (its own or the default), a dynamic one needs `RUNNER_REPOS`; `install.sh` checks both per
slot. `SLOT_COUNT` stays the only thing that decides how many slots exist.

## GitHub App permissions

Listing runs and jobs needs **Actions: read**; the App has only Administration today. The permission
is read-only. Changing it makes GitHub ask the account owner to approve the new permission for the
installation, which is a manual step in the GitHub UI (`docs/github-app-setup.md` gains it). The
App key stays as sensitive as before. The dispatcher's token is narrowed to read access, so the
extra permission does not widen what a stolen poll token can do.

## Security

- Private-only is enforced twice: the eligibility filter and `repo-guard.sh` before every
  registration. The guard is unchanged and still decides.
- Isolation between jobs is unchanged: one fresh `--privileged` container per job, destroyed with its
  Docker state. Jobs of different repositories already run side by side on different slots today, so
  dynamic assignment adds no new sharing; the registry mirror and the proxy cache stay the only
  state that survives, with the existing rules.
- JIT configs never reach the dispatcher or any long-lived process. The slot token stays narrowed to
  one repository.
- Eligibility is an explicit list by default, so a newly created private repository with the App installed
  does not receive runners until it is added to `RUNNER_REPOS`. With `RUNNER_REPOS=*` (opt-in) it does,
  within the hour: whoever can install the App on a private repository then also grants it runners, and
  its workflows can run on this host (the same trust as a listed repository, minus the host edit). The
  public-repository refusal does not depend on the list.
- `demand.json` and the claims hold repository names and counts only, in the 0700 runtime directory.
- A dead dispatcher stops dynamic slots from taking work (visible in the journal and in the check
  script); it cannot make a slot register on an unchecked repository. Static slots are unaffected.

## Failure behaviour

| Failure | Result |
|---|---|
| Dispatcher stopped or API down | Snapshot ages past `ASSIGN_MAX_AGE_SEC`; dynamic slots idle with a warning; running jobs unaffected; static slots unaffected |
| Slot dies after claiming | Claim expires after `CLAIM_TTL_SEC`; the demand is offered to the next slot |
| Two slots claim at once | Impossible past the lock: the second sees the first's claim in `unmet` |
| Job cancelled after registration | Idle timeout stops the runner; the slot returns to the pool |
| Repository turns public | Refused by `repo-guard.sh` (exit 78, slot stops as today); the dispatcher drops it at the next hourly eligibility refresh |
| Rate limit | 304 responses are free; on a 403/429 the dispatcher backs off per `Retry-After` |
| A queued run missing from the status-filtered lists | Observed on the host (2026-12-23): `GET /runs/{id}` and the unfiltered list showed a run as `queued` while `?status=queued` returned no run at all, so its four queued jobs were never counted and no runner started. The dispatcher also reads the 30 newest runs without a filter and looks at the ones not completed; the filtered lists stay for backlogs that reach further back. Still unseen: a queued run that is neither in the filtered lists nor among the 30 newest runs |
| Polling token refused (HTTP 401) before `DISPATCHER_TOKEN_TTL_SEC` is up | The dispatcher mints a new polling token at once (once per cycle) and repeats the request. Observed on the host (2026-12-21): the first version treated a 401 like any other refusal and dropped the repositories until the next hourly eligibility check, which left them unserved for about 90 minutes. A likely cause is a clock that lagged behind after the host slept, so the token looked younger than it was. Any other 4xx still drops the repository until the next check |

## Verification before implementation (step 1)

Four behaviours are assumed from documentation and must be confirmed on a real queued workload
before the dispatcher is built. `scripts/probe-queue.sh` (read-only, no job names, no tokens in its
report) records them:

1. A job that waits on a `needs` dependency or a not yet started matrix entry: its status, whether
   it is listed at all, and whether its run is `queued` or `in_progress`.
2. A job's `labels` and `runner_id` while queued, for a mix of hosted and self-hosted labels.
3. A conditional request (`If-None-Match`) answers 304 and does not use up the rate limit.
4. With `--app`: the installation token, limited to Actions, Administration and Metadata read and to
   one repository, can list runs, jobs and runners.

How to run it:

1. Copy `examples/runner-smoke/.github/workflows/probe-queue.yml` into the private smoke repository
   and dispatch it. It leaves five self-hosted jobs queued on a label no runner has (a plain job, two
   `needs` chains and a two-entry matrix) while a `running` job, which sleeps for ten minutes on a
   runner with the slot labels, keeps the run `in_progress`. That job needs a runner: a slot assigned to
   the repository (`slot-N.env`, `docs/slots.md`), or a one-off runner started with
   `scripts/test-image-jit.sh` (`docs/runner-image.md`, step 3) in another terminal. (An earlier version
   used a GitHub-hosted job for this; on the smoke repository that job was never dispatched, so the run
   stayed `queued`.) If GitHub lists fewer than 5 jobs besides `running`, jobs blocked on `needs` are not
   listed until their dependency is done, which is right: such jobs are not demand yet, so the
   dispatcher must not count them.
2. In the dev distro, with your own gh login: `scripts/probe-queue.sh --wait <owner>/<repo>`. `--wait`
   holds the probe back (up to 5 minutes) until the repository has a run with status `in_progress`,
   which this workflow only has once its `running` job has a runner; without it, running the probe
   right after the dispatch finds the run still `queued`.
3. Inside `gh-runners`, once Actions: read is accepted (`docs/github-app-setup.md`):
   `sudo scripts/probe-queue.sh --app --wait <owner>/<repo>`.
4. Cancel the run. To see the offline window of a fresh JIT runner (assumed in the idle-runner
   accounting above), run the `--app` probe while a slot is starting up.

If the observed values differ from the design, this document is amended before step 2 starts, as was
done for the proxy.

### Results so far

First probe run with the gh login (the dev distro), against a run whose hosted job had not started yet,
so the run itself was still `queued`:

- **Jobs blocked on `needs` are not listed at all.** Five self-hosted jobs were dispatched (a plain
  one, two that `need` another job, two matrix entries); the jobs list held three of them plus the
  hosted job, four in total; the two missing are the two with `needs`, the only ones that cannot run yet
  (the probe prints counts and label sets, not names). A chain's next job therefore appears (as `queued`) only once its
  predecessor has finished. The dispatcher counts what is listed and needs no special handling, but
  every link of a chain pays the poll interval plus the start-up time again: a workflow made of many
  short sequential jobs is the worst case for dynamic slots, and the static (warm) slot is the answer
  for such a repository.
- A queued job shows `status: queued`, `runner_id: null` and its `labels` as the `runs-on` values (the
  probe lower-cases them before printing, so the original case is not recorded; GitHub matches labels
  case-insensitively). Matrix entries are listed
  individually.
- Conditional requests: the 304 was received. The rate-limit numbers were 4992 after the first list,
  4991 for the 304 and 4990 for the plain repeat, but the probe compared the 304 with the number from
  two requests earlier (it had listed the in-progress runs in between), so this is **consistent with a
  free 304 but not proven**. The probe now compares with the request right before it.
- The hosted job of the probe workflow was never dispatched on the smoke repository in either run (and
  not in later ones), so the workflow no longer uses one.
Second probe run (gh login), again against a run whose hosted job had not started (the run was
`queued`, 4 jobs listed: the `needs` finding holds):

- The conditional request answered **200, not 304**, so conditional requests are not yet confirmed. The
  likely reason is that the queued list changed between the plain and the conditional request (the
  first run saw a 304), but the probe could not tell: it made one attempt and did not compare ETags.
  It now makes three attempts, each a plain request followed at once by a conditional one, and says per
  attempt whether the ETag changed (the list moved: not a failure) or stayed the same with a 200 (the
  conditional header was ignored: a real problem). A 304 is only called free when a plain request
  afterwards shows the decrease as a control.
- `our runners: none` for the repository: no slot of this host was registered there at the time
  (the slots are probably assigned to other repositories now), so the offline window and the idle
  accounting still need an `--app` run while a slot waits on the repository.

Third and fourth probe runs (gh login, then the App token limited to Actions, Administration and
Metadata read and to the one repository), taken while a slot ran the `running` job and the other five
hung on the label no runner has:

- **A run with a job in progress is still reported as `queued`.** The run came back under
  `status=queued` (and `in_progress: 0`) with one job `in_progress` and three `queued`. So queued jobs
  of a started run are found by the `status=queued` scan. The `in_progress` scan stays in the
  dispatcher (one more free request per cycle) until a run with status `in_progress` and a queued
  job has been seen or ruled out; the probe still reports that case as not observed.
- **A queued job of a started run has `runner_id: 0` and `runner_name: ""`**, not null (the raw jobs
  list showed `0` for the three waiting jobs, `55` and the runner's name for the running one). Before
  any job of the run had started, the same jobs showed null. Unassigned therefore means null **or** 0;
  the earlier probe tested only for null and wrongly reported the three as assigned. The probe now
  counts null, 0 and real ids separately.
- **Conditional requests are confirmed, for both credentials.** Three of three attempts with the gh
  login and three of three with the installation token answered 304 with the remaining limit unchanged,
  and every plain request took one off. The dispatcher's polling with `If-None-Match` is free.
- **The App token works as designed:** Actions read and Administration read, limited to one
  repository, listed runs, jobs and runners (`Actions: read` had to be accepted for the installation
  first, see `docs/github-app-setup.md`).
- `our runners`: the slot's runner showed as `online busy=true` while it ran the job. The offline
  window of a fresh JIT runner (idle accounting) is still not observed: it needs a probe run a few
  seconds after a slot has registered, before its container is listening.


## Implementation plan

One reviewable PR per step, each with tests that run in `scripts/lint.sh` and, where it changes the
host, a check or acceptance script.

1. **Probe and permission:** `scripts/probe-queue.sh` and its `probe-queue` example workflow,
   `docs/github-app-setup.md` (Actions: read), conditional-request support in `common.sh` (`ETag`, 304
   as a distinct result) and permission narrowing in `app-token.sh` (`TOKEN_PERMISSIONS`), with unit
   tests. Status: written; the probe runs on the host and in the dev distro are the human's.
2. **Dispatcher:** `slots/lib/dispatcher.sh`, `host/systemd/runners-dispatcher.service`, snapshot
   format, stub-`curl` tests (queued in an `in_progress` run, hosted jobs ignored, idle-runner
   accounting including the offline window, stale and public repositories dropped, 304 handling).
   Status: written and unit-tested (`scripts/test-dispatcher.sh`, mutation-checked, in `scripts/lint.sh`); not yet
   installed or run on the host (step 4 installs it). The idle-runner count tolerates a fresh JIT runner that is
   offline until its container connects (offline but registered within `RUNNER_IDLE_TIMEOUT_SEC` + 60 s counts); whether
   GitHub shows such a runner as offline was observed in the step 4 acceptance: it does (see "Results on the host").
3. **Slot claim and idle timeout:** `slots/lib/assign.sh`, `slot-run.sh` dynamic mode, watchdog,
   `slot-cleanup.sh` claim removal; tests for the lock (parallel claimers), claim expiry, stale
   snapshot, oldest-first choice, static mode unchanged.
   Status: written and unit-tested in `scripts/test-slots.sh` (mutation-checked); not installed or run on a host.
   Details that the text above leaves open: a claim file is `REPO CLAIMED_AT REGISTERED_AT|-`; the slot marks it
   registered after the JIT config exists (`assign.sh registered`); a snapshot from more than 60 s in the future is
   distrusted like an old one; the watchdog is `slots/lib/idle-watchdog.sh` (token narrowed to the repository with
   `administration:read,metadata:read`, three tries when GitHub cannot be read, `RUNNER_IDLE_RECHECK_SEC` (5) between
   the two looks; it only gives up, it never stops a runner it could not read); `ASSIGN_WAIT_SEC` (5) is the pause
   between looks of a waiting slot and `ASSIGN_ATTEMPTS` (0 = wait for ever) exists for tests. The runner name's epoch
   is taken after the claim, because the dispatcher counts idle runners by it. The watchdog's permission subset is
   verified by the step 4 acceptance, not yet against GitHub.
4. **Install, checks, docs:** `install.sh` and config, `scripts/check-phase6.sh` (read-only: config
   shape, permission, unit state, snapshot age and content), `scripts/accept-phase6.sh`,
   `docs/slots.md` section, `CLAUDE.md` status.
   Status: written (`install.sh` with tests in `scripts/test-slots.sh`, `scripts/check-phase6.sh`, `scripts/accept-phase6.sh`,
   `docs/slots.md` section 6); the checks and the acceptance ran on the host (2026-12-19, see "Results on the host"). `check-phase3.sh` now
   treats a dynamic slot with no container as idle, not failed.

## Acceptance (human, on the real host)

1. `check-phase6.sh`: App permission present, dispatcher active, snapshot fresh, eligible repositories
   as configured.
2. `accept-phase6.sh skew`: all queued jobs in one repository, all dynamic slots serve it.
3. `accept-phase6.sh split`: jobs queued in two repositories, every job runs, oldest first, distinct
   runner names.
4. `accept-phase6.sh timeout`: a job is cancelled right after its runner registered; the runner stops
   within the timeout, no registration is left, the slot serves the next job.
5. `accept-phase6.sh stale`: stop the dispatcher; dynamic slots idle with the warning, a static slot
   still serves its repository, restart restores service.
6. `accept-phase6.sh guard`: a listed public repository is never polled or registered on.
7. Latency report: median queue-to-start for a dynamic slot against a static one, so the cost in the
   table above is measured rather than assumed.

### Results on the host (2026-12-19)

The scenarios run on the host were `idle`, `claim`, `timeout` and `stale` (the list above was the plan;
`claim` covers `skew`). `split` is written since (`SPLIT_REPO`, `SPLIT_GAP`; the dispatcher is stopped while both runs are queued, so the
two queues exist before the first snapshot) and has not run on the host yet. Setup: two dynamic slots and one static slot on another repository, three
repositories in `RUNNER_REPOS`, the smoke workflow with six matrix jobs.

- `check-phase6.sh` passed 35 of 35 (after a first run that failed 20 of 27 only because the slots
  were made dynamic before `RUNNER_REPOS` was set: they stopped with exit 78 as designed, and
  `install.sh` reset and restarted them once it was set). It also showed that a token limited to
  `administration:read` and `metadata:read` lists the runners, so the watchdog's permission subset
  works, and that the dispatcher counted the static slot's waiting runner as idle.
- `accept-phase6.sh` passed 23 of 23:
  - `idle`: no container, registration or claim while nothing is queued.
  - `claim`: a slot claimed the demand 26 s after the dispatch (poll interval plus claim); six of six
    jobs succeeded on six distinct dynamic runners, never more than two at once; the run took 93 s,
    about 28 s per round of two jobs, which is the static slots' cycle; the slots returned to idle.
  - **A fresh JIT runner is first listed as `offline`** (all six, sampled every 2 s from +4 s), so the
    idle-runner window (`RUNNER_IDLE_TIMEOUT_SEC` + 60 s) is needed and works.
  - `timeout`: after cancelling the run right after the first claim, the watchdog stopped both idle
    runners (`took no job`), the registrations were gone and the slots were idle again within the limit.
  - `stale`: with the dispatcher stopped the snapshot is removed, nothing was claimed in 80 s and the
    slots warned; claims resumed 8 s after the dispatcher started.
- Any-repository mode (`RUNNER_REPOS=*`, 2026-12-19), three dynamic slots and no static slot:
  `check-phase6.sh` passed 34 of 34 right after `install.sh` restarted the dispatcher. The snapshot held four
  private repositories, one of them never listed anywhere, and the dispatcher journal showed that
  repository's queued jobs (4, then down to 0) being served by the dynamic slots before the check ran. The
  watchdog's narrow token listed the runners of a repository taken from the snapshot. Two findings, both
  fixed (PR 52): a first check straight after a restart failed 28 of 30 because the first cycle had not
  written the snapshot yet (the check now waits up to 90 s), and the dispatcher's stop logged `Failed with
  result 'exit-code'` because the unit did not list exit 143 as success (`SuccessExitStatus=143`; the next
  stop logged `Deactivated successfully`).
  `accept-phase6.sh` (`idle`, `claim`, `timeout`, `stale`, with `SMOKE_REPO` set) passed 23 of 23 in that mode:
  a slot claimed the demand 26 s after the dispatch; six of six jobs succeeded on six distinct dynamic
  runners, three at once (three dynamic slots), and the run took 68 s; the watchdog stopped the idle
  runners of all three slots; with the dispatcher stopped nothing was claimed in 80 s and claims resumed
  10 s after it started.
- `accept-phase6.sh split` (`SMOKE_REPO` and `SPLIT_REPO`, two repositories, one run each, the older queued 30 s before
  the other with the dispatcher stopped) passed 16 of 16 in that mode: the first claims went to the older demand
  46 s after the first dispatch, both runs succeeded (6 of 6 jobs each) on 12 distinct dynamic runners, at most
  three at once, no job of the older run started after the first job of the newer one, and the slots went
  back to idle; both runs completed after 144 s. A first attempt failed because the App was not installed on
  the second repository, so the dispatcher never served it (the scenario now checks that first).
- Not yet measured on the host: `guard` (a listed repository turned public; covered by tests and, for the
  static path, by Phase 3) and the median queue-to-start comparison of the latency report (one
  sample above: 26 s to the claim, then the usual registration time).

## Decisions taken in this design

- Central dispatcher and claim files, not per-slot polling: one set of API calls, no two slots
  racing for one job.
- Explicit list and explicit mode, not discovery from the installation and not an implicit mode.
- Polling, not webhooks: no inbound endpoint and no relay service holding repository events.
- No fallback to a static repository when the dispatcher is down: a silent fallback hides the fault.
- No per-repository slot cap and a fixed poll interval in the first version; both are easy to add if
  the latency report or a starved repository shows the need.

## Not pursued

- The runner scale set API (long-poll, org-level, public preview): rejected earlier, see the
  decisions table in `CLAUDE.md`.
- Webhook delivery (`workflow_job` events) through a tunnel or relay: lower latency, but an external
  dependency and an inbound path. Reconsider only if the measured latency is a problem.
- Keeping an idle runner registered on the busiest repository: it would need preemption logic for
  little gain over a static warm slot in mixed mode.
