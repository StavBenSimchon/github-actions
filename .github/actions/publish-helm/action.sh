#!/usr/bin/env bash
# Package the chart in helm/ and push it to the registry as an OCI chart.
set -euo pipefail

CHART_DIR="${CHART_DIR:-helm}"

if [ ! -d "$CHART_DIR" ]; then
  echo "No '${CHART_DIR}' directory found — skipping helm publish."
  exit 0
fi

CHART_NAME=$(awk '/^name:/{print $2; exit}' "$CHART_DIR/Chart.yaml")
echo "Packaging helm chart '${CHART_NAME}' from '${CHART_DIR}'"

# OCI refs must be lowercase
REPO="${GITHUB_REPOSITORY,,}"
CHART_NAME="${CHART_NAME,,}"

OUT=$(mktemp -d)
helm package "$CHART_DIR" --destination "$OUT"

echo "$TOKEN" | helm registry login "$REGISTRY" -u "$GITHUB_ACTOR" --password-stdin

for pkg in "$OUT"/*.tgz; do
  echo "Pushing $(basename "$pkg") -> oci://${REGISTRY}/${REPO}/charts"
  # First push to a brand new GHCR repo can fail with
  #   Error: failed to perform "Tag" on destination: sha256:...: not found
  # The registry accepts the manifest but does not serve it back yet
  # (propagation delay, see helm/helm#31348). The push is idempotent
  # (same content digest), so just retry.
  pushed=""
  for attempt in 1 2 3; do
    if helm push "$pkg" "oci://${REGISTRY}/${REPO}/charts"; then
      pushed=1
      break
    fi
    echo "  push attempt ${attempt} failed - retrying in ${attempt}0s"
    sleep "${attempt}0"
  done
  if [ -z "$pushed" ]; then
    echo "ERROR: could not push $(basename "$pkg") after 3 attempts" >&2
    exit 1
  fi
done
