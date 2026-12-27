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
docker build --tag image-security-mock-trivy:error --build-arg MOCK_SCAN_STATUS=42 "${ROOT}/tests/mock-trivy"
docker build --tag image-security-mock-trivy:secret --build-arg MOCK_REPORT_KIND=secret "${ROOT}/tests/mock-trivy"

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

export TRIVY_IMAGE="image-security-mock-trivy:test"
export ARTIFACT_NAME="report"
export FAIL_ON_FINDINGS="false"
run_action
assert_status 0
test -s "${RUNNER_TEMP}/image-security/report/trivy.json"
test -s "${RUNNER_TEMP}/image-security/report/sbom.spdx.json"
test ! -e "${RUNNER_TEMP}/image-security/report/image.tar"
grep -q 'MOCK-1' "${RUNNER_TEMP}/image-security/report/trivy.json"
grep -q 'SPDX-2.3' "${RUNNER_TEMP}/image-security/report/sbom.spdx.json"

export ARTIFACT_NAME="blocking"
export FAIL_ON_FINDINGS="true"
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

echo "image-security action tests passed"
