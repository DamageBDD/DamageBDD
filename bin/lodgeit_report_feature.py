#!/usr/bin/env python3
"""Check a trusted five-run 1.7.9 evidence bundle offline and emit a GET-only feature."""
import argparse
import hashlib
import io
import json
import math
import os
from pathlib import Path
import re
from urllib.parse import quote
import zipfile

SITE = "https://lightning.lodgeit.org"
BUILD = "538a09689643e85dcb3a9edbbbbd9cb8ef795f9a"
MODES = {"public", "staged", "quotes", "paid-pass", "paid-notok"}
METHODS = sorted(["get_info", "get_balance", "lookup_invoice", "list_transactions"])
CID = r"Qm[1-9A-HJ-NP-Za-km-z]{44}|b[a-z2-7]{20,127}"
FAILURE = "Response status is not 418, got undefined"
BAD = "/reports/QmdF9f4SMWgyXIi5ZUxKfouCGHfC5SJvZ52AqbRdXmFd2"
ZERO = dict.fromkeys(("step_success", "step_fail", "step_error", "step_notfound",
                      "payments", "received_msat", "redemptions", "challenges",
                      "ok", "notok", "error", "execute_402", "execute_200",
                      "mint_402", "mint_503", "mint_200", "mint_400"), 0)


def require(condition, area):
    if not condition:
        raise SystemExit("Evidence check failed: " + area)


def unique(items):
    result = dict(items)
    require(len(result) == len(items), "duplicate JSON keys")
    return result


def digest(data):
    return hashlib.sha256(data).hexdigest()


def records(path, expected):
    with path.open("rb") as source:
        raw = source.read(8_000_001)
    require(len(raw) <= 8_000_000 and digest(raw) == expected.lower(), "archive size or SHA-256")
    with zipfile.ZipFile(io.BytesIO(raw)) as archive:
        # Exactly two files per run plus README, pricing notes and the manifest.
        require(len(archive.infolist()) == len(set(archive.namelist())) == 13
                and all(i.file_size <= 500_000 for i in archive.infolist()), "archive layout")
        files = {i.filename: archive.read(i) for i in archive.infolist()}
    manifest = files.pop("SHA256SUMS")
    require(manifest == "".join(f"{digest(b)}  {n}\n" for n, b in sorted(files.items())).encode(),
            "manifest")
    require({"README.md", "DAMAGE.md"} <= files.keys(), "bundle notes")
    runs = {}
    for name, data in files.items():
        match = re.fullmatch(r"evidence/([0-9]{8}T[0-9]{6}Z-([a-z-]+)-[a-f0-9]{6})/evidence\.json", name)
        if not match:
            continue
        folder, mode = match.groups()
        summary = files[f"evidence/{folder}/summary.md"]
        require(summary.rstrip().endswith(f"`{digest(data)}`".encode()), "summary digest")
        row = json.loads(data, object_pairs_hook=unique)
        require(mode in MODES and mode not in runs and row["mode"] == mode and row["run"] == folder,
                "run identity")
        runs[mode] = row
    require(runs.keys() == MODES, "five required runs")
    return runs


def numbers(values, expected):
    return values.keys() == expected.keys() and all(type(v) is int and v >= 0 for v in values.values())


def deltas(row, expected, prefix=""):
    a, b = row[prefix + "before"], row[prefix + "after"]
    observed = row["http_delta" if prefix else "observed_delta"]
    require(all(numbers(d, expected) for d in (a, b, observed))
            and observed == expected == {k: b[k] - a[k] for k in expected}, "counter differences")
    if not prefix:
        require(numbers(row["expected_delta"], expected) and row["expected_delta"] == expected,
                "recorded counter expectations")


def requests(step, *expected):
    actual = step["http"]
    require(len(actual) == len(expected), "HTTP request count")
    for item, (path, code) in zip(actual, expected):
        method = "POST" if path in ("/execute_feature", "/api/nwc/mint") else "GET"
        require((item["path"], item["method"], item["status"]) == (path, method, code)
                and item["challenge"] is (code == 402), "HTTP status, route or challenge")


