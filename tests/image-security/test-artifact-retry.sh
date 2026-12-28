#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
RUNNER_TEMP=$(mktemp -d)
export RUNNER_TEMP
export REPOSITORY="owner/repo"
export RUN_ID="123"
export RUN_ATTEMPT="1"
export GH_TOKEN="test-token"
export ARTIFACT_RETRY_BASE_DELAY="0"
export MOCK_GH_COUNT_FILE="${RUNNER_TEMP}/gh-count"
export MOCK_GH_ARGS_FILE="${RUNNER_TEMP}/gh-args"
export MOCK_GH_RESPONSE="${RUNNER_TEMP}/artifacts.json"
export MOCK_GH_PARTIAL_RESPONSE="${RUNNER_TEMP}/partial.json"
export MOCK_GH_FORBIDDEN_RESPONSE="${RUNNER_TEMP}/forbidden.json"
export MOCK_GH_EXPIRED_RESPONSE="${RUNNER_TEMP}/expired.json"
export MOCK_ARCHIVE_DIR="${RUNNER_TEMP}/archives"
export MOCK_CURL_COUNT_DIR="${RUNNER_TEMP}/curl-counts"
export MOCK_CURL_ARGS_FILE="${RUNNER_TEMP}/curl-args"
trap 'rm -rf "${RUNNER_TEMP}"' EXIT

mkdir -p "${RUNNER_TEMP}/bin" "${MOCK_ARCHIVE_DIR}" "${MOCK_CURL_COUNT_DIR}"
cat > "${RUNNER_TEMP}/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -u
[[ "$1" == "api" ]] || exit 2
count=0
if [[ -f "${MOCK_GH_COUNT_FILE}" ]]; then
  count=$(cat "${MOCK_GH_COUNT_FILE}")
fi
count=$((count + 1))
printf '%s\n' "${count}" > "${MOCK_GH_COUNT_FILE}"
printf '%s\n' "$*" >> "${MOCK_GH_ARGS_FILE}"
case "${MOCK_GH_MODE}" in
  persistent) exit 1 ;;
  transient)
    if [[ "${count}" -lt 3 ]]; then exit 1; fi
    cat "${MOCK_GH_RESPONSE}"
    ;;
  partial)
    if [[ "${count}" -eq 1 ]]; then
      cat "${MOCK_GH_PARTIAL_RESPONSE}"
    else
      cat "${MOCK_GH_RESPONSE}"
    fi
    ;;
  late-forbidden)
    if [[ "${count}" -eq 2 ]]; then
      cat "${MOCK_GH_FORBIDDEN_RESPONSE}"
    else
      cat "${MOCK_GH_RESPONSE}"
    fi
    ;;
  post-forbidden)
    if [[ "${count}" -eq 3 ]]; then
      cat "${MOCK_GH_FORBIDDEN_RESPONSE}"
    else
      cat "${MOCK_GH_RESPONSE}"
    fi
    ;;
  post-persistent-forbidden)
    if [[ "${count}" -gt 2 ]]; then
      cat "${MOCK_GH_FORBIDDEN_RESPONSE}"
    else
      cat "${MOCK_GH_RESPONSE}"
    fi
    ;;
  persistent-forbidden) cat "${MOCK_GH_FORBIDDEN_RESPONSE}" ;;
  expired) cat "${MOCK_GH_EXPIRED_RESPONSE}" ;;
  auth-error) echo 'gh: HTTP 403: forbidden' >&2; exit 1 ;;
  paginated) jq -n --slurpfile response "${MOCK_GH_RESPONSE}" '$response' ;;
  *) cat "${MOCK_GH_RESPONSE}" ;;
esac
EOF

cat > "${RUNNER_TEMP}/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -u
output=""
url=""
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    -o) output="$2"; shift 2 ;;
    -w|-H) shift 2 ;;
    http://*|https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
without_zip="${url%/zip}"
id="${without_zip##*/}"
count_file="${MOCK_CURL_COUNT_DIR}/${id}"
count=0
if [[ -f "${count_file}" ]]; then
  count=$(cat "${count_file}")
