"""Safety tests for the disabled cleanup-images action."""

import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest

from mock_ghcr import make_server


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / ".github" / "actions" / "cleanup-images" / "action.sh"
ACTION = ROOT / ".github" / "actions" / "cleanup-images" / "action.yml"
ERROR = "automatic deletion disabled pending safety audit"


class CleanupDisabledTest(unittest.TestCase):
    def setUp(self):
        self.server = make_server()
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.thread.join, 5)
        self.addCleanup(self.server.shutdown)
        self.temporary_directory = tempfile.TemporaryDirectory()
        self.directory = Path(self.temporary_directory.name)
        self.addCleanup(self.temporary_directory.cleanup)

    def run_action(self, **overrides):
        github_output = self.directory / "github-output"
        github_output.write_text("", encoding="utf-8")
        endpoint = f"http://127.0.0.1:{self.server.server_port}"
        environment = os.environ.copy()
        environment.update(
            {
                "GITHUB_REPOSITORY": "owner/repo",
                "GITHUB_ACTOR": "ci",
                "GITHUB_OUTPUT": str(github_output),
                "RUNNER_TEMP": str(self.directory),
                "TOKEN": "test-token",
                "PACKAGES": "myapp/backend",
                "KEEP": "3",
                "DRY_RUN": "0",
                "CLEANUP_IMAGES_API_URL": endpoint,
                "CLEANUP_IMAGES_REGISTRY_URL": endpoint,
            }
        )
        environment.update(overrides)
        process = subprocess.run(
            ["bash", str(SCRIPT)],
            capture_output=True,
            text=True,
            env=environment,
            check=False,
            timeout=5,
        )
        self.assertEqual(process.returncode, 1, process.stderr + process.stdout)
        self.assertIn(ERROR, process.stderr)
        self.assertEqual(self.server.state.requests, [])
        self.assertEqual(github_output.read_text(encoding="utf-8"), "")
        return process

    def test_deletion_attempt_fails_without_api_requests(self):
        self.run_action()

    def test_dry_run_is_also_disabled(self):
        self.run_action(DRY_RUN="1")

    def test_keep_zero_and_protections_are_ignored(self):
        self.run_action(
            KEEP="0",
            PROTECTED_TAGS="live,previous",
            PROTECTED_DIGESTS="sha256:" + "a" * 64,
        )

    def test_metadata_and_script_contain_no_deletion_path(self):
        document = ACTION.read_text(encoding="utf-8")
        script = SCRIPT.read_text(encoding="utf-8")
        self.assertIn(ERROR, document)
        self.assertNotIn("\noutputs:", document)
        self.assertNotIn("TOKEN:", document)
        self.assertNotIn("curl", script)
        self.assertNotIn("jq", script)
        self.assertNotIn("GRAPH_CHECK", script)
        self.assertNotIn("delete_version", script)


if __name__ == "__main__":
    unittest.main()
