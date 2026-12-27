# github-actions

My own reusable GitHub Actions. Use them in any repo:

```yaml
uses: StavBenSimchon/github-actions/.github/actions/build-push-docker@<commit-sha>
```

## Actions

Pin every consumed action to a full commit SHA and keep the version tag in a comment. Semantic version tags are provided for releases, but mutable branch references such as `main` should not be used by privileged workflows.

## Platform context

See the canonical [Home Platform Architecture](https://github.com/StavBenSimchon/home-platform-docs/blob/main/ARCHITECTURE.md), [Delivery Flow](https://github.com/StavBenSimchon/home-platform-docs/blob/main/docs/delivery-flow.md), and [Security Boundaries](https://github.com/StavBenSimchon/home-platform-docs/blob/main/docs/security-boundaries.md). Contributor and AI-agent guidance is in [AGENTS.md](AGENTS.md).

### `image-security`

Exports a local image, scans it with Trivy without mounting the Docker socket, generates an SPDX SBOM, and uploads both JSON reports. The image archive is deleted automatically. It requires a **Linux runner with Linux Docker**; other runner operating systems are rejected explicitly.

| input | default | what |
|---|---|---|
| `image` | — | local image reference to scan |
| `artifact-name` | — | artifact and report directory name |
| `severity` | `HIGH,CRITICAL` | vulnerability severities to report |
| `fail-on-findings` | `false` | return a failing status for matching vulnerabilities or exposed secrets |
| `scanners` | `vuln,secret` | Trivy scanners to enable |
| `ignore-unfixed` | `false` | exclude findings without a fixed version |
| `upload-artifact` | `true` | upload `trivy.json` and `sbom.spdx.json` |
| `trivy-image` | digest-pinned Trivy | override for controlled testing |

```yaml
- uses: StavBenSimchon/github-actions/.github/actions/image-security@<commit-sha> # v0.1.0
  with:
    image: my-app:ci
    artifact-name: my-app-security
    fail-on-findings: "false" # Enable after triaging the baseline.
```

The action outputs `report-dir`. Reports are uploaded even when blocking mode rejects the image. Infrastructure failures still fail the action. Artifact names must be non-hidden and cannot traverse outside the report directory; missing reports fail the upload step.

### `build-push-docker`

Builds a Docker image and pushes it to GHCR.

| input | default | what |
|---|---|---|
| `token` | — | `${{ github.token }}` (needs `packages: write`) |
| `image-name` | repo name | image name under `ghcr.io/<owner>/` |
| `dockerfile` | `Dockerfile` | path to Dockerfile |
| `context` | `.` | build context |
| `target` | `""` | multi-stage target (e.g. `web`) |
| `platforms` | `""` | comma separated platforms, e.g. `linux/amd64,linux/arm64` (empty = native only) |
| `extra-tags` | `""` | comma separated extra tags |
| `registry` | `ghcr.io` | registry |

Tags pushed automatically: `sha-<short>`, `latest` (on default branch), `vX.Y.Z` + `X.Y.Z` (on git tags).
Old versions are **not** pruned here — run [`cleanup-images`](#cleanup-images) on a schedule.

### `publish-helm`

If a `helm/` directory exists (containing `Chart.yaml`), packages the chart and
pushes it to `oci://ghcr.io/<owner>/<repo>/charts` (i.e. the chart package ends up
at `ghcr.io/<owner>/<repo>/charts/<chart-name>`). If there is no `helm/`
directory the action does nothing (safe to use in every repo).
Old chart versions are **not** pruned here — run [`cleanup-images`](#cleanup-images) on a schedule.

| input | default | what |
|---|---|---|
| `token` | — | `${{ github.token }}` (needs `packages: write`) |
| `chart-dir` | `helm` | directory with `Chart.yaml` |
| `registry` | `ghcr.io` | registry |

Note: the action runs plain `helm package`. Run `helm dependency build <chart-dir>`
first when a `Chart.lock` is present so publishing uses the same locked dependencies as CI.

### `cleanup-images`

Prunes old versions of GHCR packages (container images **and** OCI helm charts —
both are "container" packages to the REST API). Keeps the newest `keep`
**non-release** versions of each package; versions tagged `v...` are never
deleted. Best-effort: cleanup never fails the caller.

| input | default | what |
|---|---|---|
| `token` | — | `${{ github.token }}` (needs `packages: write`) |
| `cleanup-token` | `""` | optional PAT (`read:packages` + `delete:packages`) for pruning |
| `packages` | — | comma separated package names under `ghcr.io/<owner>/` |
| `keep` | `3` | how many newest non-release top-level versions to keep (`0` = delete the whole package) |
| `dry-run` | `0` | `1` = only list what would be deleted |

Multi-arch aware: a manifest index counts as one artifact and its platform
manifests are only deleted together with it, so pruning can never break a
retained tag.

## Usage example

```yaml
name: Publish to GHCR
on:
  push:
    branches: [main]
    tags: ["v*"]

permissions:
  contents: read
  packages: write

jobs:
  image:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: StavBenSimchon/github-actions/.github/actions/build-push-docker@<commit-sha>
        with:
          token: ${{ github.token }}

  helm:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - run: helm dependency build helm   # when Chart.lock is present
      - uses: StavBenSimchon/github-actions/.github/actions/publish-helm@<commit-sha>
        with:
          token: ${{ github.token }}
```

Cleanup on a schedule:

```yaml
name: Cleanup Images & Charts
on:
  schedule:
    - cron: "0 3 * * 1"
  workflow_dispatch:

permissions:
  contents: read
  packages: write

jobs:
  cleanup:
    runs-on: ubuntu-latest
    steps:
      - uses: StavBenSimchon/github-actions/.github/actions/cleanup-images@<commit-sha>
        with:
          token: ${{ github.token }}
          cleanup-token: ${{ secrets.GHCR_CLEANUP_TOKEN }}   # optional
          packages: my-app,my-app/backend,my-app/charts/my-app
          keep: "3"
```

### `sync-upstream`

Merges an upstream repo's branch into this repo and pushes. No-op when already
up to date. Fails loudly on merge conflicts (and aborts, so your branch stays
clean).

| input | default | what |
|---|---|---|
| `token` | — | `${{ github.token }}` (needs `contents: write`) |
| `upstream-repo` | — | e.g. `themrsami/scribd-downloader` |
| `branch` | `main` | branch to sync |

Notes:
- Pushes made with `github.token` do **not** trigger other workflows (GitHub
  blocks that to prevent loops). Pass a PAT as `token` if the sync push should
  also run your publish CI.
- Use `actions/checkout` with `fetch-depth: 0` (the action also unshallows by
  itself, belt and suspenders).

```yaml
on:
  schedule:
    - cron: "0 6 * * 1"   # Mondays 06:00 UTC
  workflow_dispatch:

permissions:
  contents: write

jobs:
  sync:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          ref: main
          fetch-depth: 0
      - uses: StavBenSimchon/github-actions/.github/actions/sync-upstream@<commit-sha>
        with:
          token: ${{ github.token }}
          upstream-repo: themrsami/scribd-downloader
          branch: main
```

## Notes

- **Pruning and user-owned packages**: `GITHUB_TOKEN` can delete versions of
  packages the workflow published, but for user-owned (not org) packages it may
  get 403. If you see `WARN: cannot delete`, create a classic PAT with
  `read:packages` + `delete:packages` and pass it as `cleanup-token`. Pruning
  is best-effort and never fails the build.
- **Helm** is preinstalled on `ubuntu-latest` runners.
