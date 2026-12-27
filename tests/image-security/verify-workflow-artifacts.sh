#!/usr/bin/env bash
# Verify hosted artifact availability and retention without immediate downloads.
set -euo pipefail

: "${RUNNER_TEMP:?RUNNER_TEMP is required}"
: "${REPOSITORY:?REPOSITORY is required}"
: "${RUN_ID:?RUN_ID is required}"
: "${GH_TOKEN:?GH_TOKEN is required}"

RETRY_BASE_DELAY="${ARTIFACT_RETRY_BASE_DELAY:-2}"
artifacts="${RUNNER_TEMP}/workflow-artifacts.json"
expected=(
  composite-success
  composite-blocking
  composite-baseline-new
  composite-baseline-unexpired
  composite-baseline-expired
  composite-baseline-malformed
  composite-baseline-infrastructure
)
missing=1
for attempt in 1 2 3 4 5; do
  missing=0
  if ! gh api "repos/${REPOSITORY}/actions/runs/${RUN_ID}/artifacts?per_page=100" > "${artifacts}"; then
    missing=1
  else
    for name in "${expected[@]}"; do
      if ! jq -e --arg name "${name}" \
        '(.artifacts // []) | any(.[]; .name == $name and (.expired | not))' \
        "${artifacts}" >/dev/null; then
        missing=1
      fi
    done
  fi
  if [[ "${missing}" -eq 0 ]]; then
    break
  fi
  if [[ "${attempt}" -lt 5 ]]; then
    sleep $((attempt * RETRY_BASE_DELAY))
  fi
done
test "${missing}" -eq 0

# Custom retention is seven days; the action default is 30 days.
jq -e '(.artifacts // []) | any(.[];
  .name == "composite-success" and
  ((.expires_at | fromdateiso8601) - (.created_at | fromdateiso8601) == 604800))' \
  "${artifacts}" >/dev/null
jq -e '(.artifacts // []) | any(.[];
  .name == "composite-blocking" and
  ((.expires_at | fromdateiso8601) - (.created_at | fromdateiso8601) == 2592000))' \
  "${artifacts}" >/dev/null

# Failed validation and incomplete reports must not produce artifacts.
jq -e '(.artifacts // []) | all(.[];
  .name != "composite-missing-reports" and .name != "composite-invalid-retention")' \
  "${artifacts}" >/dev/null
