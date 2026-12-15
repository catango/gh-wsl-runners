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

Download Canonical's official Ubuntu 26.04 WSL image, then from `cmd.exe`:

```bat
mkdir C:\WSL\gh-runners
wsl --import gh-runners C:\WSL\gh-runners C:\WSL\images\ubuntu-26.04-wsl.tar --version 2
```

Inside the distro (`wsl -d gh-runners`), create an admin user and set `/etc/wsl.conf`:

```ini
[boot]
systemd=true

[user]
default=runneradmin
```

Then `wsl --terminate gh-runners` and start it again. `systemctl is-system-running` should
report `running` or `degraded`.

## 3. Keep the distro running

1. Win+R → `shell:startup` → Enter.
2. New shortcut, target:
   `C:\Windows\System32\wsl.exe -d gh-runners --exec sleep infinity`
3. Shortcut properties → Run: **Minimized**.

Runners are online while you are logged in (locked screen is fine).

## 4. Deploy

Inside `gh-runners`:

```bash
git clone <this repo> ~/gh-wsl-runners && cd ~/gh-wsl-runners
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
