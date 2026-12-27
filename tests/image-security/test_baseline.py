"""Unit and fixture tests for the image-security baseline evaluator."""

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / ".github" / "actions" / "image-security" / "baseline.py"
SPEC = importlib.util.spec_from_file_location("image_security_baseline", SCRIPT)
baseline_module = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(baseline_module)


def fingerprint(identity):
    canonical = json.dumps(
        identity, sort_keys=True, separators=(",", ":"), ensure_ascii=False
    ).encode("utf-8")
    return "sha256:" + hashlib.sha256(canonical).hexdigest()


def vulnerability_identity():
    return {
        "type": "vulnerability",
        "id": "MOCK-1",
        "target": "fixture-target",
        "package": "fixture-package",
        "version": "1.0.0",
    }


def vulnerability_report(severity="HIGH"):
    return {
        "Results": [
            {
                "Target": "fixture-target",
                "Vulnerabilities": [
                    {
                        "VulnerabilityID": "MOCK-1",
                        "Severity": severity,
                        "PkgName": "fixture-package",
                        "InstalledVersion": "1.0.0",
                    }
                ],
            }
        ]
    }


def secret_report(match=None, code=None):
    finding = {
        "RuleID": "mock-secret",
        "Severity": "CRITICAL",
        "StartLine": 3,
        "EndLine": 3,
    }
    if match is not None:
        finding["Match"] = match
    if code is not None:
        finding["Code"] = code
    return {"Results": [{"Target": "fixture-target", "Secrets": [finding]}]}


def secret_identity(match):
    occurrence = hashlib.sha256(
        ("image-security-secret-occurrence-v1\0match\0" + match).encode("utf-8")
    ).hexdigest()
    return {
        "type": "secret",
        "id": "mock-secret",
        "target": "fixture-target",
        "start_line": 3,
        "end_line": 3,
        "occurrence": occurrence,
    }


def misconfiguration(resource, line):
    return {
        "ID": "MOCK-CONFIG",
        "AVDID": "AVD-MOCK-1",
        "Query": "mock_query",
        "Severity": "HIGH",
        "IacMetadata": {
            "Resource": resource,
            "Provider": "kubernetes",
            "Service": "general",
            "StartLine": line,
            "EndLine": line,
        },
    }


def misconfiguration_identity(resource, line):
    return {
        "type": "misconfiguration",
        "id": "MOCK-CONFIG",
        "target": "fixture-target",
        "avd_id": "AVD-MOCK-1",
        "query": "mock_query",
        "resource": resource,
        "provider": "kubernetes",
        "service": "general",
        "start_line": line,
        "end_line": line,
    }


def entry(expires="2999-12-31", finding_fingerprint=None):
    return {
        "fingerprint": finding_fingerprint or fingerprint(vulnerability_identity()),
        "id": "review-1",
        "reason": "Reviewed and accepted",
        "owner": "security-team",
        "issue": "https://example.invalid/issues/1",
        "expires": expires,
    }


