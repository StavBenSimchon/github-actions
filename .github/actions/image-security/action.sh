#!/usr/bin/env bash
# Scan a local image without mounting the Docker socket into Trivy.
set -euo pipefail

: "${IMAGE:?IMAGE is required}"
: "${ARTIFACT_NAME:?ARTIFACT_NAME is required}"
: "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"

if [[ "${RUNNER_OS:-Linux}" != "Linux" ]]; then
  echo "image-security requires a Linux runner with Linux Docker" >&2
  exit 2
fi

SEVERITY="${SEVERITY:-HIGH,CRITICAL}"
SCANNERS="${SCANNERS:-vuln,secret}"
FAIL_ON_FINDINGS="${FAIL_ON_FINDINGS:-false}"
BASELINE_FILE="${BASELINE_FILE:-}"
IGNORE_UNFIXED="${IGNORE_UNFIXED:-false}"
GENERATE_SBOM="${GENERATE_SBOM-true}"
TRIVY_IMAGE="${TRIVY_IMAGE:-aquasec/trivy@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36}"
RETENTION_DAYS="${RETENTION_DAYS:-30}"
RUNNER_TEMP="${RUNNER_TEMP:-/tmp}"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

if [[ "${GENERATE_SBOM}" != "true" && "${GENERATE_SBOM}" != "false" ]]; then
  echo "GENERATE_SBOM must be exactly true or false" >&2
  exit 2
fi

if [[ ! "${RETENTION_DAYS}" =~ ^[0-9]+$ ]]; then
  echo "RETENTION_DAYS must be an integer from 1 to 3650" >&2
  exit 2
fi
NORMALIZED_RETENTION_DAYS="${RETENTION_DAYS}"
while [[ "${#NORMALIZED_RETENTION_DAYS}" -gt 1 && "${NORMALIZED_RETENTION_DAYS}" == 0* ]]; do
  NORMALIZED_RETENTION_DAYS="${NORMALIZED_RETENTION_DAYS#0}"
done
if [[ "${#NORMALIZED_RETENTION_DAYS}" -gt 4 ]] || (( 10#${NORMALIZED_RETENTION_DAYS} < 1 || 10#${NORMALIZED_RETENTION_DAYS} > 3650 )); then
  echo "RETENTION_DAYS must be an integer from 1 to 3650" >&2
  exit 2
fi

if [[ ! "${ARTIFACT_NAME}" =~ ^[A-Za-z0-9._-]+$ || "${ARTIFACT_NAME}" == .* ]]; then
  echo "ARTIFACT_NAME must be a non-hidden name containing only letters, numbers, dots, underscores, and hyphens" >&2
  exit 2
fi

BASE_DIR="${RUNNER_TEMP}/image-security"
WORK_DIR="${BASE_DIR}/${ARTIFACT_NAME}"
CACHE_DIR="${RUNNER_TEMP}/trivy-cache"
mkdir -p "${BASE_DIR}" "${WORK_DIR}" "${CACHE_DIR}"
BASE_REAL=$(cd "${BASE_DIR}" && pwd -P)
WORK_REAL=$(cd "${WORK_DIR}" && pwd -P)
if [[ "${WORK_REAL}" != "${BASE_REAL}"/* ]]; then
  echo "ARTIFACT_NAME resolves outside the report directory" >&2
  exit 2
fi
WORK_DIR="${WORK_REAL}"

rm -f "${WORK_DIR}/image.tar" "${WORK_DIR}/trivy.json" "${WORK_DIR}/sbom.spdx.json" "${WORK_DIR}/baseline-report.json"
trap 'rm -f "${WORK_DIR}/image.tar"' EXIT

printf 'report-dir=%s\n' "${WORK_DIR}" >> "${GITHUB_OUTPUT}"
printf 'baseline-report=%s\n' "${WORK_DIR}/baseline-report.json" >> "${GITHUB_OUTPUT}"

if [[ -z "${BASELINE_FILE}" ]]; then
  cat > "${WORK_DIR}/baseline-report.json" <<'JSON'
{
  "schema_version": 1,
  "status": "disabled",
  "summary": {"high_critical": 0, "new": 0, "expired": 0, "baselined": 0, "ignored": 0},
  "findings": []
}
JSON
  {
    printf 'baseline-status=disabled\n'
    printf 'new-findings=0\nexpired-findings=0\nbaselined-findings=0\n'
  } >> "${GITHUB_OUTPUT}"
else
  # This is replaced after a successful scan. It also gives upload and
  # infrastructure-failure paths a valid, non-sensitive report.
  cat > "${WORK_DIR}/baseline-report.json" <<'JSON'
{
  "schema_version": 1,
  "status": "error",
  "error": "Security scan did not complete; baseline was not evaluated",
  "summary": {},
  "findings": []
}
JSON
  printf 'baseline-status=error\n' >> "${GITHUB_OUTPUT}"
fi

SCAN_EXIT_CODE=0
if [[ "${FAIL_ON_FINDINGS}" == "true" && -z "${BASELINE_FILE}" ]]; then
  SCAN_EXIT_CODE=1
fi

IGNORE_FLAGS=()
if [[ "${IGNORE_UNFIXED}" == "true" ]]; then
  IGNORE_FLAGS+=(--ignore-unfixed)
fi

docker save --output "${WORK_DIR}/image.tar" "${IMAGE}"

set +e
docker run --rm \
  -v "${WORK_DIR}:/artifacts" \
  -v "${CACHE_DIR}:/root/.cache" \
  "${TRIVY_IMAGE}" \
  image --input /artifacts/image.tar \
  --scanners "${SCANNERS}" \
  --severity "${SEVERITY}" \
  "${IGNORE_FLAGS[@]}" \
  --format json --output /artifacts/trivy.json \
  --exit-code "${SCAN_EXIT_CODE}"
SCAN_STATUS=$?
set -e

# Generate the SBOM even when findings made the scan fail, unless disabled.
if [[ "${GENERATE_SBOM}" == "true" ]]; then
  docker run --rm \
    -v "${WORK_DIR}:/artifacts" \
    -v "${CACHE_DIR}:/root/.cache" \
    "${TRIVY_IMAGE}" \
    image --input /artifacts/image.tar \
    --scanners vuln --format spdx-json --output /artifacts/sbom.spdx.json
fi

if [[ -n "${BASELINE_FILE}" ]]; then
  if [[ "${SCAN_STATUS}" -ne 0 ]]; then
    printf '{"schema_version":1,"status":"error","error":"Trivy scan failed with status %s; baseline was not evaluated","summary":{},"findings":[]}\n' \
      "${SCAN_STATUS}" > "${WORK_DIR}/baseline-report.json"
    printf 'baseline-status=error\n' >> "${GITHUB_OUTPUT}"
    exit "${SCAN_STATUS}"
  fi

  set +e
  python3 "${SCRIPT_DIR}/baseline.py" \
    --report "${WORK_DIR}/trivy.json" \
    --baseline "${BASELINE_FILE}" \
    --output "${WORK_DIR}/baseline-report.json"
  BASELINE_STATUS=$?
  set -e
  exit "${BASELINE_STATUS}"
fi

exit "${SCAN_STATUS}"
