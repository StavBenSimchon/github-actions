#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
RUNNER_TEMP=$(mktemp -d)
export RUNNER_TEMP
export GITHUB_OUTPUT="${RUNNER_TEMP}/github-output"
export IMAGE="image-security-fixture:test"
trap 'rm -rf "${RUNNER_TEMP}"' EXIT

: > "${GITHUB_OUTPUT}"
docker build --tag "${IMAGE}" --file "${ROOT}/tests/fixtures/Dockerfile" "${ROOT}/tests/fixtures"
docker build --tag image-security-mock-trivy:test "${ROOT}/tests/mock-trivy"
docker build --tag image-security-mock-trivy:no-sbom --build-arg MOCK_ALLOW_SBOM=false --build-arg MOCK_REPORT_KIND=vulnerability "${ROOT}/tests/mock-trivy"
docker build --tag image-security-mock-trivy:error --build-arg MOCK_SCAN_STATUS=42 "${ROOT}/tests/mock-trivy"
docker build --tag image-security-mock-trivy:secret --build-arg MOCK_REPORT_KIND=secret "${ROOT}/tests/mock-trivy"
docker build --tag image-security-mock-trivy:vulnerability --build-arg MOCK_REPORT_KIND=vulnerability "${ROOT}/tests/mock-trivy"
docker build --tag image-security-mock-trivy:malformed --build-arg MOCK_REPORT_KIND=malformed "${ROOT}/tests/mock-trivy"
docker build --tag image-security-mock-trivy:baseline-error --build-arg MOCK_REPORT_KIND=vulnerability --build-arg MOCK_SCAN_STATUS=42 "${ROOT}/tests/mock-trivy"

run_action() {
  set +e
  bash "${ROOT}/.github/actions/image-security/action.sh"
  ACTION_STATUS=$?
  set -e
}

assert_status() {
  if [[ "${ACTION_STATUS}" -ne "$1" ]]; then
    echo "Expected status $1, got ${ACTION_STATUS}" >&2
    exit 1
  fi
}

assert_baseline() {
  python3 - "$1" "$2" "$3" "$4" "$5" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    report = json.load(handle)
assert report["status"] == sys.argv[2], report
assert report["summary"]["new"] == int(sys.argv[3]), report
assert report["summary"]["expired"] == int(sys.argv[4]), report
assert report["summary"]["baselined"] == int(sys.argv[5]), report
PY
}

assert_baseline_status() {
  python3 - "$1" "$2" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    report = json.load(handle)
assert report["status"] == sys.argv[2], report
PY
}

export TRIVY_IMAGE="image-security-mock-trivy:test"
export ARTIFACT_NAME="report"
export FAIL_ON_FINDINGS="false"
unset GENERATE_SBOM
run_action
assert_status 0
test -s "${RUNNER_TEMP}/image-security/report/trivy.json"
test -s "${RUNNER_TEMP}/image-security/report/sbom.spdx.json"
assert_baseline_status "${RUNNER_TEMP}/image-security/report/baseline-report.json" disabled
test ! -e "${RUNNER_TEMP}/image-security/report/image.tar"
grep -q 'MOCK-1' "${RUNNER_TEMP}/image-security/report/trivy.json"
grep -q 'SPDX-2.3' "${RUNNER_TEMP}/image-security/report/sbom.spdx.json"

export ARTIFACT_NAME="blocking"
export FAIL_ON_FINDINGS="true"
export GENERATE_SBOM="true"
run_action
assert_status 1
test -s "${RUNNER_TEMP}/image-security/blocking/trivy.json"
test -s "${RUNNER_TEMP}/image-security/blocking/sbom.spdx.json"

export ARTIFACT_NAME="secret"
export TRIVY_IMAGE="image-security-mock-trivy:secret"
run_action
assert_status 1
grep -q 'mock-secret' "${RUNNER_TEMP}/image-security/secret/trivy.json"

export ARTIFACT_NAME="error"
export TRIVY_IMAGE="image-security-mock-trivy:error"
export FAIL_ON_FINDINGS="false"
run_action
assert_status 42

