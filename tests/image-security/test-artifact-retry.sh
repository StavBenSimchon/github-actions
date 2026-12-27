#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
RUNNER_TEMP=$(mktemp -d)
export RUNNER_TEMP
export REPOSITORY="owner/repo"
export RUN_ID="123"
export GH_TOKEN="test-token"
export ARTIFACT_RETRY_BASE_DELAY="0"
export MOCK_GH_COUNT_FILE="${RUNNER_TEMP}/gh-count"
export MOCK_GH_ARGS_FILE="${RUNNER_TEMP}/gh-args"
export MOCK_GH_RESPONSE="${RUNNER_TEMP}/artifacts.json"
trap 'rm -rf "${RUNNER_TEMP}"' EXIT

mkdir -p "${RUNNER_TEMP}/bin"
cat > "${RUNNER_TEMP}/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -u
count=0
if [[ -f "${MOCK_GH_COUNT_FILE}" ]]; then
  count=$(cat "${MOCK_GH_COUNT_FILE}")
fi
count=$((count + 1))
printf '%s\n' "${count}" > "${MOCK_GH_COUNT_FILE}"
printf '%s\n' "$*" >> "${MOCK_GH_ARGS_FILE}"
if [[ "${MOCK_GH_MODE}" == "persistent" ]]; then
  exit 1
fi
if [[ "${MOCK_GH_MODE}" == "transient" && "${count}" -lt 3 ]]; then
  exit 1
fi
cat "${MOCK_GH_RESPONSE}"
EOF
chmod +x "${RUNNER_TEMP}/bin/gh"
export PATH="${RUNNER_TEMP}/bin:${PATH}"

jq -n '
  def artifact($name; $expires): {
    name: $name,
    created_at: "2026-12-27T00:00:00Z",
    expires_at: $expires,
    expired: false
  };
  {artifacts: [
    artifact("composite-success"; "2027-01-03T00:00:00Z"),
    artifact("composite-blocking"; "2027-01-26T00:00:00Z"),
    artifact("composite-baseline-new"; "2027-01-26T00:00:00Z"),
    artifact("composite-baseline-unexpired"; "2027-01-26T00:00:00Z"),
    artifact("composite-baseline-expired"; "2027-01-26T00:00:00Z"),
    artifact("composite-baseline-malformed"; "2027-01-26T00:00:00Z"),
    artifact("composite-baseline-infrastructure"; "2027-01-26T00:00:00Z")
  ]}
' > "${MOCK_GH_RESPONSE}"

printf '0\n' > "${MOCK_GH_COUNT_FILE}"
: > "${MOCK_GH_ARGS_FILE}"
export MOCK_GH_MODE="transient"
bash "${ROOT}/tests/image-security/verify-workflow-artifacts.sh"
[[ "$(cat "${MOCK_GH_COUNT_FILE}")" -eq 3 ]]
grep -q 'repos/owner/repo/actions/runs/123/artifacts?per_page=100' "${MOCK_GH_ARGS_FILE}"

printf '0\n' > "${MOCK_GH_COUNT_FILE}"
export MOCK_GH_MODE="persistent"
set +e
bash "${ROOT}/tests/image-security/verify-workflow-artifacts.sh"
STATUS=$?
set -e
[[ "${STATUS}" -eq 1 ]]
[[ "$(cat "${MOCK_GH_COUNT_FILE}")" -eq 5 ]]

echo "artifact availability retry tests passed"