class BaselineEvaluatorTest(unittest.TestCase):
    def setUp(self):
        self.temporary_directory = tempfile.TemporaryDirectory()
        self.directory = Path(self.temporary_directory.name)
        self.addCleanup(self.temporary_directory.cleanup)

    def evaluate(self, baseline, report, today="2026-12-28"):
        baseline_path = self.directory / "baseline.json"
        report_path = self.directory / "trivy.json"
        output_path = self.directory / "baseline-report.json"
        github_output = self.directory / "github-output"
        baseline_path.write_text(
            baseline if isinstance(baseline, str) else json.dumps(baseline),
            encoding="utf-8",
        )
        report_path.write_text(
            report if isinstance(report, str) else json.dumps(report), encoding="utf-8"
        )
        github_output.write_text("", encoding="utf-8")
        environment = os.environ.copy()
        environment["GITHUB_OUTPUT"] = str(github_output)
        process = subprocess.run(
            [
                sys.executable,
                str(SCRIPT),
                "--report",
                str(report_path),
                "--baseline",
                str(baseline_path),
                "--output",
                str(output_path),
                "--today",
                today,
            ],
            capture_output=True,
            text=True,
            env=environment,
            check=False,
        )
        evaluation = json.loads(output_path.read_text(encoding="utf-8"))
        return process, evaluation, github_output.read_text(encoding="utf-8")

    def test_documented_fingerprint_is_stable(self):
        self.assertEqual(
            fingerprint(vulnerability_identity()),
            "sha256:bb7955f9db0176793add67a080787cae4fd4daf4096714b740272d55517adce2",
        )
        self.assertEqual(
            baseline_module.canonical_fingerprint(vulnerability_identity()),
            fingerprint(vulnerability_identity()),
        )

    def test_new_high_finding_fails_and_writes_outputs(self):
        process, evaluation, outputs = self.evaluate(
            {"version": 1, "findings": []}, vulnerability_report()
        )
        self.assertEqual(process.returncode, 1, process.stderr)
        self.assertEqual(evaluation["status"], "fail")
        self.assertEqual(evaluation["summary"]["new"], 1)
        self.assertEqual(evaluation["findings"][0]["status"], "new")
        self.assertIn("baseline-status=fail\n", outputs)
        self.assertIn("new-findings=1\n", outputs)
        self.assertIn("expired-findings=0\n", outputs)
        self.assertIn("baselined-findings=0\n", outputs)

    def test_unexpired_baseline_reports_review_and_passes_on_expiry_date(self):
        process, evaluation, outputs = self.evaluate(
            {"version": 1, "findings": [entry(expires="2026-12-28")]},
            vulnerability_report("CRITICAL"),
            today="2026-12-28",
        )
        self.assertEqual(process.returncode, 0, process.stderr)
        self.assertEqual(evaluation["status"], "pass")
        self.assertEqual(evaluation["summary"]["baselined"], 1)
        finding = evaluation["findings"][0]
        self.assertEqual(finding["status"], "baselined")
        self.assertEqual(finding["review"]["owner"], "security-team")
        self.assertEqual(finding["review"]["issue"], "https://example.invalid/issues/1")
        self.assertIn("baselined-findings=1\n", outputs)

    def test_expired_baseline_fails(self):
        process, evaluation, outputs = self.evaluate(
            {"version": 1, "findings": [entry(expires="2026-12-27")]},
            vulnerability_report(),
            today="2026-12-28",
        )
        self.assertEqual(process.returncode, 1, process.stderr)
        self.assertEqual(evaluation["status"], "fail")
        self.assertEqual(evaluation["summary"]["expired"], 1)
        self.assertEqual(evaluation["findings"][0]["status"], "expired")
        self.assertIn("expired-findings=1\n", outputs)

    def test_lower_severity_is_reported_as_ignored_and_does_not_block(self):
        process, evaluation, _ = self.evaluate(
            {"version": 1, "findings": []}, vulnerability_report("MEDIUM")
        )
        self.assertEqual(process.returncode, 0, process.stderr)
        self.assertEqual(evaluation["status"], "pass")
        self.assertEqual(evaluation["summary"]["ignored"], 1)
        self.assertEqual(evaluation["findings"], [])

    def test_malformed_baselines_fail_closed_with_error_report(self):
        valid_entry = entry()
        duplicate = dict(valid_entry)
        cases = {
            "invalid-json": "{not-json",
            "missing-fields": {},
            "wrong-version": {"version": 2, "findings": []},
            "findings-not-array": {"version": 1, "findings": {}},
            "missing-reason": {
                "version": 1,
                "findings": [{key: value for key, value in valid_entry.items() if key != "reason"}],
            },
            "bad-fingerprint": {
                "version": 1,
                "findings": [entry(finding_fingerprint="MOCK-1")],
            },
            "bad-expiry": {
                "version": 1,
                "findings": [entry(expires="2026-02-30")],
            },
            "duplicate": {"version": 1, "findings": [valid_entry, duplicate]},
            "unknown-field": {
                "version": 1,
                "findings": [dict(valid_entry, application="not-generic")],
            },
        }
        for name, document in cases.items():
            with self.subTest(name=name):
                process, evaluation, outputs = self.evaluate(
                    document, vulnerability_report()
                )
                self.assertEqual(process.returncode, 2)
                self.assertEqual(evaluation["status"], "error")
                self.assertTrue(evaluation["error"])
                self.assertIn("baseline-status=error\n", outputs)

    def test_missing_baseline_and_malformed_trivy_report_fail_closed(self):
        missing = subprocess.run(
            [
                sys.executable,
                str(SCRIPT),
                "--report",
                str(self.directory / "missing-report.json"),
                "--baseline",
                str(self.directory / "missing-baseline.json"),
                "--output",
                str(self.directory / "error-report.json"),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(missing.returncode, 2)

        for name, report in {
            "invalid-json": "{not-json",
            "missing-results": {},
            "results-not-array": {"Results": {}},
            "missing-identity": {"Results": [{"Vulnerabilities": [{"Severity": "HIGH"}]}]},
        }.items():
            with self.subTest(name=name):
                process, evaluation, _ = self.evaluate(
                    {"version": 1, "findings": []}, report
                )
                self.assertEqual(process.returncode, 2)
                self.assertEqual(evaluation["status"], "error")

    def test_secret_report_is_evaluated_without_copying_sensitive_values(self):
        report = {
            "Results": [
                {
                    "Target": "fixture-target",
                    "Secrets": [
                        {
                            "RuleID": "mock-secret",
                            "Severity": "CRITICAL",
                            "StartLine": 3,
                            "EndLine": 3,
                            "Code": "sensitive-code",
                            "Match": "sensitive-token",
                        }
                    ],
                }
            ]
        }
        process, evaluation, _ = self.evaluate({"version": 1, "findings": []}, report)
        self.assertEqual(process.returncode, 1, process.stderr)
        self.assertEqual(evaluation["findings"][0]["type"], "secret")
        serialized = json.dumps(evaluation)
        self.assertNotIn("sensitive-code", serialized)
        self.assertNotIn("sensitive-token", serialized)

    def test_credential_rotation_does_not_inherit_old_secret_baseline(self):
        old_fingerprint = fingerprint(secret_identity("old-token"))
        baseline = {"version": 1, "findings": [entry(finding_fingerprint=old_fingerprint)]}
        old_process, old_evaluation, _ = self.evaluate(
            baseline, secret_report(match="old-token", code="old-code")
        )
        self.assertEqual(old_process.returncode, 0, old_process.stderr)
        self.assertEqual(old_evaluation["summary"]["baselined"], 1)

        new_process, new_evaluation, _ = self.evaluate(
            baseline, secret_report(match="new-token", code="new-code")
        )
        self.assertEqual(new_process.returncode, 1, new_process.stderr)
        self.assertEqual(new_evaluation["summary"]["new"], 1)
        self.assertNotEqual(
            old_evaluation["findings"][0]["fingerprint"],
            new_evaluation["findings"][0]["fingerprint"],
        )
        serialized = json.dumps(new_evaluation)
        self.assertNotIn("new-token", serialized)
        self.assertNotIn("new-code", serialized)

    def test_secret_without_occurrence_material_cannot_be_baselined(self):
        report = secret_report()
        finding = report["Results"][0]["Secrets"][0]
        _, finding_fingerprint, _, baselinable = baseline_module.finding_identity(
            "secret", finding, "fixture-target"
        )
        self.assertFalse(baselinable)
        baseline = {
            "version": 1,
            "findings": [entry(finding_fingerprint=finding_fingerprint)],
        }
        process, evaluation, _ = self.evaluate(baseline, report)
        self.assertEqual(process.returncode, 1, process.stderr)
        self.assertEqual(evaluation["summary"]["new"], 1)
        self.assertFalse(evaluation["findings"][0]["baselinable"])
        self.assertIn("identity_reason", evaluation["findings"][0])

    def test_duplicate_misconfiguration_occurrences_have_distinct_identities(self):
        first = misconfiguration("resource-a", 10)
        second = misconfiguration("resource-b", 20)
        baseline = {
            "version": 1,
            "findings": [
                entry(finding_fingerprint=fingerprint(misconfiguration_identity("resource-a", 10)))
            ],
        }
        report = {
            "Results": [
                {
                    "Target": "fixture-target",
                    "Misconfigurations": [first, second],
                }
            ]
        }
        process, evaluation, _ = self.evaluate(baseline, report)
        self.assertEqual(process.returncode, 1, process.stderr)
        self.assertEqual(evaluation["summary"]["baselined"], 1)
        self.assertEqual(evaluation["summary"]["new"], 1)
        by_resource = {item["resource"]: item for item in evaluation["findings"]}
        self.assertEqual(by_resource["resource-a"]["status"], "baselined")
        self.assertEqual(by_resource["resource-b"]["status"], "new")
        self.assertNotEqual(
            by_resource["resource-a"]["fingerprint"],
            by_resource["resource-b"]["fingerprint"],
        )

    def test_misconfiguration_without_occurrence_metadata_cannot_be_baselined(self):
        finding = {
            "ID": "MOCK-CONFIG",
            "AVDID": "AVD-MOCK-1",
            "Query": "mock_query",
            "Severity": "HIGH",
        }
        report = {
            "Results": [
                {"Target": "fixture-target", "Misconfigurations": [finding]}
            ]
        }
        _, finding_fingerprint, _, baselinable = baseline_module.finding_identity(
            "misconfiguration", finding, "fixture-target"
        )
        self.assertFalse(baselinable)
        baseline = {
            "version": 1,
            "findings": [entry(finding_fingerprint=finding_fingerprint)],
        }
        process, evaluation, _ = self.evaluate(baseline, report)
        self.assertEqual(process.returncode, 1, process.stderr)
        self.assertEqual(evaluation["summary"]["new"], 1)
        self.assertFalse(evaluation["findings"][0]["baselinable"])

    def test_null_finding_collections_are_empty(self):
        process, evaluation, _ = self.evaluate(
            {"version": 1, "findings": []},
            {"Results": [{"Target": "empty", "Vulnerabilities": None, "Secrets": None}]},
        )
        self.assertEqual(process.returncode, 0, process.stderr)
        self.assertEqual(evaluation["summary"]["high_critical"], 0)


if __name__ == "__main__":
    unittest.main()