fi
count=$((count + 1))
printf '%s\n' "${count}" > "${count_file}"
printf '%s\n' "${url}" >> "${MOCK_CURL_ARGS_FILE}"
if [[ "${MOCK_CURL_MODE}" == "persistent" ]]; then
  printf '404'
  exit 0
fi
if [[ "${MOCK_CURL_MODE}" == "transient" && "${count}" -lt 3 ]]; then
  printf '404'
  exit 0
fi
if [[ "${MOCK_CURL_MODE}" == "transient-429" && "${count}" -lt 3 ]]; then
  printf '429'
  exit 0
fi
if [[ "${MOCK_CURL_MODE}" == "transient-503" && "${count}" -lt 3 ]]; then
  printf '503'
  exit 0
fi
cp "${MOCK_ARCHIVE_DIR}/${id}.zip" "${output}"
printf '200'
EOF
chmod +x "${RUNNER_TEMP}/bin/gh" "${RUNNER_TEMP}/bin/curl"
export PATH="${RUNNER_TEMP}/bin:${PATH}"

names=(
  composite-success-1
  composite-no-sbom-1
  composite-blocking-1
  composite-baseline-new-1
  composite-baseline-unexpired-1
  composite-baseline-expired-1
  composite-baseline-malformed-1
  composite-baseline-infrastructure-1
)
ids=(101 102 103 104 105 106 107 108)
printf '{"artifacts":[]}\n' > "${MOCK_GH_RESPONSE}"
for index in "${!names[@]}"; do
  name="${names[$index]}"
  id="${ids[$index]}"
  report_dir="${RUNNER_TEMP}/image-security/${name}"
  mkdir -p "${report_dir}"
  reports=(trivy.json baseline-report.json)
  if [[ "${name}" != "composite-no-sbom-1" ]]; then
    reports+=(sbom.spdx.json)
  fi
  for report in "${reports[@]}"; do
    jq -n --arg name "${name}" --arg report "${report}" \
      '{name: $name, report: $report}' > "${report_dir}/${report}"
  done
  python3 - "${report_dir}" "${MOCK_ARCHIVE_DIR}/${id}.zip" "${reports[@]}" <<'PY'
from pathlib import Path
import sys
import zipfile

report_dir = Path(sys.argv[1])
with zipfile.ZipFile(sys.argv[2], "w") as bundle:
    for name in sys.argv[3:]:
        bundle.write(report_dir / name, arcname=name)
PY
  digest="sha256:$(sha256sum "${MOCK_ARCHIVE_DIR}/${id}.zip" | awk '{print $1}')"
  created="2026-12-27T00:00:00Z"
  expires="2027-01-26T00:00:00Z"
  if [[ "${name}" == "composite-success-1" ]]; then
    created="2026-12-27T00:00:01Z"
    expires="2027-01-03T00:00:00Z" # 604799 seconds: timestamp skew regression.
  elif [[ "${name}" == "composite-blocking-1" ]]; then
    created="2026-12-27T00:00:01Z"
    expires="2027-01-26T00:00:00Z" # 2591999 seconds: timestamp skew regression.
  fi
  jq --argjson id "${id}" --arg name "${name}" --arg digest "${digest}" \
    --arg created "${created}" --arg expires "${expires}" \
    '.artifacts += [{id: $id, name: $name, digest: $digest,
      created_at: $created, expires_at: $expires, expired: false}]' \
    "${MOCK_GH_RESPONSE}" > "${RUNNER_TEMP}/response-next.json"
  mv "${RUNNER_TEMP}/response-next.json" "${MOCK_GH_RESPONSE}"
done

jq '(.artifacts |= map(select(.name != "composite-baseline-new-1")))' \
  "${MOCK_GH_RESPONSE}" > "${MOCK_GH_PARTIAL_RESPONSE}"
