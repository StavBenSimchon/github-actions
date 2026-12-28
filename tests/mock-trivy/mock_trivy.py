"""Deterministic Trivy stand-in used to test action exit and report behavior."""

import json
import os
from pathlib import Path
import sys


def argument(name: str) -> str:
    return sys.argv[sys.argv.index(name) + 1]


def main() -> int:
    if not Path("/artifacts/image.tar").is_file():
        raise RuntimeError("image archive was not exported")

    output = Path(argument("--output"))
    output.parent.mkdir(parents=True, exist_ok=True)
    output_format = argument("--format")

    if output_format == "spdx-json":
        if os.environ.get("MOCK_ALLOW_SBOM", "true") != "true":
            raise RuntimeError("SBOM generation was disabled for this test")
        output.write_text(
            json.dumps({"spdxVersion": "SPDX-2.3", "packages": []}),
            encoding="utf-8",
        )
        return 0

    if output_format != "json":
        raise RuntimeError(f"unsupported format: {output_format}")

    kind = os.environ.get("MOCK_REPORT_KIND", "mixed")
    if kind == "malformed":
        output.write_text("{not-json", encoding="utf-8")
        return 0

    result = {"Target": "fixture-target"}
    if kind in ("mixed", "vulnerability"):
        result["Vulnerabilities"] = [
            {
                "VulnerabilityID": "MOCK-1",
                "Severity": "HIGH",
                "PkgName": "fixture-package",
                "InstalledVersion": "1.0.0",
            }
        ]
    if kind in ("mixed", "secret"):
        result["Secrets"] = [
            {
                "RuleID": "mock-secret",
                "Category": "test",
                "Severity": "CRITICAL",
                "StartLine": 1,
                "EndLine": 1,
            }
        ]

    output.write_text(json.dumps({"Results": [result]}), encoding="utf-8")

    infrastructure_status = int(os.environ.get("MOCK_SCAN_STATUS", "0"))
    if infrastructure_status:
        return infrastructure_status
    return int(argument("--exit-code"))


if __name__ == "__main__":
    sys.exit(main())
