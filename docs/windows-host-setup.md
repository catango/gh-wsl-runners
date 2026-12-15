# Windows-side setup (cmd.exe and GUI only)

All steps use `cmd.exe`, Notepad or Explorer. Replace paths as needed.

## 1. WSL resources

Edit `%UserProfile%\.wslconfig` in Notepad. These limits apply to **all** distros combined.

```ini
[wsl2]
memory=22GB
processors=14
swap=8GB

[experimental]
autoMemoryReclaim=gradual
sparseVhd=true
```

Apply with `wsl --shutdown` from `cmd.exe`. This stops **every** running distro, so pick a quiet moment.

## 2. Create and deploy the runner distro (one command, no shell in the distro)

Get the repository files onto Windows: on the repository's GitHub page choose Code, then
Download ZIP, and extract it (or `git clone` it if Git for Windows is installed). Put two files
next to it, outside the repository folder (they hold real values and must never be committed):

- a filled-in copy of `config/runners.env.example` (`runners.env`; see `docs/slots.md`, section 2),
- the GitHub App private key (`app.pem`, `docs/github-app-setup.md`).

In `cmd.exe`, from the repository folder, with the repository's HTTPS URL (it is public, so no
login is needed):

```bat
gh-runners.cmd setup https://github.com/<owner>/gh-wsl-runners --env C:\path\runners.env --key C:\path\app.pem
```

This installs Ubuntu 26.04 as the distro `gh-runners` (`wsl --install Ubuntu-26.04 --name
gh-runners --no-launch`), then drives everything from `cmd.exe` with `wsl.exe`, as root inside the
distro (`host\bootstrap-distro.sh`):

- writes `/etc/wsl.conf` with `systemd=true` and the default user `runneradmin`,
- creates `runneradmin` in the `sudo` group and asks you for its password (skip with
  `--no-password`; it is only needed for `sudo` in a shell),
- installs `git`, `openssl`, `sudo`, `unattended-upgrades` and clones the repository to
  `~/gh-wsl-runners`,
- upgrades every installed package (`apt-get full-upgrade`; the Docker packages are held by
  `install.sh`, so they stay at their pins) and turns on daily security updates
  (see "Updates" below),
- restarts the distro so `wsl.conf` applies and waits until systemd is up,
- installs `--env` as `/etc/gh-runners/runners.env` and `--key` as `/etc/gh-runners/app.pem`
  (root, `0600`). Byte-order marks and Windows line ends are removed, a trailing comment or a
  placeholder owner is refused, the key is checked with `openssl`, an existing different
  `runners.env` is kept as `runners.env.bak`, and no value is ever echoed,
- runs `git pull --ff-only`, `install.sh`, then `check-phase1.sh` and `check-phase3.sh` (and
  `check-phase4.sh` when `MIRROR_IMAGE` is set) and prints their results.

Exit codes of the deploy step: install worked but a check failed prints a warning (the report
path is in the output); an install failure stops setup with an error.

Running it again is safe and is also how you update: `git pull` and `install.sh` run again, a
running slot is never restarted. `--env`/`--key` are optional on later runs (an existing
`runners.env` is kept). Other options: `--no-deploy` (stop after provisioning), `--no-password`.
The URL argument is optional (without it you are asked, and Enter skips the clone).
`gh-runners.cmd status` shows the distro state, systemd and the service states, `gh-runners.cmd
shell` opens a shell in it. Double-clicking `gh-runners.cmd` asks for the subcommand.

After setup, delete the App key file from Windows. Per-slot repository assignment
(`/etc/gh-runners/slot-N.env`) still needs a shell, see `docs/slots.md`.

If the install fails, `wsl --list --online` shows the exact image name (set it in the
`GH_RUNNERS_IMAGE` environment variable) and `wsl --update` fixes old WSL versions that lack
`--name`.

Fallback without `wsl --install`: download Canonical's Ubuntu 26.04 WSL image, import it, then run
`gh-runners.cmd setup` as above (it detects the existing distro and only provisions it):

```bat
mkdir C:\WSL\gh-runners
wsl --import gh-runners C:\WSL\gh-runners C:\WSL\images\ubuntu-26.04-wsl.tar --version 2
```

Afterwards `gh-runners.cmd status` should show `systemd: running` or `degraded`.

### Updates

Setup upgrades the distro's packages each time it runs (the distro restarts right after), and
`unattended-upgrades` then installs Ubuntu security updates daily through the `apt-daily` timers. It
never reboots. Docker Engine and containerd are excluded twice: they are held, and the drop-in
`/etc/apt/apt.conf.d/52gh-runners-unattended-upgrades` blacklists them, so they only change when you
change the pins in `install.sh`. A daily update of another package can restart a service while a job
is running; if that matters to you, stop the timers: `sudo systemctl disable --now
apt-daily-upgrade.timer`.

Check it (inside the distro, `gh-runners.cmd shell`):

```bash
systemctl list-timers 'apt-daily*' --no-pager
sudo unattended-upgrade --dry-run --debug 2>&1 | grep -i 'allowed origins\|blacklist\|packages that will be upgraded'
apt-mark showhold
```

## 3. Keep the distro running

1. Win+R → `shell:startup` → Enter.
2. New shortcut, target:
   `C:\Windows\System32\wsl.exe -d gh-runners --exec sleep infinity`
3. Shortcut properties → Run: **Minimized**.

Runners are online while you are logged in (locked screen is fine).

## 4. Deploy by hand (only without `gh-runners.cmd`)

`gh-runners.cmd setup` (step 2) already does this. By hand, inside `gh-runners`
(`gh-runners.cmd shell`):

```bash
cd ~/gh-wsl-runners && git pull
sudo install -d -m 0700 /etc/gh-runners
sudo install -m 0600 config/runners.env.example /etc/gh-runners/runners.env   # then edit
# Optional per-slot repo assignment, e.g. slot 3 on another repo:
# sudo install -m 0600 config/slot.env.example /etc/gh-runners/slot-3.env     # then edit
# GitHub App key: see docs/github-app-setup.md
sudo ./install.sh
```

The runner image is a public package, so no `docker login` is needed. Before changing
`RUNNER_IMAGE` to a new digest, verify it:

```bash
gh attestation verify oci://ghcr.io/<owner>/runner-ubuntu-26.04@<digest> --owner <owner>
```