def check_run(run):
    require(run["target"] == SITE and run["expected_version"] == "1.7.9"
            and run["expected_tag"] == "v1.7.9" and run["expected_sha"] == BUILD
            and run["status"] == "PASS", "release target or verdict")
    steps = unique([((s["kind"], s["check"]), s) for s in run["checks"]])
    require(all(s["status"] == "PASS" for s in steps.values()), "unsuccessful check")
    build = steps["build", "Match deployed revision"]
    release = build["release"]
    require(("build", "Production build marker") in steps and release["build_env"] == "prod"
            and release["version"] == release["release_version"] == "1.7.9"
            and release["git_sha"] == BUILD and release["runtime_modified"] is False, "production build")
    probe = steps["HTTP counts", "One scrape and one version request"]
    require(probe["release"] == release, "build changed")
    for sample in (build, probe):
        requests(sample, ("/api/version", 200))
    deltas(probe, {"metrics_200": 1, "other_200": 1}, "http_")
    metrics = steps["metrics", "Exported metric samples"]
    requests(metrics, ("/metrics", 200))
    require(numbers(metrics["samples"], ZERO), "metric samples")
    if run["mode"] in ("public", "staged"):
        requests(steps["response", "Malformed link, both forms"], (BAD, 400), (BAD + "/report.html", 400))
    return steps


def measured(steps, name):
    require(all((kind, name) in steps for kind in ("response", "HTTP counts", "L402 and outcomes")),
            "missing response or metric checks")
    return steps["response", name]


def staged(run, steps):
    for code, name in [(400, "Invalid mint input"), (503, "Blocked mint, no challenge")]:
        step = measured(steps, name)
        requests(step, ("/api/nwc/mint", code))
        deltas(step, {**ZERO, f"mint_{code}": 1})
        if code == 503:
            require(step["ledger_mode"] == "server_signed" and
                    step["blocked_reason"] == "new_wallet_acceptance_required", "staged mint gate")
    obs = run["operator"]
    a, b = obs["before"], obs["after"]
    require(run["operator_requested"] is True and obs["run"] == run["run"]
            and a["instance"] == b["instance"] and re.fullmatch("[0-9a-f]{64}", a["instance"])
            and a["utc_ms"] < b["utc_ms"] and obs["window_start_ms"] <= obs["window_end_ms"]
            and -5000 <= obs["window_start_ms"] - a["utc_ms"] <= 120000
            and -5000 <= b["utc_ms"] - obs["window_end_ms"] <= 120000
            and a["mint_invoices"] == b["mint_invoices"] and obs["mint_invoice_delta"] == 0,
            "staged observation pair")
    for side, sample in (("b", a), ("a", b)):
        require(sample["git_sha"] == BUILD and sample["gate"] == "staged"
                and re.fullmatch(side + "[0-9a-f]{32}", sample["challenge"])
                and type(sample["mint_invoices"]) is int and sample["mint_invoices"] >= 0
                and sample["metrics_first"] is True and sample["simulation"] == "confirmed_dry_run"
                and sorted(sample["methods"]) == METHODS, "operator snapshot")


def invoices(step, count, used):
    require(len(step["quotes"]) == len(step["invoices"]) == count, "invoice count")
    for q, bill in zip(step["quotes"], step["invoices"]):
        require(q["cost_hits"] == 200000000 and q["cost_damage"] == 2
                and q["damage_rounding"] == "up_to_whole_damage" and q["sats_rounding"] == "nearest_sat"
                and q["source"] == "coinstore" and q["price_side"] == "ask"
                and q["damage_usdt"] > 0 and q["btc_usdt"] > 0
                and 0 <= q["quoted_at_ms"] - q["price_updated_ms"] == q["price_age_ms"]
                <= q["max_age_ms"] == 1200000, "execution quote")
        raw = 2 * float(q["damage_usdt"]) / float(q["btc_usdt"]) * 100000000
        sats = max(q["minimum_sats"], math.floor(raw) + (raw - math.floor(raw) >= 0.5))
        key = bill["payment_hash"]
        require(bill["network"] == "bc" and re.fullmatch("[a-f0-9]{64}", key) and key not in used
                and sats == q["sats"] > 0 and bill["amount_msat"] == q["amount_msat"] == sats * 1000,
                "invoice amount or duplicate payment hash")
        used.add(key)


