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

## 2. Create the runner distro

Get the repository files onto Windows: on the repository's GitHub page choose Code, then
Download ZIP, and extract it (or `git clone` it if Git for Windows is installed). In `cmd.exe`,
from that folder, with the repository's HTTPS URL (it is public, so no login is needed):

```bat
gh-runners.cmd setup https://github.com/<owner>/gh-wsl-runners
```

This installs Ubuntu 26.04 as the distro `gh-runners` (`wsl --install Ubuntu-26.04 --name
gh-runners --no-launch`), then runs `host\bootstrap-distro.sh` inside it as root:

- writes `/etc/wsl.conf` with `systemd=true` and the default user `runneradmin`,
- creates `runneradmin` in the `sudo` group and asks you for its password,
- installs `git` and clones the repository to `~/gh-wsl-runners`,
- restarts the distro so `wsl.conf` applies.

Running it again is safe. The URL argument is optional (without it you are asked, and Enter
skips the clone). `gh-runners.cmd status` shows the distro state, `gh-runners.cmd shell` opens
a shell in it. Double-clicking `gh-runners.cmd` asks for the subcommand.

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

## 3. Keep the distro running

1. Win+R → `shell:startup` → Enter.
2. New shortcut, target:
   `C:\Windows\System32\wsl.exe -d gh-runners --exec sleep infinity`
3. Shortcut properties → Run: **Minimized**.

Runners are online while you are logged in (locked screen is fine).

## 4. Deploy

Inside `gh-runners` (`gh-runners.cmd shell`; step 2 already cloned the repository):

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
