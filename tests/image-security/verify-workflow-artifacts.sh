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
  "composite-no-sbom${suffix}"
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
  "composite-invalid-sbom${suffix}"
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

# Infer one effective cap from the 30-day artifact, then check both artifacts
# against min(requested, cap). This rejects inconsistent arbitrary shortening
# while allowing a shared repository/organization cap. Allow five minutes for
# upload/finalization and independent timestamp rounding. Requested 7/30-day
# inputs are asserted separately in action metadata and the consumer workflow.
jq -e \
  --arg success_name "composite-success${suffix}" \
  --arg blocking_name "composite-blocking${suffix}" '
  def actual_retention($name):
    (.artifacts // []) | map(select(.name == $name)) | .[0]
    | ((.expires_at | fromdateiso8601) - (.created_at | fromdateiso8601));
  actual_retention($blocking_name) as $default_actual
  | actual_retention($success_name) as $custom_actual
  | (if $default_actual < (2592000 - 300) then $default_actual else 2592000 end) as $cap
  | (if 604800 < $cap then 604800 else $cap end) as $custom_expected
  | (if 2592000 < $cap then 2592000 else $cap end) as $default_expected
  | ($cap >= (86400 - 300)
      and $custom_actual >= ($custom_expected - 300)
      and $custom_actual <= ($custom_expected + 300)
      and $default_actual >= ($default_expected - 300)
      and $default_actual <= ($default_expected + 300))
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
    case "${status}" in
      200)
        downloaded=true
        break
        ;;
      404|000|429|500|502|503|504)
        # Bounded retry for transient availability/rate-limit responses.
        ;;
      *)
        echo "Artifact download failed for ${name} with HTTP ${status}" >&2
        exit 1
        ;;
    esac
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
  expected_reports=(trivy.json baseline-report.json)
  if [[ "${name}" != "composite-no-sbom${suffix}" ]]; then
    expected_reports+=(sbom.spdx.json)
  fi
  python3 - "${archive}" "${extracted}" "${expected_reports[@]}" <<'PY'
from pathlib import Path
import sys
import zipfile

archive, destination, *reports = sys.argv[1:]
expected = set(reports)
with zipfile.ZipFile(archive) as bundle:
    if set(bundle.namelist()) != expected:
        raise SystemExit(f"artifact reports do not match expected set: {sorted(expected)}")
    for name in expected:
        bundle.extract(name, Path(destination))
PY

  report_dir="${RUNNER_TEMP}/image-security/${name}"
  for report in "${expected_reports[@]}"; do
    test -s "${extracted}/${report}"
    jq -e . "${extracted}/${report}" >/dev/null
    cmp "${extracted}/${report}" "${report_dir}/${report}"
  done
  if [[ "${name}" == "composite-no-sbom${suffix}" ]]; then
    test ! -e "${extracted}/sbom.spdx.json"
    test ! -e "${report_dir}/sbom.spdx.json"
  fi
done

# Re-check after downloads so a forbidden artifact that becomes visible after
# the initial snapshots cannot be accepted. Use one final clean snapshot.
post_clean=false
for attempt in 1 2 3 4 5; do
  post_clean=false
  if gh api "repos/${REPOSITORY}/actions/runs/${RUN_ID}/artifacts?per_page=100" \
    --paginate --slurp > "${pages}" 2> "${error_log}"; then
    jq 'if type == "array" then {artifacts: [.[].artifacts[]?]} else . end' \
      "${pages}" > "${artifacts}"
    post_clean=true
    for name in "${expected[@]}"; do
      if ! jq -e --arg name "${name}" \
        '(.artifacts // []) | any(.[]; .name == $name and (.expired | not))' \
        "${artifacts}" >/dev/null; then
        post_clean=false
      fi
    done
    for name in "${forbidden[@]}"; do
      if ! jq -e --arg name "${name}" \
        '(.artifacts // []) | all(.[]; .name != $name)' \
        "${artifacts}" >/dev/null; then
        post_clean=false
      fi
    done
  else
    if grep -Eq 'HTTP (401|403|410)([ :]|$)' "${error_log}"; then
      echo "Artifact listing failed with an authorization or expiry error" >&2
      exit 1
    fi
  fi
  if [[ "${post_clean}" == true ]]; then
    break
  fi
  if [[ "${attempt}" -lt 5 ]]; then
    sleep $((attempt * RETRY_BASE_DELAY))
  fi
done
test "${post_clean}" == true

rm -rf "${download_root}"