def paid(steps, failed, used):
    step = measured(steps, "Paid notok" if failed else "Paid pass")
    invoices(step, 1, used)
    outcome, status = ("notok", "failed") if failed else ("ok", "passed")
    deltas(step, dict(ZERO, challenges=1, payments=1, redemptions=1,
                      received_msat=step["invoices"][0]["amount_msat"],
                      execute_402=1, execute_200=1, step_success=1 if failed else 2,
                      step_fail=int(failed), **{outcome: 1}))
    require(step["preimage_hash_matches_invoice"] is True and step["execution"] == outcome
            and step["phase"] == "execution_and_readback_complete", "payment or execution")
    report = step["report"]
    cid, run, filename = report["cid"], report["run_id"], report["file"]
    require(report["status"] == status and re.fullmatch(CID, cid)
            and re.fullmatch(r"[a-zA-Z0-9_-]{1,72}", run)
            and re.fullmatch(r"[A-Za-z0-9_+-][A-Za-z0-9_.+-]{0,159}\.(?:html|txt)", filename),
            "report identity")
    root = "/reports/" + cid + "/"
    requests(step, ("/execute_feature", 402), ("/execute_feature", 200),
             (root + "run.meta", 200), (root, 200), (root + quote(filename), 200))
    if failed:
        require(step["http"][1]["stream"] is True and step["footer_http_status"] == 400
                and step["expected_assertion"] == FAILURE, "streamed assertion failure")
    return root, run, filename, status


def feature(reports):
    lines = ["Feature: Read back the two paid LodgeiT 1.7.9 reports without replaying payment",
             "", "  Background:",
             f'    Given I am using server "{SITE}"',
             '    And I clear header "Authorization"',
             '    And I clear header "Cookie"',
             '    And I set "Cache-Control" header to "no-cache"',
             '    And I set "Accept" header to "application/json"',
             "", "  Scenario: Check the production revision",
             '    When I make a GET request to "/api/version"',
             '    Then the response status must be "200"',
             '    Then the json at path "$.version.release_version" must be "1.7.9"',
             f'    Then the json at path "$.version.git_sha" must be "{BUILD}"',
             '    Then the json at path "$.version.build_env" must be "prod"',
             '    Then the json at path "$.version.runtime_modified" must be "false"']
    for root, run, filename, status in reports:
        # The one-of step preserves numeric run IDs as strings during comparison.
        lines.extend(["", f"  Scenario: Retrieve the {status} report by content ID",
                      f'    When I make a GET request to "{root}run.meta"',
                      '    Then the response status must be "200"',
                      f'    Then the json at path "$.run_id" must be one of "{run}"',
                      f'    Then the json at path "$.status" must be "{status}"',
                      f'    Then the response must contain text "{FAILURE}"' if status == "failed"
                      else '    Then the json at path "$.result" must be "success"',
                      f'    When I make a GET request to "{root}"',
                      '    Then the response status must be "200"',
                      f'    Then the response must contain text "{filename}"',
                      '    Given I set "Accept" header to "text/html"',
                      f'    When I make a GET request to "{root}{quote(filename)}"',
                      '    Then the response status must be "200"'])
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("--sha256", required=True, help="trusted SHA-256 printed by bundle.py")
    parser.add_argument("-o", "--output", type=Path, help="create a new private .feature file instead of stdout")
    args = parser.parse_args()
    runs = records(args.bundle, args.sha256)
    checks = {mode: check_run(row) for mode, row in runs.items()}
    staged(runs["staged"], checks["staged"])
    used = set()
    quotes = measured(checks["quotes"], "Two identical unpaid quotes")
    invoices(quotes, 2, used)
    requests(quotes, ("/execute_feature", 402), ("/execute_feature", 402))
    deltas(quotes, dict(ZERO, challenges=2, execute_402=2))
    reports = [paid(checks[mode], mode == "paid-notok", used) for mode in ("paid-pass", "paid-notok")]
    require(reports[0][0] != reports[1][0] and reports[0][1] != reports[1][1], "duplicate paid run")
    source = feature(reports)
    if not args.output:
        print(source)
        return
    try:
        with open(args.output, "x", encoding="utf-8",
                  opener=lambda path, flags: os.open(path, flags, 0o600)) as out:
            print(source, file=out)
    except FileExistsError:
        raise SystemExit("Output already exists. Choose a new filename.") from None
    print("Five evidence records checked. Created", args.output)


if __name__ == "__main__":
    try:
        main()
    except OSError as exc:
        raise SystemExit(f"Cannot access {exc.filename}: {exc.strerror}") from None
    except (KeyError, ValueError, TypeError, IndexError, AttributeError,
            RuntimeError, zipfile.BadZipFile, ArithmeticError):
        raise SystemExit("Evidence check failed: malformed or incomplete 1.7.9 bundle") from None
