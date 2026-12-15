# Runner image: manual tests

Human steps, run inside the `gh-runners` distro unless stated. The image is `image/Dockerfile`;
until the publishing workflow exists, build it on the host from a checkout of this repository.
Paste the output of each step back; do not paste anything from step 3 except the final log lines.

## 1. Build

```bash
git pull && sudo docker build -t runner-test:local image/
```

The first build takes several minutes. The host has no buildx plugin, so this uses the legacy builder
(it prints a deprecation notice; the Dockerfile works with both). The build runs `Runner.Listener --version`, so it fails
if the runner cannot start.

## 2. Inner dockerd smoke test (no GitHub involved)

The container must be `--privileged` and have an anonymous volume on `/var/lib/docker`.
`entrypoint.sh` starts `dockerd`, waits for it, then runs the given command as user `runner`.

```bash
sudo docker run --rm --privileged -v /var/lib/docker --cpus 2 --memory 4g runner-test:local bash -c '
  set -x
  docker info --format "server={{.ServerVersion}} driver={{.Driver}} cgroup={{.CgroupDriver}}/{{.CgroupVersion}}"
  cat /sys/fs/cgroup/cgroup.controllers /sys/fs/cgroup/cgroup.subtree_control
  docker run --rm --memory 256m alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf \
    sh -c "echo inner-container-ok; nslookup github.com | tail -2"
  docker compose version
  docker buildx version
  id; sudo -n true && echo sudo-ok
  grep -iE "level=(warning|error)" /var/log/dockerd.log | tail -20
'
```

What to look for:

- No `could not delegate cgroup controller` lines at the top (they would limit `--cpus`/`--memory`
  of inner containers; the `--memory 256m` inner run above is the real test of that).
- `inner-container-ok` and a resolved `github.com`: inner networking and iptables work.
- `driver=overlayfs` (Docker 29's containerd image store on overlay snapshots) or `overlay2`, and
  `cgroup=cgroupfs/2`.
- The `dockerd.log` warnings are informational. Any `iptables` / `nf_tables` error there is the
  thing to report.

If the inner `dockerd` cannot set up iptables, report the exact error. The likely change is to switch the
image to the legacy backend (`update-alternatives --set iptables /usr/sbin/iptables-legacy`) in the
Dockerfile, which is a decision to make with the evidence in hand.

Check that `/var/lib/docker` is enforced and that the missing-JIT case fails cleanly:

```bash
sudo docker run --rm --privileged runner-test:local true; echo "rc=$?"
sudo docker run --rm --privileged -v /var/lib/docker runner-test:local; echo "rc=$?"
```

Both must print an `entrypoint: error:` line and `rc=1`. Afterwards the outer daemon must be clean:

```bash
sudo docker ps -a; sudo docker volume ls
```

## 3. End to end with a JIT config (private repository, your own `gh` login)

`scripts/test-image-jit.sh` checks that the repository is private, requests a repository-level JIT
config with your `gh` login, writes it to a `0600` file, starts the container with `--env-file`,
deletes the file right after the start, and removes the runner registration on exit. It never prints
the JIT config.

`gh` needs to be logged in with a login that administers the repository. Inside `gh-runners`,
either run `gh auth login` there, or run the script from the dev distro with a Docker that can start
privileged containers.

```bash
DOCKER="sudo docker" scripts/test-image-jit.sh runner-test:local <owner>/<private-repo>
```

While it follows the log, start a job in that repository with `runs-on: [self-hosted,
wsl-ubuntu-26.04]` (the template in `examples/runner-smoke/` does this). Expected: the job runs,
`docker run` works inside the job, the container exits after the job, and the runner disappears from
the repository's runner list.

Do not paste the env file, the container's environment (`docker inspect`) or the JIT config anywhere.

## 4. Publishing and verifying (human steps)

`runner-image-build.yml` publishes `ghcr.io/<owner>/runner-ubuntu-26.04` on pushes to `main` that
touch `image/**`, weekly (Monday 04:17 UTC) and on demand. It pushes, smoke-tests the pushed digest,
attests build provenance and prints the digest and a ready-made `RUNNER_IMAGE=` line in the job
summary. Same-day rebuilds move the `YYYY.MM.DD` tag; the digest is the identity. GitHub disables
scheduled workflows in a public repository after 60 days without repository activity; re-enable the
workflow if that happens.

First publish (the workflow file alone does not touch `image/**`, so start it by hand):

```bash
gh workflow run runner-image-build.yml --repo <owner>/gh-wsl-runners
gh run list --workflow runner-image-build.yml --repo <owner>/gh-wsl-runners --limit 1
```

Then, once:

1. **Make the package public.** There is no API for this: GitHub → your profile → Packages →
   `runner-ubuntu-26.04` → Package settings → Danger Zone → Change visibility → Public. Also check
   that only this repository has write access (see `docs/repository-settings.md`).
2. **Pull without credentials** (inside `gh-runners`; a login must not be what makes it work):

   ```bash
   sudo docker logout ghcr.io
   sudo docker pull ghcr.io/<owner>/runner-ubuntu-26.04@sha256:<digest>
   ```

3. **Verify the attestation** (needs `gh` 2.49 or newer, logged in; it prints nothing on success when stdout is not a terminal, so check the exit code or add `--format json`):

   ```bash
   gh attestation verify oci://ghcr.io/<owner>/runner-ubuntu-26.04@sha256:<digest> --owner <owner>
   ```

4. **Pin it on the host** by putting the `RUNNER_IMAGE=` line from the job summary into
   `/etc/gh-runners/runners.env`. Nothing on the host changes until you do this.

To test the published image with a JIT config, use `scripts/test-image-jit.sh` (step 3 above) with
`ghcr.io/<owner>/runner-ubuntu-26.04@sha256:<digest>` as the image.
