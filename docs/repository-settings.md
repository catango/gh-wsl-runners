# Settings for the public gh-wsl-runners repo

Set these by hand in the GitHub UI after creating the repository.

- **Settings → Actions → General**
  - Fork pull request workflows: **Require approval for all external contributors**.
  - Workflow permissions: **Read repository contents and packages permissions**.
  - Leave "Allow GitHub Actions to create and approve pull requests" off.
- **Settings → Actions → Runners:** must stay empty. No self-hosted runners on this repo, ever.
- **Settings → Rules → Rulesets:** protect `main` (no force push, no deletion, require the lint check).
- **Settings → Code security:** enable private vulnerability reporting, Dependabot alerts,
  and secret scanning with push protection.
- **Package `runner-ubuntu-26.04` → Package settings:** set visibility to **Public** explicitly and
  make sure only this repository has write access.
