# GitHub App on a personal account

The App lets the runner host mint short-lived tokens for registering runners on your
private repositories. It is owned by your personal account and installed only on chosen repos.

## Create the App

GitHub → Settings → Developer settings → GitHub Apps → **New GitHub App**.

- **Name:** e.g. `<you>-wsl-runners` (must be globally unique).
- **Homepage URL:** your repo URL (required field, not used).
- **Webhook:** uncheck **Active**. The runners only make outbound calls.
- **Repository permissions:** **Administration → Read and write**. Leave everything else at
  *No access* (Metadata read-only is added automatically).
- **Where can this GitHub App be installed?** **Only on this account.**

Create it, note the **App ID**, then **Generate a private key** (downloads a `.pem`).

## Install it

App settings → **Install App** → your account → **Only select repositories** → pick the **private**
repos that should use the runners, including your private `runner-smoke` repo.
Do **not** install it on the public `gh-wsl-runners` repo.
The installation ID is the number at the end of the installation page URL.

## Store the key

Move the `.pem` into the `gh-runners` distro only, then delete the downloaded copy:

```bash
sudo install -o root -g root -m 0600 /mnt/c/Users/<you>/Downloads/<app>.pem /etc/gh-runners/app.pem
```

Never commit it, copy it into the dev distro, or mount it into a runner container.
Administration write is a powerful permission; treat this key like an admin password.

## Fill in the config

Set `GITHUB_OWNER`, `GITHUB_APP_ID` and `GITHUB_APP_INSTALLATION_ID` in
`/etc/gh-runners/runners.env`.
