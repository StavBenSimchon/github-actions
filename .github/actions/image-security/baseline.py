#!/usr/bin/env python3
"""Evaluate HIGH/CRITICAL Trivy findings against a reviewed JSON baseline."""

import argparse
from datetime import date, datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import sys
from typing import Any, Optional


FINGERPRINT_PATTERN = re.compile(r"^sha256:[0-9a-f]{64}$")
HIGH_CRITICAL = {"HIGH", "CRITICAL"}
ENTRY_FIELDS = {"fingerprint", "id", "reason", "owner", "issue", "expires"}


class BaselineError(Exception):
    """A malformed baseline or Trivy report."""


def canonical_fingerprint(identity: dict[str, Any]) -> str:
    canonical = json.dumps(
        identity, sort_keys=True, separators=(",", ":"), ensure_ascii=False
    ).encode("utf-8")
    return "sha256:" + hashlib.sha256(canonical).hexdigest()


def required_text(value: Any, field: str) -> str:
    if not isinstance(value, str) or not value:
        raise BaselineError(f"{field} must be a non-empty string")
    return value


def optional_text(value: Any, field: str) -> str:
    if value is None:
        return ""
    if not isinstance(value, str):
        raise BaselineError(f"{field} must be a string")
    return value


def parse_date(value: str, field: str) -> date:
    try:
        parsed = date.fromisoformat(value)
    except (TypeError, ValueError) as exc:
        raise BaselineError(f"{field} must be an ISO date (YYYY-MM-DD)") from exc
    if parsed.isoformat() != value:
        raise BaselineError(f"{field} must be an ISO date (YYYY-MM-DD)")
    return parsed


def load_json(path: str, label: str) -> Any:
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except json.JSONDecodeError as exc:
        raise BaselineError(
            f"{label} is not valid JSON (line {exc.lineno}, column {exc.colno})"
        ) from exc
    except (OSError, UnicodeError) as exc:
        raise BaselineError(f"{label} cannot be read: {exc}") from exc


def load_baseline(path: str) -> dict[str, dict[str, Any]]:
    document = load_json(path, "baseline")
    if not isinstance(document, dict):
        raise BaselineError("baseline must be a JSON object")
    if set(document) != {"version", "findings"}:
        raise BaselineError("baseline must contain only version and findings")
    if type(document["version"]) is not int or document["version"] != 1:
        raise BaselineError("baseline version must be 1")
    entries = document["findings"]
    if not isinstance(entries, list):
        raise BaselineError("baseline findings must be an array")

    baseline: dict[str, dict[str, Any]] = {}
    for index, entry in enumerate(entries):
        prefix = f"baseline findings[{index}]"
        if not isinstance(entry, dict):
            raise BaselineError(f"{prefix} must be an object")
        unknown = set(entry) - ENTRY_FIELDS
        missing = {"fingerprint", "reason", "owner", "issue", "expires"} - set(entry)
        if unknown:
            raise BaselineError(f"{prefix} has unknown fields: {sorted(unknown)}")
        if missing:
            raise BaselineError(f"{prefix} is missing fields: {sorted(missing)}")
        fingerprint = required_text(entry["fingerprint"], f"{prefix}.fingerprint")
        if not FINGERPRINT_PATTERN.fullmatch(fingerprint):
            raise BaselineError(f"{prefix}.fingerprint must be a sha256 fingerprint")
        if fingerprint in baseline:
            raise BaselineError(f"duplicate baseline fingerprint: {fingerprint}")
        if "id" in entry:
            required_text(entry["id"], f"{prefix}.id")
        for field in ("reason", "owner", "issue"):
            required_text(entry[field], f"{prefix}.{field}")
        expires = required_text(entry["expires"], f"{prefix}.expires")
        parse_date(expires, f"{prefix}.expires")
        baseline[fingerprint] = entry
    return baseline


def occurrence_line(value: Any, field: str) -> int:
    if value is None:
        return 0
    if type(value) is not int or value < 0:
        raise BaselineError(f"{field} must be a non-negative integer")
    return value


