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
SLUG = r"[0-9]{2,3}-[a-z0-9]+(?:-[a-z0-9]+)*"
FAILURE_IMAGE = re.compile(r"pokeden-failure-(\w+)\.(test\w+?)(?:\.png)?(?:[ _]\d+[ _][A-Za-z0-9-]+)?\.png")
SUITES = ("ReviewSellerUITests", "ReviewWorkflowUITests", "ReviewShowUITests", "ReviewExplorerUITests")
# Scopes select whole XCTest methods. A walkthrough can cover more than one feature.
FOCUSED = {
    "lists": ("ReviewSellerUITests/testListsAndSavedMarket",
              "ReviewSellerUITests/testNewListAndEmptyState",
              "ReviewWorkflowUITests/testEditOneOfTwoCopies",
              "ReviewSellerUITests/testListSelectionAndDeleteReview",
              "ReviewSellerUITests/testListOutcomeAndOptions",
              "ReviewSellerUITests/testManualSearchAndConfirmation",
              "ReviewSellerUITests/testMissingPriceRecovery",
              "ReviewSellerUITests/testDraftOfferAndSessionRates",
              "ReviewSellerUITests/testLongListAndCheckoutControls",
              "ReviewSellerUITests/testOfferAndPurchaseReceipt",
              "ReviewSellerUITests/testCardResearchAndEditor"),
    "scanner": ("ReviewWorkflowUITests/testPhotoMatchAndReturnToCamera",
                "ReviewWorkflowUITests/testBinderPageAndSkip"),
    "binder": ("ReviewWorkflowUITests/testBinderPageAndSkip",),
    "photo": ("ReviewWorkflowUITests/testPhotoMatchAndReturnToCamera",
              "ReviewWorkflowUITests/testMissAndRetake",
              "ReviewWorkflowUITests/testHostedPhotoPreviewAndResult"),
    "scan-review": ("ReviewWorkflowUITests/testSavedBinderChecklist",
                    "ReviewExplorerUITests/testCompareMatches",
                    "ReviewExplorerUITests/testPatternPicker",
                    "ReviewExplorerUITests/testRecentScansAndEditor",
                    "ReviewExplorerUITests/testAccessibilityScanner"),
    "tags": ("ReviewSellerUITests/testPriceTagsWithoutPrinter",
             "ReviewSellerUITests/testTagSelectionEditorAndPreview",
             "ReviewSellerUITests/testSimulatedPrintOrder",
             "ReviewSellerUITests/testPriceTagsHubAndCustomDeal",
             "ReviewSellerUITests/testGradedTag",
             "ReviewSellerUITests/testSellerNameAndDesigner",
             "ReviewSellerUITests/testInventoryLabelsAndReview",
             "ReviewSellerUITests/testFinishedScansAndReplacementLabels",
             "ReviewSellerUITests/testQueuedLabelAndDraftProtection",
             "ReviewSellerUITests/testBulkTag",
             "ReviewSellerUITests/testLabelsFromInventoryList",
             "ReviewSellerUITests/testUncertainPrintAndRetryGuard"),
    "inventory": ("ReviewSellerUITests/testShowInventoryAndSale",
                  "ReviewShowUITests/testShowReadiness",
                  "ReviewShowUITests/testInventoryLotDetails",
                  "ReviewShowUITests/testInventoryMovePreview",
                  "ReviewShowUITests/testInventoryDeletionPreview",
                  "ReviewShowUITests/testCombinedInventoryAndExport",
                  "ReviewShowUITests/testSavedListIntake",
                  "ReviewShowUITests/testWebsiteImportPreview"),
    "budget": ("ReviewShowUITests/testBudgetSetup",
               "ReviewShowUITests/testBudgetAndCashEntry",
               "ReviewShowUITests/testProfitAndReceipts"),
    "transactions": ("ReviewSellerUITests/testOfferAndPurchaseReceipt",
                     "ReviewSellerUITests/testLongListAndCheckoutControls",
                     "ReviewSellerUITests/testShowInventoryAndSale",
                     "ReviewShowUITests/testShowRecordingDates",
                     "ReviewShowUITests/testTradeAndStockPicker"),
    "research": ("ReviewWorkflowUITests/testMarketAndGradedResearch",
                 "ReviewExplorerUITests/testResearchHubAndPSA",
                 "ReviewExplorerUITests/testMarketActivity",
                 "ReviewExplorerUITests/testMarketEvidence",
                 "ReviewExplorerUITests/testResearchHistory",
                 "ReviewSellerUITests/testCardResearchAndEditor"),
    "setup": ("ReviewWorkflowUITests/testStandaloneSetupAndScanHome",
              "ReviewExplorerUITests/testConnectedSetupGuide",
              "ReviewExplorerUITests/testDownloadSize",
              "ReviewExplorerUITests/testUnavailableDownloadSize"),
    "settings": ("ReviewWorkflowUITests/testSettingsAndFeatureAccess",
                 "ReviewExplorerUITests/testProfileAndPreferences",
                 "ReviewExplorerUITests/testScannerAndAPISettings",
                 "ReviewExplorerUITests/testPrinterAndDatabase",
                 "ReviewExplorerUITests/testWebsiteInventoryLocations",
                 "ReviewExplorerUITests/testPrinterTransferSettings",
                 "ReviewExplorerUITests/testHelpAndPrivacy"),
    "picking": ("ReviewWorkflowUITests/testPickListByGameAndLocation",
                "ReviewShowUITests/testSavedPickListProgress"),
    "count": ("ReviewWorkflowUITests/testReviewSavedPostShowCount",
              "ReviewShowUITests/testManualInventoryCheck"),
    "feedback": ("ReviewWorkflowUITests/testQuickFeedbackReturnsToScannerWithoutSending",
                 "ReviewExplorerUITests/testFeedbackPreview",
                 "ReviewExplorerUITests/testFeedbackHistory"),
}
SCOPES = ("quick", "full", *FOCUSED)


