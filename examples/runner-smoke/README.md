# runner-smoke (template)

Copy this folder into a new **private** repository, install the GitHub App on it,
and point the runner slots at it. Never use it in a public repository.

`.github/workflows/probe-queue.yml` is only for Phase 6 step 1 (`docs/design/dynamic-assignment.md`): it
leaves jobs queued on purpose so that `scripts/probe-queue.sh` can observe them. Cancel its run afterwards.
