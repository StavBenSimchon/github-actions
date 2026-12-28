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

Exports a local image, scans it with Trivy without mounting the Docker socket, generates an SPDX SBOM by default, and uploads JSON reports. The image archive is deleted automatically. It requires a **Linux runner with Linux Docker**; other runner operating systems are rejected explicitly. Baseline evaluation also requires `python3` on the runner (available on GitHub-hosted Ubuntu runners).

| input | default | what |
|---|---|---|
| `image` | — | local image reference to scan |
| `artifact-name` | — | artifact and report directory name |
| `severity` | `HIGH,CRITICAL` | vulnerability severities to report |
| `fail-on-findings` | `false` | return a failing status for matching vulnerabilities or exposed secrets when no baseline is supplied |
| `baseline-file` | `""` | optional reviewed baseline JSON; enables new/expired HIGH/CRITICAL enforcement |
| `scanners` | `vuln,secret` | Trivy scanners to enable |
| `ignore-unfixed` | `false` | exclude vulnerabilities without a fixed version |
| `generate-sbom` | `true` | generate and upload `sbom.spdx.json`; exactly `true` or `false` |
| `upload-artifact` | `true` | upload `trivy.json` and `baseline-report.json`, plus `sbom.spdx.json` when enabled |
| `retention-days` | `30` | uploaded artifact retention in days; integer from `1` to `3650` |
| `trivy-image` | digest-pinned Trivy | override for controlled testing |

| output | what |
|---|---|
| `report-dir` | directory containing the security reports; includes the SBOM only when enabled |
| `baseline-report` | path to the sanitized baseline evaluation report |
| `baseline-status` | `pass`, `fail`, `disabled`, or `error` |
| `new-findings` | number of new HIGH/CRITICAL findings; empty if evaluation did not run |
| `expired-findings` | number of expired HIGH/CRITICAL findings; empty if evaluation did not run |
| `baselined-findings` | number of unexpired reviewed findings; empty if evaluation did not run |

`retention-days` is validated as an integer from `1` through `3650` and forwarded to `actions/upload-artifact`; invalid values fail before scanning. It does not change local report or baseline retention behavior.

`generate-sbom` accepts exactly the lowercase strings `true` and `false`; any other value, including an explicitly empty value, fails before image export or scanning. When unset, it defaults to `true` and preserves SBOM creation and upload. When `false`, no SBOM command runs, no SBOM file is created or output, and artifact upload contains only `trivy.json` and `baseline-report.json`. Trivy vulnerability scanning and baseline evaluation are unchanged in both modes.

Without `baseline-file`, `fail-on-findings` behaves exactly as before and the baseline report has status `disabled`. Supplying a baseline takes precedence over `fail-on-findings`: Trivy's finding exit is disabled and the action fails only for **new** or **expired** HIGH/CRITICAL vulnerabilities, secrets, or misconfigurations. Lower-severity findings remain in `trivy.json` but do not block baseline mode. Unexpired baselined findings are reported with their review metadata and do not block. Malformed baseline/report JSON and infrastructure failures still fail; an infrastructure exit status is preserved rather than misreported as a finding.

```yaml
# Existing behavior: no baseline supplied.
- uses: StavBenSimchon/github-actions/.github/actions/image-security@<commit-sha> # v0.1.0
  with:
    image: my-app:ci
    artifact-name: my-app-security
    fail-on-findings: "false"

# Opt-in reviewed baseline enforcement.
- uses: StavBenSimchon/github-actions/.github/actions/image-security@<commit-sha> # <version-tag>
  with:
    image: my-app:ci
    artifact-name: my-app-security-reviewed
    baseline-file: .github/security-baseline.json
    retention-days: "14" # Optional; defaults to 30. Valid range: 1-3650.

# Scan and evaluate reports without generating or uploading an SBOM.
- uses: StavBenSimchon/github-actions/.github/actions/image-security@<commit-sha> # <version-tag>
  with:
    image: my-app:ci
    artifact-name: my-app-security-no-sbom
    generate-sbom: "false"
```

