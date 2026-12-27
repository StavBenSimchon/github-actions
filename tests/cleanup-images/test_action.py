"""Behavioral tests for cleanup-images using a mock GitHub/GHCR API."""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest
from urllib.parse import parse_qs, urlsplit

from mock_ghcr import (
    LIVE_CHILDREN,
    OLD_CHILDREN,
    PREVIOUS,
    PREVIOUS_CHILDREN,
    digest,
    make_server,
    set_versions,
    version,
)


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / ".github" / "actions" / "cleanup-images" / "action.sh"


class CleanupImagesTest(unittest.TestCase):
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

    def run_action(self, keep="1", dry_run="1", tags="", digests=""):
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
                "CLEANUP_TOKEN": "",
                "PACKAGES": "myapp/backend",
                "KEEP": keep,
                "DRY_RUN": dry_run,
                "PROTECTED_TAGS": tags,
                "PROTECTED_DIGESTS": digests,
                "CLEANUP_IMAGES_API_URL": endpoint,
                "CLEANUP_IMAGES_REGISTRY_URL": endpoint,
                # Generic inherited variables must never redirect credentials.
                "API": "http://127.0.0.1:1",
                "REGISTRY_API": "http://127.0.0.1:1",
            }
        )
        process = subprocess.run(
            ["bash", str(SCRIPT)],
            capture_output=True,
            text=True,
            env=environment,
            check=False,
            timeout=20,
        )
        self.assertEqual(process.returncode, 0, process.stderr + process.stdout)
        output = {}
        for line in github_output.read_text(encoding="utf-8").splitlines():
            key, value = line.split("=", 1)
            output[key] = value
        self.assertIn("deletion-plan", output, process.stderr + process.stdout)
        self.assertIn("deletion-plan-file", output)
        report_path = Path(output["deletion-plan-file"])
        self.assertTrue(report_path.is_file())
        report = json.loads(report_path.read_text(encoding="utf-8"))
        self.assertEqual(json.loads(output["deletion-plan"]), report)
        return process, report, output

    def package(self, report):
        self.assertEqual(len(report["packages"]), 1, report)
        return report["packages"][0]

    def plans(self, report):
        return {item["name"]: item for item in self.package(report)["plans"]}

    def deleted_names(self, report):
        return {
            name
            for name, plan in self.plans(report).items()
            if plan["action"] == "delete"
        }

    def delete_requests(self):
        return [
            path
            for method, path in self.server.state.requests
            if method == "DELETE"
        ]

    def version_delete_ids(self):
        return [
            int(urlsplit(path).path.rsplit("/", 1)[-1])
            for path in self.delete_requests()
            if "/versions/" in urlsplit(path).path
        ]

    def requested_pages(self):
        pages = []
        for method, request in self.server.state.requests:
            parsed = urlsplit(request)
            if (
                method == "GET"
                and "/packages/container/" in parsed.path
                and parsed.path.endswith("/versions")
            ):
                pages.append(int(parse_qs(parsed.query).get("page", ["1"])[0]))
        return pages

    def use_nested_index(self):
        outer = digest("e")
        inner = digest("f")
        leaf = digest("7")
        versions = [
            version(1, "outer", outer, ["outer"], "2026-03-01T00:00:00Z"),
            version(2, inner, inner, [], "2026-02-01T00:00:00Z"),
            version(3, leaf, leaf, [], "2026-01-01T00:00:00Z"),
        ]
        manifests = {
            outer: {"manifests": [{"digest": inner}]},
            inner: {"manifests": [{"digest": leaf}]},
            leaf: {"config": {}, "layers": []},
        }
        set_versions(self.server.state, versions, manifests)
        return outer, inner, leaf

    def use_family(self):
        parent = digest("e")
        children = [digest("1"), digest("2")]
        versions = [
            version(1, "parent", parent, ["live"], "2026-03-01T00:00:00Z"),
            version(2, children[0], children[0], [], "2026-02-01T00:00:00Z"),
            version(3, children[1], children[1], [], "2026-01-01T00:00:00Z"),
        ]
        manifests = {
            parent: {"manifests": [{"digest": child} for child in children]},
            children[0]: {"config": {}, "layers": []},
            children[1]: {"config": {}, "layers": []},
        }
        set_versions(self.server.state, versions, manifests)
        return parent, children

    def test_defaults_preserve_release_and_multi_arch_selection(self):
        _, report, _ = self.run_action()
        self.assertEqual(
            self.deleted_names(report),
            {"previous", "old", *PREVIOUS_CHILDREN, *OLD_CHILDREN},
        )
        plans = self.plans(report)
        self.assertEqual(plans["live"]["action"], "keep")
        self.assertIn("retention-keep", plans["live"]["reasons"])
        self.assertEqual(plans["v1.0.0"]["action"], "keep")
        self.assertIn("release-tag", plans["v1.0.0"]["reasons"])
        for child in LIVE_CHILDREN:
            self.assertEqual(plans[child]["action"], "keep")
        for plan in self.package(report)["plans"]:
            if plan["action"] == "delete":
                self.assertEqual(plan["result"], "would-delete")
        self.assertEqual(self.delete_requests(), [])

    def test_protected_tag_is_additive_and_plan_is_available_to_callers(self):
        _, report, output = self.run_action(tags="previous")
        self.assertEqual(self.deleted_names(report), {"old", *OLD_CHILDREN})
        plans = self.plans(report)
        self.assertIn("protected-tag", plans["previous"]["reasons"])
        self.assertEqual(plans["previous"]["result"], "kept")
        self.assertEqual(plans["live"]["action"], "keep")
        self.assertTrue(Path(output["deletion-plan-file"]).is_file())
        self.assertEqual(report["protected_tags"], ["previous"])
        self.assertEqual(self.delete_requests(), [])

    def test_protected_digest_skips_index_and_children_during_real_cleanup(self):
        _, report, _ = self.run_action(dry_run="0", digests=PREVIOUS)
        self.assertEqual(self.deleted_names(report), {"old", *OLD_CHILDREN})
        plans = self.plans(report)
        self.assertIn("protected-digest", plans["previous"]["reasons"])
        for child in PREVIOUS_CHILDREN:
            self.assertEqual(plans[child]["action"], "keep")
        deleted_ids = {
            int(path.rsplit("/", 1)[-1]) for path in self.delete_requests()
        }
        self.assertEqual(deleted_ids, {3, 30, 31})
        for identifier in (3, 30, 31):
            plan = next(
                item for item in self.package(report)["plans"] if item["id"] == identifier
            )
            self.assertEqual(plan["result"], "deleted")

    def test_protecting_one_child_protects_the_whole_multi_arch_index(self):
        _, report, _ = self.run_action(digests=OLD_CHILDREN[0])
        self.assertEqual(
            self.deleted_names(report), {"previous", *PREVIOUS_CHILDREN}
        )
        plans = self.plans(report)
        self.assertIn("protected-multi-arch", plans["old"]["reasons"])
        self.assertIn("protected-digest", plans[OLD_CHILDREN[0]]["reasons"])
        self.assertEqual(plans[OLD_CHILDREN[1]]["action"], "keep")
        self.assertIn("multi-arch-child", plans[OLD_CHILDREN[1]]["reasons"])

    def test_keep_zero_with_protections_never_deletes_whole_package(self):
        _, report, _ = self.run_action(
            keep="0", dry_run="0", tags="live", digests=PREVIOUS
        )
        self.assertEqual(self.deleted_names(report), {"old", *OLD_CHILDREN})
        plans = self.plans(report)
        self.assertIn("protected-tag", plans["live"]["reasons"])
        self.assertIn("protected-digest", plans["previous"]["reasons"])
        self.assertEqual(plans["v1.0.0"]["action"], "keep")
        self.assertEqual(self.package(report)["package_action"], "skipped-protected")
        self.assertTrue(report["warnings"])
        self.assertTrue(self.delete_requests())
        self.assertTrue(all("/versions/" in path for path in self.delete_requests()))

    def test_keep_zero_without_protections_preserves_legacy_package_delete(self):
        _, report, _ = self.run_action(keep="0", dry_run="0")
        self.assertEqual(self.package(report)["package_action"], "deleted")
        self.assertTrue(
            any("/versions/" not in path for path in self.delete_requests())
        )
        self.assertEqual(self.plans(report)["v1.0.0"]["result"], "deleted-package")

    def use_paginated_versions(self, count):
        versions = [
            version(
                1000 + index,
                f"tag{index:03d}",
                "sha256:" + f"{index:064x}",
                [],
                "2026-01-01T00:00:00Z",
            )
            for index in range(count)
        ]
        set_versions(self.server.state, versions, {})
        self.server.state.registry_token = ""

    def test_pagination_terminates_on_the_current_page_length(self):
        for count in (100, 101):
            with self.subTest(count=count):
                self.server.state.requests = []
                self.use_paginated_versions(count)
                _, report, _ = self.run_action()
                self.assertEqual(self.package(report)["total"], count)
                self.assertEqual(self.requested_pages(), [1, 1, 2])

    def test_page_failure_skips_deletion_and_terminates(self):
        self.use_paginated_versions(100)
        self.server.state.page_failures[2] = 500
        process, report, _ = self.run_action(dry_run="0")
        self.assertEqual(process.returncode, 0)
        self.assertEqual(report["status"], "error")
        self.assertEqual(self.package(report)["package_action"], "error")
        self.assertEqual(self.requested_pages(), [1, 1, 2])
        self.assertEqual(self.delete_requests(), [])

    def test_mixed_readable_unreadable_family_skips_all_deletion(self):
        unknown_child = OLD_CHILDREN[0]
        self.server.state.unknown_digests.add(unknown_child)
        _, report, _ = self.run_action(keep="0", dry_run="0")
        self.assertEqual(self.delete_requests(), [])
        self.assertEqual(self.package(report)["package_action"], "error")
        self.assertTrue(
            all(plan["action"] == "keep" for plan in self.package(report)["plans"])
        )
        plan = self.plans(report)[unknown_child]
        self.assertIn("unknown-manifest", plan["reasons"])
        self.assertIn("inspection-incomplete", plan["reasons"])

    def test_unknown_parent_with_keep_zero_never_deletes_children(self):
        for protection in ("tag", "digest"):
            with self.subTest(protection=protection):
                self.server.state.requests = []
                self.server.state.unknown_digests = set()
                parent, _ = self.use_family()
                self.server.state.unknown_digests.add(parent)
                inputs = {"tags": "live"} if protection == "tag" else {"digests": parent}
                _, report, _ = self.run_action(keep="0", dry_run="0", **inputs)
                self.assertEqual(self.delete_requests(), [])
                self.assertEqual(self.package(report)["package_action"], "error")
                self.assertTrue(
                    all(
                        plan["action"] == "keep"
                        for plan in self.package(report)["plans"]
                    )
                )

    def test_readable_protected_parent_with_keep_zero_preserves_family(self):
        for protection in ("tag", "digest"):
            with self.subTest(protection=protection):
                self.server.state.requests = []
                parent, _ = self.use_family()
                inputs = {"tags": "live"} if protection == "tag" else {"digests": parent}
                _, report, _ = self.run_action(keep="0", dry_run="0", **inputs)
                self.assertEqual(self.delete_requests(), [])
                self.assertEqual(
                    self.package(report)["package_action"], "skipped-protected"
                )
                self.assertTrue(
                    all(
                        plan["action"] == "keep"
                        for plan in self.package(report)["plans"]
                    )
                )

    def test_missing_referenced_child_skips_package_deletion(self):
        parent, _ = self.use_family()
        set_versions(
            self.server.state,
            [self.server.state.versions[0]],
            {parent: self.server.state.manifests[parent]},
        )
        _, report, _ = self.run_action(keep="0", dry_run="0")
        self.assertEqual(self.delete_requests(), [])
        self.assertEqual(self.package(report)["package_action"], "error")
        self.assertTrue(
            any("missing manifest" in error["message"] for error in report["errors"])
        )

    def test_parent_child_cycle_skips_package_deletion(self):
        first = digest("e")
        second = digest("f")
        set_versions(
            self.server.state,
            [
                version(1, first, first, ["live"], "2026-03-01T00:00:00Z"),
                version(2, second, second, [], "2026-02-01T00:00:00Z"),
            ],
            {
                first: {"manifests": [{"digest": second}]},
                second: {"manifests": [{"digest": first}]},
            },
        )
        _, report, _ = self.run_action(keep="0", dry_run="0", digests=first)
        self.assertEqual(self.delete_requests(), [])
        self.assertEqual(self.package(report)["package_action"], "error")
        self.assertTrue(
            any("cycle" in error["message"] for error in report["errors"])
        )

    def test_children_are_not_deleted_when_parent_delete_fails(self):
        self.server.state.delete_failures.add(2)
        _, report, _ = self.run_action(dry_run="0")
        deleted_ids = self.version_delete_ids()
        plans = self.plans(report)
        for child in PREVIOUS_CHILDREN:
            self.assertNotIn(plans[child]["id"], deleted_ids)
            self.assertEqual(plans[child]["result"], "skipped-parent-error")
        for child in OLD_CHILDREN:
            self.assertIn(plans[child]["id"], deleted_ids)
            self.assertEqual(plans[child]["result"], "deleted")

    def test_nested_index_protection_is_transitive_and_noop_plan_is_explicit(self):
        outer, inner, leaf = self.use_nested_index()
        _, report, _ = self.run_action(keep="0", digests=leaf)
        plans = self.plans(report)
        self.assertEqual(self.deleted_names(report), set())
        self.assertIn("protected-multi-arch", plans["outer"]["reasons"])
        self.assertIn("protected-multi-arch", plans[inner]["reasons"])
        self.assertIn("protected-digest", plans[leaf]["reasons"])
        self.assertEqual(self.package(report)["package_action"], "skipped-protected")
        self.assertTrue(report["warnings"])
        self.assertEqual(outer, plans["outer"]["digest"])

    def test_nested_index_deletes_parents_before_descendants(self):
        _, inner, leaf = self.use_nested_index()
        _, report, _ = self.run_action(keep="0", dry_run="0")
        self.assertEqual(self.version_delete_ids(), [1, 2, 3])
        # Legacy keep=0 subsequently deletes the package and marks every plan.
        self.assertEqual(self.plans(report)[inner]["result"], "deleted-package")
        self.assertEqual(self.plans(report)[leaf]["result"], "deleted-package")

    def test_effectively_empty_protections_preserve_legacy_keep_zero(self):
        _, report, _ = self.run_action(
            keep="0", dry_run="0", tags=", ,", digests="\t\t"
        )
        self.assertEqual(report["protected_tags"], [])
        self.assertEqual(report["protected_digests"], [])
        self.assertEqual(self.package(report)["package_action"], "deleted")
        self.assertTrue(
            any("/versions/" not in path for path in self.delete_requests())
        )

    def test_invalid_protected_digest_skips_all_deletion_but_remains_best_effort(self):
        process, report, _ = self.run_action(dry_run="0", digests="not-a-digest")
        self.assertEqual(process.returncode, 0)
        self.assertEqual(report["status"], "error")
        self.assertTrue(report["errors"])
        self.assertEqual(self.server.state.requests, [])

    def test_delete_errors_are_reported_without_failing_caller(self):
        self.server.state.delete_failures.add(3)
        process, report, _ = self.run_action(dry_run="0")
        self.assertEqual(process.returncode, 0)
        self.assertEqual(report["status"], "error")
        self.assertTrue(report["errors"])
        old = self.plans(report)["old"]
        self.assertEqual(old["result"], "error")


if __name__ == "__main__":
    unittest.main()
