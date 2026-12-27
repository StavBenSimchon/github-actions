"""Metadata contract tests for image-security artifact retention."""

from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]
ACTION = ROOT / ".github" / "actions" / "image-security" / "action.yml"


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


if __name__ == "__main__":
    unittest.main()