# Opting out skips SBOM generation while preserving scanning and baselines.
export ARTIFACT_NAME="no-sbom"
export TRIVY_IMAGE="image-security-mock-trivy:no-sbom"
export GENERATE_SBOM="false"
export BASELINE_FILE="${ROOT}/tests/fixtures/baseline-empty.json"
mkdir -p "${RUNNER_TEMP}/image-security/no-sbom"
printf 'stale' > "${RUNNER_TEMP}/image-security/no-sbom/sbom.spdx.json"
run_action
assert_status 1
test -s "${RUNNER_TEMP}/image-security/no-sbom/trivy.json"
test ! -e "${RUNNER_TEMP}/image-security/no-sbom/sbom.spdx.json"
assert_baseline "${RUNNER_TEMP}/image-security/no-sbom/baseline-report.json" fail 1 0 0
grep -q 'MOCK-1' "${RUNNER_TEMP}/image-security/no-sbom/trivy.json"

# Invalid values fail before image export or scanning, including explicit empty.
export IMAGE="image-security-fixture:does-not-exist"
export BASELINE_FILE=""
for GENERATE_SBOM in True FALSE 1 yes ""; do
  export GENERATE_SBOM
  export ARTIFACT_NAME="sbom-invalid"
  run_action
  assert_status 2
  test ! -e "${RUNNER_TEMP}/image-security/sbom-invalid/trivy.json"
done
export IMAGE="image-security-fixture:test"
export GENERATE_SBOM="true"
export TRIVY_IMAGE="image-security-mock-trivy:test"
for ARTIFACT_NAME in . .. .reports bad/name; do
  export ARTIFACT_NAME
  run_action
  assert_status 2
done

mkdir -p "${RUNNER_TEMP}/outside" "${RUNNER_TEMP}/image-security"
ln -s "${RUNNER_TEMP}/outside" "${RUNNER_TEMP}/image-security/link"
export ARTIFACT_NAME="link"
run_action
assert_status 2
test ! -e "${RUNNER_TEMP}/outside/image.tar"

export TRIVY_IMAGE="image-security-mock-trivy:vulnerability"
export FAIL_ON_FINDINGS="false"

export ARTIFACT_NAME="baseline-new"
export BASELINE_FILE="${ROOT}/tests/fixtures/baseline-empty.json"
run_action
assert_status 1
assert_baseline "${RUNNER_TEMP}/image-security/baseline-new/baseline-report.json" fail 1 0 0
grep -q 'MOCK-1' "${RUNNER_TEMP}/image-security/baseline-new/baseline-report.json"

export ARTIFACT_NAME="baseline-unexpired"
export BASELINE_FILE="${ROOT}/tests/fixtures/baseline-unexpired.json"
export RETENTION_DAYS="7"
run_action
assert_status 0
assert_baseline "${RUNNER_TEMP}/image-security/baseline-unexpired/baseline-report.json" pass 0 0 1
grep -q 'Reviewed fixture exception' "${RUNNER_TEMP}/image-security/baseline-unexpired/baseline-report.json"
grep -q 'security-review' "${RUNNER_TEMP}/image-security/baseline-unexpired/baseline-report.json"
export RETENTION_DAYS="30"

export ARTIFACT_NAME="baseline-expired"
export BASELINE_FILE="${ROOT}/tests/fixtures/baseline-expired.json"
run_action
assert_status 1
assert_baseline "${RUNNER_TEMP}/image-security/baseline-expired/baseline-report.json" fail 0 1 0

export ARTIFACT_NAME="baseline-malformed"
export BASELINE_FILE="${ROOT}/tests/fixtures/baseline-malformed.json"
run_action
assert_status 2
assert_baseline_status "${RUNNER_TEMP}/image-security/baseline-malformed/baseline-report.json" error

export ARTIFACT_NAME="baseline-malformed-report"
export BASELINE_FILE="${ROOT}/tests/fixtures/baseline-empty.json"
export TRIVY_IMAGE="image-security-mock-trivy:malformed"
run_action
assert_status 2
assert_baseline_status "${RUNNER_TEMP}/image-security/baseline-malformed-report/baseline-report.json" error

export ARTIFACT_NAME="baseline-infrastructure-error"
export TRIVY_IMAGE="image-security-mock-trivy:baseline-error"
run_action
assert_status 42
assert_baseline_status "${RUNNER_TEMP}/image-security/baseline-infrastructure-error/baseline-report.json" error

export BASELINE_FILE=""
export TRIVY_IMAGE="image-security-mock-trivy:vulnerability"
for RETENTION_DAYS in 0 3651 abc -1 1.5 99999; do
  export RETENTION_DAYS
  export ARTIFACT_NAME="retention-invalid"
  run_action
  assert_status 2
done
for RETENTION_DAYS in 1 3650 00030; do
  export RETENTION_DAYS
  export ARTIFACT_NAME="retention-valid-${RETENTION_DAYS}"
  run_action
  assert_status 0
done

echo "image-security action tests passed"