jq '.artifacts += [{id: 999, name: "composite-missing-reports-1",
  created_at: "2026-12-27T00:00:00Z", expires_at: "2027-01-26T00:00:00Z",
  expired: false, digest: ""}]' \
  "${MOCK_GH_RESPONSE}" > "${MOCK_GH_FORBIDDEN_RESPONSE}"
jq '(.artifacts[] | select(.name == "composite-baseline-new-1") | .expired) = true' \
  "${MOCK_GH_RESPONSE}" > "${MOCK_GH_EXPIRED_RESPONSE}"

reset_counts() {
  printf '0\n' > "${MOCK_GH_COUNT_FILE}"
  : > "${MOCK_GH_ARGS_FILE}"
  : > "${MOCK_CURL_ARGS_FILE}"
  rm -rf "${MOCK_CURL_COUNT_DIR}"
  mkdir -p "${MOCK_CURL_COUNT_DIR}"
  export MOCK_CURL_MODE="success"
}

expect_failure() {
  local status
  set +e
  bash "${ROOT}/tests/image-security/verify-workflow-artifacts.sh"
  status=$?
  set -e
  [[ "${status}" -eq 1 ]]
}

# Transient listing and per-ID download failures recover; skewed timestamps and
# every archived report are accepted only after exact content comparison.
reset_counts
export MOCK_GH_MODE="transient"
export MOCK_CURL_MODE="transient"
bash "${ROOT}/tests/image-security/verify-workflow-artifacts.sh"
[[ "$(cat "${MOCK_GH_COUNT_FILE}")" -eq 5 ]]
for id in "${ids[@]}"; do
  [[ "$(cat "${MOCK_CURL_COUNT_DIR}/${id}")" -eq 3 ]]
done
grep -q 'repos/owner/repo/actions/runs/123/artifacts?per_page=100' "${MOCK_GH_ARGS_FILE}"
grep -q 'repos/owner/repo/actions/artifacts/101/zip' "${MOCK_CURL_ARGS_FILE}"

# A successful but incomplete listing is retried.
reset_counts
export MOCK_GH_MODE="partial"
bash "${ROOT}/tests/image-security/verify-workflow-artifacts.sh"
[[ "$(cat "${MOCK_GH_COUNT_FILE}")" -eq 4 ]]

# Paginated API envelopes are normalized before current-attempt verification.
reset_counts
export MOCK_GH_MODE="paginated"
bash "${ROOT}/tests/image-security/verify-workflow-artifacts.sh"
[[ "$(cat "${MOCK_GH_COUNT_FILE}")" -eq 3 ]]

# A forbidden artifact arriving after the first clean snapshot resets acceptance.
reset_counts
export MOCK_GH_MODE="late-forbidden"
bash "${ROOT}/tests/image-security/verify-workflow-artifacts.sh"
[[ "$(cat "${MOCK_GH_COUNT_FILE}")" -eq 5 ]]

# Forbidden artifacts arriving after downloads are also detected and retried.
reset_counts
export MOCK_GH_MODE="post-forbidden"
bash "${ROOT}/tests/image-security/verify-workflow-artifacts.sh"
[[ "$(cat "${MOCK_GH_COUNT_FILE}")" -eq 4 ]]

reset_counts
export MOCK_GH_MODE="post-persistent-forbidden"
expect_failure
[[ "$(cat "${MOCK_GH_COUNT_FILE}")" -eq 7 ]]

# Persistent listing, forbidden, and expired responses fail after five attempts.
for mode in persistent persistent-forbidden expired; do
  reset_counts
  export MOCK_GH_MODE="${mode}"
  expect_failure
  [[ "$(cat "${MOCK_GH_COUNT_FILE}")" -eq 5 ]]
done

# Authorization failures are fatal rather than blindly retried.
reset_counts
export MOCK_GH_MODE="auth-error"
expect_failure
[[ "$(cat "${MOCK_GH_COUNT_FILE}")" -eq 1 ]]

# Retention above the request is rejected; shorter policy-capped retention passes.
reset_counts
jq '(.artifacts[] | select(.name == "composite-success-1") | .expires_at) = "2027-01-10T00:00:00Z"' \
  "${MOCK_GH_RESPONSE}" > "${RUNNER_TEMP}/wrong-retention.json"