def review_targets(scope: str) -> list[str]:
    if scope not in SCOPES:
        raise ValueError(f"Unknown review scope {scope}")
    return ["CardShowScannerUITests/" + item for item in FOCUSED.get(scope, SUITES)]


def capture_names(source: str, target: str) -> list[str]:
    found = re.findall(r'reviewCapture\(\s*app,\s*"(' + SLUG + r')"\s*,', source)
    if not found or len(found) != source.count("reviewCapture("):
        raise ValueError(f"Expected literal review identifiers in {target}")
    return found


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
        names.extend(capture_names(source, target))
    if len(set(names)) != len(names):
        raise ValueError("Duplicate review screen identifier")
    return set(names)


def method_screens(scope: str) -> dict[str, set[str]]:
    """Expand each suite into independent XCTest invocations without dropping a screen."""
    targets = review_targets(scope)
    methods = {}
    pattern = r"^([ \t]+)func\s+(test\w+)\(\)[^{]*\{(.*?)^\1\}"
    for suite in SUITES:
        prefix = "CardShowScannerUITests/" + suite
        if not any(t == prefix or t.startswith(prefix + "/") for t in targets):
            continue
        source = (Path(__file__).resolve().parents[1] / "UITests" / (suite + ".swift")).read_text()
        matches = re.findall(pattern, source, re.MULTILINE | re.DOTALL)
        if prefix in targets and len(matches) != len(re.findall(r"\bfunc\s+test\w+\s*\(", source)):
            raise ValueError(f"Could not split every review method in {suite}")
        for _, name, body in matches:
            target = prefix + "/" + name
            if prefix not in targets and target not in targets:
                continue
            if target in methods:
                raise ValueError(f"Duplicate review method {target}")
            methods[target] = set(capture_names(body, target))
    if set().union(*methods.values()) != screens(scope):
        raise ValueError(f"Checkpoint methods do not cover {scope}")
    if scope in FOCUSED:
        return {target: methods[target] for target in targets}
    return methods


def review_methods(scope: str) -> list[str]:
    return list(method_screens(scope))