def secret_occurrence(finding: dict[str, Any]) -> Optional[str]:
    """Hash sensitive material for identity without returning the material."""
    match = optional_text(finding.get("Match"), "secret Match")
    code = optional_text(finding.get("Code"), "secret Code")
    if match:
        material = "match\0" + match
    elif code:
        material = "code\0" + code
    else:
        return None
    domain = "image-security-secret-occurrence-v1\0"
    return hashlib.sha256((domain + material).encode("utf-8")).hexdigest()


def metadata_object(finding: dict[str, Any], field: str) -> dict[str, Any]:
    value = finding.get(field) or {}
    if not isinstance(value, dict):
        raise BaselineError(f"misconfiguration {field} must be an object or null")
    return value


def finding_identity(
    kind: str, finding: dict[str, Any], target: str
) -> tuple[str, str, dict[str, Any], bool]:
    if kind == "vulnerability":
        finding_id = required_text(
            finding.get("VulnerabilityID"), "vulnerability VulnerabilityID"
        )
        identity = {
            "type": kind,
            "id": finding_id,
            "target": target,
            "package": optional_text(finding.get("PkgName"), "PkgName"),
            "version": optional_text(
                finding.get("InstalledVersion"), "InstalledVersion"
            ),
        }
        baselinable = True
    elif kind == "secret":
        finding_id = required_text(finding.get("RuleID"), "secret RuleID")
        identity = {
            "type": kind,
            "id": finding_id,
            "target": target,
            "start_line": occurrence_line(finding.get("StartLine"), "secret StartLine"),
            "end_line": occurrence_line(finding.get("EndLine"), "secret EndLine"),
            "occurrence": secret_occurrence(finding),
        }
        # Without Match or Code, a replacement credential at the same location
        # would be indistinguishable. Fail closed rather than sharing an exception.
        baselinable = identity["occurrence"] is not None
    elif kind == "misconfiguration":
        finding_id = required_text(finding.get("ID"), "misconfiguration ID")
        iac = metadata_object(finding, "IacMetadata")
        cause = metadata_object(finding, "CauseMetadata")
        identity = {
            "type": kind,
            "id": finding_id,
            "target": target,
            "avd_id": optional_text(finding.get("AVDID"), "AVDID"),
            "query": optional_text(finding.get("Query"), "Query"),
            "resource": optional_text(iac.get("Resource"), "IacMetadata.Resource"),
            "provider": optional_text(iac.get("Provider"), "IacMetadata.Provider"),
            "service": optional_text(iac.get("Service"), "IacMetadata.Service"),
            "start_line": occurrence_line(
                iac.get("StartLine", cause.get("StartLine")),
                "misconfiguration StartLine",
            ),
            "end_line": occurrence_line(
                iac.get("EndLine", cause.get("EndLine")),
                "misconfiguration EndLine",
            ),
        }
        baselinable = bool(
            identity["resource"] or identity["start_line"] or identity["end_line"]
        )
    else:
        raise BaselineError(f"unsupported finding type: {kind}")
    return finding_id, canonical_fingerprint(identity), identity, baselinable


