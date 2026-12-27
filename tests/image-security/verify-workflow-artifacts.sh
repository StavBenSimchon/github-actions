#!/usr/bin/env bash
# Verify current-attempt artifact availability, retention, and archived content.
set -euo pipefail

: "${RUNNER_TEMP:?RUNNER_TEMP is required}"
: "${REPOSITORY:?REPOSITORY is required}"
: "${RUN_ID:?RUN_ID is required}"
: "${RUN_ATTEMPT:?RUN_ATTEMPT is required}"
: "${GH_TOKEN:?GH_TOKEN is required}"
[[ "${RUN_ID}" =~ ^[0-9]+$ ]]
[[ "${RUN_ATTEMPT}" =~ ^[0-9]+$ ]]

RETRY_BASE_DELAY="${ARTIFACT_RETRY_BASE_DELAY:-2}"
suffix="-${RUN_ATTEMPT}"
expected=(
  "composite-success${suffix}"
  "composite-blocking${suffix}"
  "composite-baseline-new${suffix}"
  "composite-baseline-unexpired${suffix}"
  "composite-baseline-expired${suffix}"
  "composite-baseline-malformed${suffix}"
  "composite-baseline-infrastructure${suffix}"
)
forbidden=(
  "composite-missing-reports${suffix}"
  "composite-invalid-retention${suffix}"
)
artifacts="${RUNNER_TEMP}/workflow-artifacts-${RUN_ATTEMPT}.json"
pages="${RUNNER_TEMP}/workflow-artifact-pages-${RUN_ATTEMPT}.json"
error_log="${RUNNER_TEMP}/workflow-artifact-error-${RUN_ATTEMPT}.log"
clean_snapshots=0

# Require two consecutive complete snapshots. This covers partial availability
# and gives late forbidden artifacts an opportunity to appear before acceptance.
for attempt in 1 2 3 4 5; do
  clean=false
  if gh api "repos/${REPOSITORY}/actions/runs/${RUN_ID}/artifacts?per_page=100" \
    --paginate --slurp > "${pages}" 2> "${error_log}"; then
    jq 'if type == "array" then {artifacts: [.[].artifacts[]?]} else . end' \
      "${pages}" > "${artifacts}"
    clean=true
    for name in "${expected[@]}"; do
      if ! jq -e --arg name "${name}" \
        '(.artifacts // []) | any(.[]; .name == $name and (.expired | not))' \
        "${artifacts}" >/dev/null; then
        clean=false
      fi
    done
    for name in "${forbidden[@]}"; do
      if ! jq -e --arg name "${name}" \
        '(.artifacts // []) | all(.[]; .name != $name)' \
        "${artifacts}" >/dev/null; then
        clean=false
      fi
    done
  else
    if grep -Eq 'HTTP (401|403|410)([ :]|$)' "${error_log}"; then
      echo "Artifact listing failed with an authorization or expiry error" >&2
      exit 1
    fi
  fi
  if [[ "${clean}" == true ]]; then
    clean_snapshots=$((clean_snapshots + 1))
  else
    clean_snapshots=0
  fi
  if [[ "${clean_snapshots}" -ge 2 ]]; then
    break
  fi
  if [[ "${attempt}" -lt 5 ]]; then
    sleep $((attempt * RETRY_BASE_DELAY))
  fi
done
test "${clean_snapshots}" -ge 2

# Requests can be capped by repository/organization policy, so verify effective
# retention is between one day and the requested value. Allow five minutes for
# upload/finalization and independent timestamp rounding. Requested 7/30-day
# inputs are asserted separately in action metadata and the consumer workflow.
jq -e \
  --arg success_name "composite-success${suffix}" \
  --arg blocking_name "composite-blocking${suffix}" '
  def retention_within_request($name; $requested):
    select(.name == $name)
    | ((.expires_at | fromdateiso8601) - (.created_at | fromdateiso8601)) as $actual
    | ($actual >= (86400 - 300) and $actual <= ($requested + 300));
  (.artifacts // [])
  | any(.[]; retention_within_request($success_name; 604800))
    and any(.[]; retention_within_request($blocking_name; 2592000))
' "${artifacts}" >/dev/null

# Download by the exact IDs from the accepted current-attempt snapshot. Retry
# only unavailable endpoints; authorization, expiry, digest, and content errors
# remain fatal. Compare every archived report with its local composite output.
download_root="${RUNNER_TEMP}/artifact-verification-${RUN_ATTEMPT}"
rm -rf "${download_root}"
mkdir -p "${download_root}"
for name in "${expected[@]}"; do
  id=$(jq -r --arg name "${name}" \
    '.artifacts[] | select(.name == $name) | .id' "${artifacts}")
  [[ "${id}" =~ ^[0-9]+$ ]]
  expected_digest=$(jq -r --arg name "${name}" \
    '.artifacts[] | select(.name == $name) | .digest // ""' "${artifacts}")
  archive="${download_root}/${id}.zip"
  extracted="${download_root}/${id}"
  downloaded=false
  for attempt in 1 2 3 4 5; do
    if ! status=$(curl -sS -L --proto-redir =https -o "${archive}" -w "%{http_code}" \
      -H "Authorization: Bearer ${GH_TOKEN}" \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      "https://api.github.com/repos/${REPOSITORY}/actions/artifacts/${id}/zip"); then
      status="000"
    fi
    if [[ "${status}" == "200" ]]; then
      downloaded=true
      break
    fi
    if [[ "${status}" != "404" && "${status}" != "000" ]]; then
      echo "Artifact download failed for ${name} with HTTP ${status}" >&2
      exit 1
    fi
    if [[ "${attempt}" -lt 5 ]]; then
      sleep $((attempt * RETRY_BASE_DELAY))
    fi
  done
  test "${downloaded}" == true

  if [[ -n "${expected_digest}" ]]; then
    [[ "${expected_digest}" =~ ^sha256:[0-9a-f]{64}$ ]]
    actual_digest="sha256:$(sha256sum "${archive}" | awk '{print $1}')"
    if [[ "${actual_digest}" != "${expected_digest}" ]]; then
      echo "Artifact digest mismatch for ${name}" >&2
      exit 1
    fi
  fi

  mkdir -p "${extracted}"
  python3 - "${archive}" "${extracted}" <<'PY'
from pathlib import Path
import sys
import zipfile

archive, destination = sys.argv[1:]
expected = {"trivy.json", "sbom.spdx.json", "baseline-report.json"}
with zipfile.ZipFile(archive) as bundle:
    if set(bundle.namelist()) != expected:
        raise SystemExit("artifact must contain exactly the three reports at its root")
    for name in expected:
        bundle.extract(name, Path(destination))
PY

  report_dir="${RUNNER_TEMP}/image-security/${name}"
  for report in trivy.json sbom.spdx.json baseline-report.json; do
    test -s "${extracted}/${report}"
    jq -e . "${extracted}/${report}" >/dev/null
    cmp "${extracted}/${report}" "${report_dir}/${report}"
  done
done

rm -rf "${download_root}"