export MOCK_GH_RESPONSE="${RUNNER_TEMP}/wrong-retention.json"
export MOCK_GH_MODE="success"
expect_failure
[[ "$(cat "${MOCK_GH_COUNT_FILE}")" -eq 2 ]]

# Different shortening under one alleged cap is inconsistent and must fail.
reset_counts
jq '(.artifacts[] | select(.name == "composite-success-1") | .expires_at) = "2026-12-30T00:00:00Z"
  | (.artifacts[] | select(.name == "composite-blocking-1") | .expires_at) = "2027-01-16T00:00:00Z"' \
  "${RUNNER_TEMP}/artifacts.json" > "${RUNNER_TEMP}/inconsistent-cap.json"
export MOCK_GH_RESPONSE="${RUNNER_TEMP}/inconsistent-cap.json"
expect_failure
[[ "$(cat "${MOCK_GH_COUNT_FILE}")" -eq 2 ]]

# Arbitrarily shortening only the custom artifact is also rejected.
reset_counts
jq '(.artifacts[] | select(.name == "composite-success-1") | .expires_at) = "2026-12-30T00:00:00Z"' \
  "${RUNNER_TEMP}/artifacts.json" > "${RUNNER_TEMP}/wrong-shorter.json"
export MOCK_GH_RESPONSE="${RUNNER_TEMP}/wrong-shorter.json"
expect_failure
[[ "$(cat "${MOCK_GH_COUNT_FILE}")" -eq 2 ]]

# A single consistent cap shared by both artifacts is accepted.
reset_counts
jq '(.artifacts[] | select(.name == "composite-success-1") | .expires_at) = "2026-12-30T00:00:00Z"
  | (.artifacts[] | select(.name == "composite-blocking-1") | .expires_at) = "2026-12-30T00:00:00Z"' \
  "${RUNNER_TEMP}/artifacts.json" > "${RUNNER_TEMP}/consistent-cap.json"
export MOCK_GH_RESPONSE="${RUNNER_TEMP}/consistent-cap.json"
bash "${ROOT}/tests/image-security/verify-workflow-artifacts.sh"
[[ "$(cat "${MOCK_GH_COUNT_FILE}")" -eq 3 ]]

# Rate-limit and transient server responses are retried per exact artifact ID.
for mode in transient-429 transient-503; do
  reset_counts
  export MOCK_GH_RESPONSE="${RUNNER_TEMP}/artifacts.json"
  export MOCK_GH_MODE="success"
  export MOCK_CURL_MODE="${mode}"
  bash "${ROOT}/tests/image-security/verify-workflow-artifacts.sh"
  [[ "$(cat "${MOCK_GH_COUNT_FILE}")" -eq 3 ]]
  for id in "${ids[@]}"; do
    [[ "$(cat "${MOCK_CURL_COUNT_DIR}/${id}")" -eq 3 ]]
  done
done

# Download unavailability is bounded per exact artifact ID.
reset_counts
export MOCK_GH_RESPONSE="${RUNNER_TEMP}/artifacts.json"
export MOCK_GH_MODE="success"
export MOCK_CURL_MODE="persistent"
expect_failure
[[ "$(cat "${MOCK_GH_COUNT_FILE}")" -eq 2 ]]
[[ "$(cat "${MOCK_CURL_COUNT_DIR}/101")" -eq 5 ]]

# Digest mismatches are fatal and are not retried.
reset_counts
jq '(.artifacts[] | select(.name == "composite-success-1") | .digest) = "sha256:0000000000000000000000000000000000000000000000000000000000000000"' \
  "${RUNNER_TEMP}/artifacts.json" > "${RUNNER_TEMP}/wrong-digest.json"
export MOCK_GH_RESPONSE="${RUNNER_TEMP}/wrong-digest.json"
expect_failure
[[ "$(cat "${MOCK_CURL_COUNT_DIR}/101")" -eq 1 ]]

echo "artifact availability, retention, and content retry tests passed"
