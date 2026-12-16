# gh-wsl-runners

Ephemeral, parallel self-hosted GitHub Actions runners for **private** repositories,
running in a dedicated WSL2 distro with Docker isolated in its own network namespace.

This repository is public: it holds the host code and builds the runner image on GitHub-hosted
runners. **Never attach self-hosted runners to this repository** or to any public repository.

- Design and implementation plan: [`CLAUDE.md`](CLAUDE.md)
- Windows-side setup: [`docs/windows-host-setup.md`](docs/windows-host-setup.md)
- GitHub App setup: [`docs/github-app-setup.md`](docs/github-app-setup.md)
- Repository settings: [`docs/repository-settings.md`](docs/repository-settings.md)
- Runner slots (setup, acceptance, operations): [`docs/slots.md`](docs/slots.md)
- Registry mirror and prune timer (setup, acceptance, operations): [`docs/mirror.md`](docs/mirror.md)
- Caching proxy (setup, acceptance, operations): [`docs/proxy.md`](docs/proxy.md)
- Smoke-test template for a private repo: [`examples/runner-smoke/`](examples/runner-smoke/)

Workflows in the private target repositories use:

```yaml
runs-on: [self-hosted, wsl-ubuntu-26.04]
```

Runners register per repository, so a repo's jobs only run if at least one slot is assigned to it.