def selected_methods(scope: str, appearance: str | None = None,
                     appearances: list[str] | None = None) -> dict[str, set[str]]:
    """Use the union for a phone's build and only its failed methods for each test pass."""
    methods = method_screens(scope)
    raw = os.environ.get("SCANNER_REVIEW_RETRY")
    if raw is None:
        return methods

    def unique_keys(pairs):
        result = dict(pairs)
        if len(result) != len(pairs):
            raise ValueError("Duplicate retry appearance")
        return result

    plan = json.loads(raw, object_pairs_hook=unique_keys)
    if not isinstance(plan, dict) or not plan or not set(plan).issubset(APPEARANCES):
        raise ValueError("A retry requires a nonempty selection by appearance")
    if appearances is not None and set(plan) != set(appearances):
        raise ValueError("Retry appearances do not match this phone's requested appearances")
    if appearance is not None and appearance not in plan:
        raise ValueError(f"No retry methods for {appearance}")
    selected = {}
    for side, names in plan.items():
        if (not isinstance(names, list) or not names
                or not all(isinstance(name, str) and name in methods for name in names)
                or len(set(names)) != len(names)):
            raise ValueError(f"Expected distinct review methods in the {scope} scope for {side}")
        if appearance is None or side == appearance:
            selected.update((name, methods[name]) for name in names)
    return selected


def selected_screens(scope: str, appearance: str) -> set[str]:
    if "SCANNER_REVIEW_RETRY" not in os.environ:
        return screens(scope)
    return set().union(*selected_methods(scope, appearance).values())


def attachments(exports: Path, expected: set[str], failures: dict[str, Path] | None = None) -> dict:
    # Xcode uses opaque exported filenames and can append a UUID to the suggested name.
    manifest = json.loads((exports / "manifest.json").read_text())
    pairs = {}
    for test in manifest:
        for item in test.get("attachments", []):
            filename = item.get("exportedFileName")
            name = item.get("suggestedHumanReadableName") or filename
            if not isinstance(name, str):
                continue
            if failures is not None and (failure := FAILURE_IMAGE.fullmatch(name)):
                if isinstance(filename, str) and Path(filename).name == filename:
                    target = f"CardShowScannerUITests/{failure[1]}/{failure[2]}"
                    failures.setdefault(target, exports / filename)
                continue
            match = re.match(r"pokeden-(" + SLUG + r")(?=[._ ]|$)", name)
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


def capture_folder(output: Path, device: dict, appearance: str) -> Path:
    if device["model"] not in REVIEW_MODELS.get(device["device"], ()) or appearance not in APPEARANCES:
        raise ValueError("Unknown review configuration")
    destination = output / device["device"] / appearance
    if any(p.is_symlink() for p in (output, destination.parent, destination)):
        raise ValueError("Invalid capture destination")
    return destination


def export_failures(files: dict[str, Path], output: Path, device: dict, appearance: str,
                    scope: str, method: str | None) -> None:
    """Keep only the selected fixtures' named images, outside the required capture pairs."""
    if not files:
        return
    from ui_review_gallery import png_pixels
    try:
        destination = capture_folder(output / "failures", device, appearance)
        allowed = {method} if method else selected_methods(scope, appearance)
    except (OSError, ValueError):
        return
    for target, path in files.items():
        if target not in allowed:
            continue
        try:
            # Reject non-PNG, linked and oversized files and discard PNG metadata.
            _, _, pixels = png_pixels(path)
            destination.mkdir(parents=True, exist_ok=True)
            name = target.split("/", 1)[1].replace("/", ".") + ".png"
            with (destination / name).open("xb") as image:
                image.write(pixels)
        except (OSError, ValueError):
            # Optional evidence must never prevent export of the normal gallery.
            continue


