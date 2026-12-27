# AGENTS.md

## Scope

This repository contains generic reusable GitHub Actions shared by multiple repositories. It must not contain application-specific AI, fitness, E2E, or deployment policy; those belong in their consuming repositories.

Canonical cross-repository guidance:

- [Home Platform Architecture](https://github.com/StavBenSimchon/home-platform-docs/blob/main/ARCHITECTURE.md)
- [Delivery Flow](https://github.com/StavBenSimchon/home-platform-docs/blob/main/docs/delivery-flow.md)
- [Security Boundaries](https://github.com/StavBenSimchon/home-platform-docs/blob/main/docs/security-boundaries.md)

## Layout

- `.github/actions/<name>/action.yml` — composite-action interface and steps.
- `.github/actions/<name>/action.sh` — implementation where applicable.
- `.github/workflows/test.yml` — authoritative static, fixture, failure-mode, and composite-consumer test matrix.
- `tests/` — fixtures, mocks, and behavioral tests.
- `README.md` — consumer inputs, outputs, tagging, and operational behavior.

## Development rules

- Preserve least-privilege inputs and never print tokens or sensitive reports.
- Validate untrusted inputs, artifact names, and paths; include traversal and failure-mode tests where relevant.
- Run the applicable tests from `.github/workflows/test.yml`. Use approved containers for local tooling rather than installing dependencies on the host.
- Update action documentation and tests with behavior changes. Version tags and releases are explicit; do not move a tag to imply that a release occurred.
- Consumers must pin reusable actions to a full commit SHA with a version comment. Mutable branch references such as `@main` are not approved for privileged workflows.
- `build-push-docker` and `publish-helm` require appropriate GHCR package permission. Helm consumers must resolve locked dependencies before packaging.
- `image-security` must not mount the Docker socket; reports are uploaded in report and blocking modes, while infrastructure failures still fail.
- `cleanup-images` is disabled pending a safety audit. Every invocation, including dry-run, fails before any API request; do not re-enable deletion without an independent audit.
- `sync-upstream` must document that pushes made with `GITHUB_TOKEN` do not trigger subsequent workflows.
- Keep reusable behavior generic and update `home-platform-docs` when action changes alter the cross-repository delivery or security flow.
