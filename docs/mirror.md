# Registry mirror and prune timer (Phase 4)

Human steps, run inside the `gh-runners` distro unless stated. Paste the output of each check back.

## 1. What it is

- **`runners-mirror.service`** runs one container, `runners-mirror`, on the runner daemon: the official
  `registry` image as a pull-through cache of Docker Hub, published on `172.31.0.1:5000` (the daemon's
  `docker0`). The inner `dockerd` of every slot container already points at that address
  (`image/docker-daemon.json`), so `docker pull alpine` inside a job goes through it. Cached data lives
  on the named volume `runners-mirror-data` and survives restarts. No Docker Hub credentials are used.
- Without the mirror nothing breaks: Docker falls back to Docker Hub when a configured mirror does not
  answer (documented Docker behaviour; not tested here). Slots start after the mirror when both start
  together, but never require it.
- **`runners-prune.timer`** runs `runners-prune.service` weekly (Sunday 04:30, catching up at the next
  start if the distro was off). It removes stopped containers older than 24 h, every image except the
  pinned `RUNNER_IMAGE` and `MIRROR_IMAGE`, and unused anonymous volumes. It never touches the mirror's
  named volume, and it never removes an image a running container uses. Local images you built by hand
  on the host (for example `runner-test:local`) are removed too: that is the point. The throwaway
  images of `check-phase1.sh` and `check-phase4.sh` (alpine) are pulled again the next time they run.

## 2. Configure

Add the pinned image to `/etc/gh-runners/runners.env` (the line is in `config/runners.env.example`):

```
MIRROR_IMAGE=docker.io/library/registry:3.1.3@sha256:29172d09b5bc18e830ee72cb587f969766f6305b479daacab52575e1bbc27469
```

Always pin tag **and** digest; the unit refuses anything else (exit 78, no restart). Registry 3.1.3
(released 2026-12-03, image pushed 2026-12-04) is 14 days old on 2026-12-18; deploy it from then on.
`MIRROR_ADDR` is already in the file (`172.31.0.1:5000`) and must stay in step with
`image/docker-daemon.json`.

## 3. Deploy and check

```bash
git pull && sudo ./install.sh
sudo scripts/check-phase4.sh
```

`install.sh` installs the units and scripts, enables the prune timer, and enables and starts the mirror
once `MIRROR_IMAGE` is set and pinned. The first start pulls the image, so the check waits up to about
two minutes for the container. It checks the installed files, the pins, both units, the container (image,
volume, published address only, no privileges, memory limit), that a throwaway container on `docker0`
reaches the mirror, that the mirror answers for a manifest it fetches from Docker Hub (twice: the second
from its cache), and it runs the prune script as a dry run.

## 4. Acceptance: a pull inside a job goes through the mirror

Copy `examples/runner-smoke/.github/workflows/mirror-test.yml` into the private smoke repository (once).
Then look at what the mirror has cached, run the workflow, and look again:

```bash
sudo docker exec runners-mirror ls /var/lib/registry/docker/registry/v2/repositories/library
gh workflow run runner-mirror-test --repo <owner>/runner-smoke
```

When the run has finished (`gh run list --repo <owner>/runner-smoke --workflow runner-mirror-test -L 1`):

```bash
sudo docker exec runners-mirror ls /var/lib/registry/docker/registry/v2/repositories/library
sudo docker logs --since 15m runners-mirror 2>&1 | grep busybox | tail -n 20
```

Expected: `busybox` appears in the cached repositories after the run and not before (the job's inner daemon
reached the mirror, which fetched the image from Docker Hub), the job log shows both pulls, and the
mirror log shows the requests of both pulls for `library/busybox`. Run the workflow a second time: its
pulls are then answered from the mirror's cache.

## 5. Operations

- **Change the registry version:** put the new pin into `MIRROR_IMAGE`, run `sudo ./install.sh`. It
  restarts the mirror when the running image differs; the cache volume is kept.
- **Empty the cache:** `sudo systemctl stop runners-mirror && sudo docker volume rm runners-mirror-data &&
  sudo systemctl start runners-mirror`.
- **Prune now:** `sudo systemctl start runners-prune.service`, then
  `sudo journalctl -u runners-prune.service -o cat`. `scripts/check-phase4.sh` shows the dry run first.
- **Next prune:** `systemctl list-timers runners-prune.timer`.
- **Logs:** `sudo journalctl -u runners-mirror -o cat` for the unit, `sudo docker logs runners-mirror`
  for the registry itself.
