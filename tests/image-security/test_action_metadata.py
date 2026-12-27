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

    def test_hosted_matrix_retries_availability_and_checks_actual_retention(self):
        workflow = WORKFLOW.read_text(encoding="utf-8")
        verify = VERIFY_ARTIFACTS.read_text(encoding="utf-8")
        self.assertNotIn("actions/download-artifact@", workflow)
        self.assertIn("verify-workflow-artifacts.sh", workflow)
        self.assertIn("Verify artifact availability and retention with bounded retries", workflow)
        self.assertIn("for attempt in 1 2 3 4 5", verify)
        self.assertIn("604800", verify)  # Custom seven-day retention.
        self.assertIn("2592000", verify)  # Default 30-day retention.
        self.assertIn("actions: read", workflow)


if __name__ == "__main__":
    unittest.main()
