"""Export only named PokeDen screenshots and their audit metadata from xcresulttool."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import sys

from prepare_ui_simulator import REVIEW_MODELS

APPEARANCES = ("light", "dark")
PNG = b"\x89PNG\r\n\x1a\n"
SLUG = r"[0-9]{2}-[a-z0-9]+(?:-[a-z0-9]+)*"
SUITES = ("ReviewSellerUITests", "ReviewWorkflowUITests")
# Scopes select whole XCTest methods. A walkthrough can cover more than one feature.
FOCUSED = {
    "lists": ("ReviewSellerUITests/testListsAndSavedMarket",
              "ReviewSellerUITests/testLongListAndCheckoutControls",
              "ReviewSellerUITests/testOfferAndPurchaseReceipt",
              "ReviewSellerUITests/testCardResearchAndEditor"),
    "scanner": ("ReviewWorkflowUITests/testPhotoMatchAndReturnToCamera",
                "ReviewWorkflowUITests/testBinderPageAndSkip"),
    "binder": ("ReviewWorkflowUITests/testBinderPageAndSkip",),
    "tags": ("ReviewSellerUITests/testPriceTagsWithoutPrinter",
             "ReviewSellerUITests/testTagSelectionEditorAndPreview",
             "ReviewSellerUITests/testSimulatedPrintOrder"),
    "inventory": ("ReviewSellerUITests/testShowInventoryAndSale",),
    "transactions": ("ReviewSellerUITests/testOfferAndPurchaseReceipt",
                     "ReviewSellerUITests/testLongListAndCheckoutControls",
                     "ReviewSellerUITests/testShowInventoryAndSale"),
    "research": ("ReviewWorkflowUITests/testMarketAndGradedResearch",
                 "ReviewSellerUITests/testCardResearchAndEditor"),
    "setup": ("ReviewWorkflowUITests/testStandaloneSetupAndScanHome",),
    "settings": ("ReviewWorkflowUITests/testSettingsAndFeatureAccess",),
    "picking": ("ReviewWorkflowUITests/testPickListByGameAndLocation",),
    "count": ("ReviewWorkflowUITests/testReviewSavedPostShowCount",),
    "feedback": ("ReviewWorkflowUITests/testQuickFeedbackReturnsToScannerWithoutSending",),
}
SCOPES = ("quick", "full", *FOCUSED)


def review_targets(scope: str) -> list[str]:
    if scope not in SCOPES:
        raise ValueError(f"Unknown review scope {scope}")
    return ["CardShowScannerUITests/" + item for item in FOCUSED.get(scope, SUITES)]


def screens(scope: str = "full") -> set[str]:
    # Keep the Swift capture sites as the inventory of expected review screens.
    names = []
    sources = {}
    for target in review_targets(scope):
        suite, _, method = target.split("/", 1)[1].partition("/")
        if suite not in sources:
            sources[suite] = (Path(__file__).resolve().parents[1] / "UITests" / (suite + ".swift")).read_text()
        source = sources[suite]
        if method:
            # Bound each method by its own closing brace at the declaration's indentation.
            pattern = r"^([ \t]+)func\s+" + re.escape(method) + r"\(\)[^{]*\{(.*?)^\1\}"
            match = re.search(pattern, source, re.MULTILINE | re.DOTALL)
            if not match:
                raise ValueError(f"Missing review method {target}")
            source = match[2]
        found = re.findall(r'reviewCapture\(\s*app,\s*"(' + SLUG + r')"\s*,', source)
        if not found or len(found) != source.count("reviewCapture("):
            raise ValueError(f"Expected literal review identifiers in {target}")
        names.extend(found)
    if len(set(names)) != len(names):
        raise ValueError("Duplicate review screen identifier")
    return set(names)


def attachments(exports: Path, expected: set[str]) -> dict:
    # Xcode uses opaque exported filenames and can append a UUID to the suggested name.
    manifest = json.loads((exports / "manifest.json").read_text())
    pairs = {}
    for test in manifest:
        for item in test.get("attachments", []):
            filename = item["exportedFileName"]
            match = re.match(r"pokeden-(" + SLUG + r")(?=[._ ]|$)",
                             item.get("suggestedHumanReadableName") or filename)
            if not match or match[1] not in expected:
                continue
            path = exports / filename
            if (Path(filename).name != filename or path.is_symlink() or not path.is_file()
                    or path.stat().st_size > 32 * 1024 * 1024):
                raise ValueError("Invalid exported attachment path or size")
            data = path.read_bytes()
            kind = "png" if data.startswith(PNG) else "json"
            pair = pairs.setdefault(match[1], {})
            if kind in pair:
                raise ValueError(f"Duplicate {kind} for {match[1]}")
            pair[kind] = data
    return pairs


def export(exports: Path, output: Path, device: dict, appearance: str, commit: str,
           scope: str = "full") -> list[str]:
    if device["model"] not in REVIEW_MODELS[device["device"]] or appearance not in APPEARANCES:
        raise ValueError("Unknown review configuration")
    expected = screens() if scope == "full" else screens(scope)
    destination = output / device["device"] / appearance
    destination.mkdir(parents=True, exist_ok=False)
    pairs = attachments(exports, expected)
    missing = []
    for slug in sorted(expected):
        pair = pairs.get(slug, {})
        if not pair.get("png") or not pair.get("json") or len(pair["json"]) > 256 * 1024:
            missing.append(slug)
            continue
        try:
            info = json.loads(pair["json"])
            if info["slug"] != slug or not isinstance(info["issues"], list):
                raise ValueError("Invalid review metadata")
            row = dict(slug=slug, title=info["title"], issues=info["issues"], appearance=appearance,
                       device=device["device"], model=device["model"], os=device["os"], commit=commit)
        except (ValueError, TypeError, KeyError):
            missing.append(slug)
            continue
        (destination / (slug + ".json")).write_text(json.dumps(row) + "\n")
        (destination / (slug + ".png")).write_bytes(pair["png"])
    print(f"{device['model']} · iOS {device['os']} · {appearance} · {len(expected) - len(missing)}/{len(expected)} captures")
    if missing:
        print("Missing or incomplete captures: " + ", ".join(missing), file=sys.stderr)
    return missing


def coverage(gallery: Path) -> bool:
    expected = screens()
    summary = json.loads((gallery / "summary.json").read_text())
    total = len(expected) * len(REVIEW_MODELS) * len(APPEARANCES)
    lines = ["## PokeDen simulator review", "",
             f"**{summary['captures']} of {total} screenshots** · {summary['findings']} accessibility findings "
             f"across {summary['flagged']} captures · {summary['changed']} of {summary['compared']} comparisons changed.",
             "", "Download **PokeDen-UI-Review**, unzip it and open **index.html**. "
             "Review flags are leads to inspect. Check the simulator jobs for any failed steps.", "",
             "| Size | Mode | Captured | Missing screens |", "|---|---|---:|---|"]
    complete = summary["captures"] == total
    for device in REVIEW_MODELS:
        for appearance in APPEARANCES:
            folder = gallery / device / appearance
            missing = sorted(slug for slug in expected
                             if not all((folder / (slug + ext)).is_file() for ext in (".json", ".png")))
            complete &= not missing
            lines.append(f"| {device} | {appearance} | {len(expected) - len(missing)}/{len(expected)} "
                         f"| {', '.join(missing) or '—'} |")
    report = "\n".join(lines) + "\n"
    (gallery / "coverage.md").write_text(report)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as output:
            output.write(report)
    print(report)
    return complete


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    capture = commands.add_parser("export")
    capture.add_argument("exports", type=Path)
    capture.add_argument("selection", type=Path)
    capture.add_argument("appearance", choices=APPEARANCES)
    capture.add_argument("output", type=Path)
    capture.add_argument("--scope", choices=SCOPES, default="full")
    commands.add_parser("targets").add_argument("scope", choices=SCOPES)
    commands.add_parser("coverage").add_argument("gallery", type=Path)
    args = parser.parse_args()
    if args.command == "targets":
        print(*review_targets(args.scope), sep="\n")
        return 0
    if args.command == "coverage":
        return int(not coverage(args.gallery))
    device = json.loads(args.selection.read_text())
    return int(bool(export(args.exports, args.output, device, args.appearance,
                           os.environ.get("GITHUB_SHA") or "local", scope=args.scope)))


if __name__ == "__main__":
    sys.exit(main())