def missing_pairs(folder: Path, device: dict, appearance: str, commit: str, expected: set[str]) -> list[str]:
    """Recheck checkpoints from disk, including their device and revision, on resume."""
    def valid(slug):
        png, meta = folder / (slug + ".png"), folder / (slug + ".json")
        try:
            if any(p.is_symlink() or not p.is_file() for p in (png, meta)):
                return False
            if png.stat().st_size > 32 * 1024 * 1024 or meta.stat().st_size > 256 * 1024:
                return False
            with png.open("rb") as image:
                if image.read(len(PNG)) != PNG:
                    return False
            row = json.loads(meta.read_bytes())
            return (row["slug"] == slug and isinstance(row["issues"], list) and isinstance(row["title"], str)
                    and row["commit"] == commit and row["appearance"] == appearance
                    and all(row[k] == device[k] for k in ("device", "model", "os")))
        except (OSError, ValueError, TypeError, KeyError):
            return False

    return sorted(slug for slug in expected if not valid(slug))


def report(device: dict, appearance: str, total: int, missing: list[str]) -> list[str]:
    print(f"{device['model']} · iOS {device['os']} · {appearance} · {total - len(missing)}/{total} captures")
    if missing:
        print("Missing or incomplete captures: " + ", ".join(missing), file=sys.stderr)
    return missing


def export(exports: Path, output: Path, device: dict, appearance: str, commit: str,
           scope: str = "full", method: str | None = None) -> list[str]:
    destination = capture_folder(output, device, appearance)
    if method is None:
        expected = selected_screens(scope, appearance)
    else:
        methods = selected_methods(scope, appearance)
        if method not in methods:
            raise ValueError(f"Method is not in the selected review scope: {method}")
        expected = methods[method]
        for slug in expected:
            if any(os.path.lexists(destination / (slug + ext)) for ext in (".json", ".png")):
                raise FileExistsError(f"Capture already exists for {slug}")
    destination.mkdir(parents=True, exist_ok=method is not None)
    failures = {}
    pairs = attachments(exports, expected, failures)
    export_failures(failures, output, device, appearance, scope, method)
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
        with (destination / (slug + ".json")).open("x") as metadata:
            metadata.write(json.dumps(row) + "\n")
        with (destination / (slug + ".png")).open("xb") as image:
            image.write(pair["png"])
    if method is None:
        return report(device, appearance, len(expected), missing)
    planned = set().union(*methods.values())
    absent = missing_pairs(destination, device, appearance, commit, planned)
    print(f"Checkpoint {appearance} · {len(planned) - len(absent)}/{len(planned)} captures")
    missing = sorted(expected.intersection(absent))
    if missing:
        print(f"Incomplete checkpoint for {method}: " + ", ".join(missing), file=sys.stderr)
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
    capture.add_argument("--method", help="Export one selected XCTest method and report cumulative progress.")
    for action in (capture, commands.add_parser("finish")):
        action.add_argument("selection", type=Path)
        action.add_argument("appearance", choices=APPEARANCES)
        action.add_argument("output", type=Path)
        action.add_argument("--scope", choices=SCOPES, default="full")
    targets = commands.add_parser("targets")
    targets.add_argument("scope", choices=SCOPES)
    targets.add_argument("--appearances", nargs="+", choices=APPEARANCES)
    targets.add_argument("--for-appearance", choices=APPEARANCES)
    commands.add_parser("methods").add_argument("scope", choices=SCOPES)
    commands.add_parser("coverage").add_argument("gallery", type=Path)
    args = parser.parse_args()
    if args.command == "targets":
        if "SCANNER_REVIEW_RETRY" in os.environ:
            print(*selected_methods(args.scope, args.for_appearance, args.appearances), sep="\n")
        else:
            print(*review_targets(args.scope), sep="\n")
        return 0
    if args.command == "methods":
        print(*review_methods(args.scope), sep="\n")
        return 0
    if args.command == "coverage":
        return int(not coverage(args.gallery))
    device = json.loads(args.selection.read_text())
    commit = os.environ.get("GITHUB_SHA") or "local"
    if args.command == "finish":
        folder = capture_folder(args.output, device, args.appearance)
        expected = selected_screens(args.scope, args.appearance)
        missing = missing_pairs(folder, device, args.appearance, commit, expected)
        return int(bool(report(device, args.appearance, len(expected), missing)))
    return int(bool(export(args.exports, args.output, device, args.appearance, commit,
                           scope=args.scope, method=args.method)))


if __name__ == "__main__":
    sys.exit(main())
