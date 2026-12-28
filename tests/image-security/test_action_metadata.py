"""Metadata contract tests for image-security artifact retention."""

from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]
ACTION = ROOT / ".github" / "actions" / "image-security" / "action.yml"
WORKFLOW = ROOT / ".github" / "workflows" / "test.yml"
VERIFY_ARTIFACTS = ROOT / "tests" / "image-security" / "verify-workflow-artifacts.sh"


class ImageSecurityMetadataTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.document = ACTION.read_text(encoding="utf-8")

    def test_retention_days_input_default_and_range(self):
        block = self.document.split("  retention-days:\n", 1)[1].split(
            "\n  trivy-image:", 1
        )[0]
        self.assertIn('default: "30"', block)
        self.assertIn("required: false", block)
        self.assertIn("1 to 3650", block)

    def test_retention_days_is_forwarded_to_security_and_upload_steps(self):
        self.assertIn(
            "RETENTION_DAYS: ${{ inputs.retention-days }}", self.document
        )
        upload = self.document.split("uses: actions/upload-artifact@", 1)[1]
        self.assertIn("retention-days: ${{ inputs.retention-days }}", upload)

    def test_generate_sbom_input_default_and_forwarding(self):
        block = self.document.split("  generate-sbom:\n", 1)[1].split(
            "\n  upload-artifact:", 1
        )[0]
        self.assertIn('default: "true"', block)
        self.assertIn("required: false", block)
        self.assertIn("exactly true or false", block)
        self.assertIn(
            "GENERATE_SBOM: ${{ inputs.generate-sbom }}", self.document
        )

    def test_generate_sbom_controls_verification_and_upload_paths(self):
        verify = self.document.split("id: verify-reports", 1)[1].split(
            "    - name: Upload security reports\n", 1
        )[0]
        self.assertIn("GENERATE_SBOM: ${{ inputs.generate-sbom }}", verify)
        self.assertIn('if [[ "${GENERATE_SBOM}" == "true" ]]', verify)
        self.assertIn("reports+=(sbom.spdx.json)", verify)

        with_sbom, without_sbom = self.document.split(
            "    - name: Upload security reports without SBOM\n", 1
        )
        self.assertIn("inputs.generate-sbom == 'true'", with_sbom)
        self.assertIn("/sbom.spdx.json", with_sbom)
        self.assertIn("inputs.generate-sbom == 'false'", without_sbom)
        self.assertNotIn("/sbom.spdx.json", without_sbom)
        self.assertIn("/trivy.json", without_sbom)
        self.assertIn("/baseline-report.json", without_sbom)

    def test_hosted_matrix_verifies_current_attempt_artifacts(self):
        workflow = WORKFLOW.read_text(encoding="utf-8")
        verify = VERIFY_ARTIFACTS.read_text(encoding="utf-8")
        self.assertIn("verify-workflow-artifacts.sh", workflow)
        self.assertIn("Verify artifact availability and retention with bounded retries", workflow)
        self.assertIn("RUN_ATTEMPT: ${{ github.run_attempt }}", workflow)
        self.assertIn('retention-days: "7"', workflow)
        self.assertIn('generate-sbom: "false"', workflow)
        self.assertIn('generate-sbom: "yes"', workflow)
        self.assertIn("composite-no-sbom${suffix}", verify)
        self.assertIn("composite-invalid-sbom${suffix}", verify)
        self.assertIn("expected_reports=(trivy.json baseline-report.json)", verify)
        self.assertIn('test ! -e "${extracted}/sbom.spdx.json"', verify)
        self.assertIn("github.run_attempt", workflow)
        self.assertIn("clean_snapshots", verify)
        self.assertIn("--paginate", verify)
        self.assertIn("HTTP (401|403|410)", verify)
        self.assertIn("for attempt in 1 2 3 4 5", verify)
        self.assertIn("604800", verify)  # Requested custom seven-day retention.
        self.assertIn("2592000", verify)  # Requested default 30-day retention.
        self.assertIn("$custom_expected", verify)
        self.assertIn("$default_expected", verify)
        self.assertIn("post_clean", verify)
        self.assertIn("404|000|429|500|502|503|504", verify)
        self.assertIn("86400 - 300", verify)
        self.assertIn("/zip", verify)
        self.assertIn("cmp ", verify)
        self.assertIn("actions: read", workflow)


if __name__ == "__main__":
    unittest.main()