def evaluate_report(
    report: Any, baseline: dict[str, dict[str, Any]], today: date
) -> dict[str, Any]:
    if not isinstance(report, dict) or not isinstance(report.get("Results"), list):
        raise BaselineError("Trivy report must contain a Results array")

    findings: list[dict[str, Any]] = []
    ignored = 0
    collections = (
        ("Vulnerabilities", "vulnerability"),
        ("Secrets", "secret"),
        ("Misconfigurations", "misconfiguration"),
    )
    for result_index, result in enumerate(report["Results"]):
        if not isinstance(result, dict):
            raise BaselineError(f"Trivy Results[{result_index}] must be an object")
        target = optional_text(result.get("Target"), f"Results[{result_index}].Target")
        for field, kind in collections:
            values = result.get(field, [])
            if values is None:
                values = []
            if not isinstance(values, list):
                raise BaselineError(f"Trivy {field} must be an array or null")
            for finding_index, finding in enumerate(values):
                prefix = f"Trivy {field}[{finding_index}]"
                if not isinstance(finding, dict):
                    raise BaselineError(f"{prefix} must be an object")
                severity = optional_text(finding.get("Severity"), f"{prefix}.Severity")
                if severity.upper() not in HIGH_CRITICAL:
                    ignored += 1
                    continue
                finding_id, fingerprint, identity, baselinable = finding_identity(
                    kind, finding, target
                )
                entry = baseline.get(fingerprint) if baselinable else None
                if entry is None:
                    status = "new"
                elif today > parse_date(entry["expires"], "baseline expires"):
                    status = "expired"
                else:
                    status = "baselined"
                rendered: dict[str, Any] = {
                    "fingerprint": fingerprint,
                    "type": kind,
                    "id": finding_id,
                    "severity": severity.upper(),
                    "target": target,
                    "status": status,
                }
                if kind == "vulnerability":
                    rendered["package"] = identity["package"]
                    rendered["version"] = identity["version"]
                elif kind == "secret":
                    rendered["start_line"] = identity["start_line"]
                    rendered["end_line"] = identity["end_line"]
                    rendered["baselinable"] = baselinable
                else:
                    rendered["avd_id"] = identity["avd_id"]
                    rendered["query"] = identity["query"]
                    rendered["resource"] = identity["resource"]
                    rendered["provider"] = identity["provider"]
                    rendered["service"] = identity["service"]
                    rendered["start_line"] = identity["start_line"]
                    rendered["end_line"] = identity["end_line"]
                    rendered["baselinable"] = baselinable
                if not baselinable:
                    rendered["identity_reason"] = (
                        "occurrence identity unavailable; finding cannot be baselined"
                    )
                if entry is not None:
                    rendered["review"] = {
                        key: entry[key]
                        for key in ("reason", "owner", "issue", "expires")
                    }
                    if "id" in entry:
                        rendered["review"]["id"] = entry["id"]
                findings.append(rendered)

    summary = {
        "high_critical": len(findings),
        "new": sum(item["status"] == "new" for item in findings),
        "expired": sum(item["status"] == "expired" for item in findings),
        "baselined": sum(item["status"] == "baselined" for item in findings),
        "ignored": ignored,
    }
    return {
        "schema_version": 1,
        "status": "fail" if summary["new"] or summary["expired"] else "pass",
        "evaluated_at": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
        "baseline_entries": len(baseline),
        "summary": summary,
        "findings": findings,
    }


def write_json(path: str, document: dict[str, Any]) -> None:
    try:
        Path(path).write_text(
            json.dumps(document, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
        )
    except OSError as exc:
        raise BaselineError(f"baseline report cannot be written: {exc}") from exc


def write_outputs(document: dict[str, Any]) -> None:
    output = os.environ.get("GITHUB_OUTPUT")
    if not output:
        return
    summary = document.get("summary", {})
    lines = [f"baseline-status={document['status']}"]
    for key, output_name in (
        ("new", "new-findings"),
        ("expired", "expired-findings"),
        ("baselined", "baselined-findings"),
    ):
        if key in summary:
            lines.append(f"{output_name}={summary[key]}")
    try:
        with open(output, "a", encoding="utf-8") as handle:
            handle.write("\n".join(lines) + "\n")
    except OSError as exc:
        raise BaselineError(f"GitHub output cannot be written: {exc}") from exc


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--report", required=True, help="Trivy JSON report")
    parser.add_argument("--baseline", required=True, help="reviewed baseline JSON")
    parser.add_argument("--output", required=True, help="evaluation report to write")
    parser.add_argument("--today", help="UTC date override for tests (YYYY-MM-DD)")
    args = parser.parse_args()

    try:
        today = parse_date(args.today, "today") if args.today else datetime.now(timezone.utc).date()
        baseline = load_baseline(args.baseline)
        report = load_json(args.report, "Trivy report")
        result = evaluate_report(report, baseline, today)
        write_json(args.output, result)
        write_outputs(result)
    except BaselineError as exc:
        result = {
            "schema_version": 1,
            "status": "error",
            "error": str(exc),
            "summary": {},
            "findings": [],
        }
        try:
            write_json(args.output, result)
            write_outputs(result)
        except BaselineError as output_exc:
            print(f"image-security baseline: {output_exc}", file=sys.stderr)
        print(f"image-security baseline: {exc}", file=sys.stderr)
        return 2

    summary = result["summary"]
    print(
        "image-security baseline: "
        f"{summary['new']} new, {summary['expired']} expired, "
        f"{summary['baselined']} baselined HIGH/CRITICAL finding(s)"
    )
    return 1 if result["status"] == "fail" else 0


if __name__ == "__main__":
    sys.exit(main())