#### Baseline schema

The versioned schema is [`baseline.schema.json`](.github/actions/image-security/baseline.schema.json). `expires` is an inclusive UTC date (`YYYY-MM-DD`); a finding becomes expired after that date. `fingerprint` is the matching identity, while optional `id` is only a human-readable review label. Duplicate fingerprints, unknown fields, missing review metadata, and invalid dates are rejected.

```json
{
  "version": 1,
  "findings": [
    {
      "fingerprint": "sha256:0000000000000000000000000000000000000000000000000000000000000000",
      "id": "review-123",
      "reason": "Reviewed and accepted until remediation",
      "owner": "security-team",
      "issue": "https://example.invalid/issues/123",
      "expires": "2027-12-31"
    }
  ]
}
```

Fingerprints are SHA-256 hashes (prefixed with `sha256:`) of compact, key-sorted UTF-8 JSON identities:

- vulnerability: `type`, `id` (`VulnerabilityID`), `target` (`Target`), `package` (`PkgName`), and `version` (`InstalledVersion`);
- secret: `type`, `id` (`RuleID`), `target`, `start_line` (`StartLine`), `end_line` (`EndLine`), and `occurrence` (a domain-separated SHA-256 of `Match`, falling back to `Code`);
- misconfiguration: `type`, `id` (`ID`), `target`, `avd_id` (`AVDID`), `query` (`Query`), `resource`, `provider`, `service`, `start_line`, and `end_line` (from `IacMetadata`, with line fallback to `CauseMetadata`).

The simplest way to onboard is to run once with an empty baseline, then copy each reviewed fingerprint from `baseline-report.json` into the consumer-owned baseline. The evaluation report never copies secret `Code`, `Match`, or their occurrence digest. Credential rotation therefore produces a new fingerprint. Secrets without `Match`/`Code`, and misconfigurations without resource or line metadata, have `baselinable: false` and always remain new/blocking rather than risking a shared exception. All enabled reports must be present and non-empty before upload; incomplete artifacts are rejected and are not uploaded. Artifact names must be non-hidden and cannot traverse outside the report directory.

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
Old versions are **not** pruned here. Automatic cleanup is disabled pending a safety audit; do not run `cleanup-images`.

### `publish-helm`

If a `helm/` directory exists (containing `Chart.yaml`), packages the chart and
pushes it to `oci://ghcr.io/<owner>/<repo>/charts` (i.e. the chart package ends up
at `ghcr.io/<owner>/<repo>/charts/<chart-name>`). If there is no `helm/`
directory the action does nothing (safe to use in every repo).
Old chart versions are **not** pruned here. Automatic cleanup is disabled pending a safety audit; do not run `cleanup-images`.

| input | default | what |
|---|---|---|
| `token` | — | `${{ github.token }}` (needs `packages: write`) |
| `chart-dir` | `helm` | directory with `Chart.yaml` |
| `registry` | `ghcr.io` | registry |

Note: the action runs plain `helm package`. Run `helm dependency build <chart-dir>`
first when a `Chart.lock` is present so publishing uses the same locked dependencies as CI.

### `cleanup-images`

> **Automatic deletion disabled pending safety audit. Do not use or integrate this action.**

Every invocation exits with status 1 and the error `automatic deletion disabled
pending safety audit` **before any API request**. This includes `dry-run`: the
previous graph and duplicate-record handling is not considered safe for either
deletion or read-only reporting, so no deletion plan is produced.

The executable graph, registry, reporting, and deletion implementation has been
removed. Legacy input names remain optional and ignored only to avoid breaking
workflow validation; tokens are not forwarded and there are no outputs. Keep
existing scheduled workflows disabled (for example with `if: false`) until an
independently audited replacement is available.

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

Cleanup on a schedule is **disabled**. Keep existing workflows disabled with
`if: false`. `dry-run: "1"` is only defense-in-depth and does not make the
current action safe: dry-run also fails before any API request. Do not re-enable
cleanup until an independently audited replacement is available.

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

- **Helm** is preinstalled on `ubuntu-latest` runners.
