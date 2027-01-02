#!/usr/bin/env python3
"""Build a portable simulator review from paired screenshot and audit attachments."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import struct
import subprocess
import tempfile
import zlib

try:
    from PIL import Image, ImageChops, ImageOps
except ModuleNotFoundError as error:
    if error.name != "PIL":
        raise
    Image = ImageChops = ImageOps = None


DEVICES = ("compact", "standard", "large")
APPEARANCES = ("light", "dark")
SLUG = re.compile(r"[0-9]{2,3}-[a-z0-9]+(?:-[a-z0-9]+)*")
IDENTITY = ("slug", "device", "model", "os", "appearance")
IMAGE_ERRORS = (ValueError, OSError, SyntaxError, RecursionError, subprocess.SubprocessError)
if Image is not None:
    IMAGE_ERRORS += (Image.DecompressionBombError,)
MAX_PNG_BYTES = 32 * 1024 * 1024
MAX_PIXELS = 16_000_000


def require_file(path: Path, limit: int) -> None:
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"Missing or non-regular {path.suffix} file")
    if path.stat().st_size > limit:
        raise ValueError(f"Oversized {path.suffix} file")


def metadata(path: Path) -> dict:
    require_file(path, 256 * 1024)
    data = json.loads(path.read_text(encoding="utf-8"))

    def field(obj, key):
        value = obj.get(key) if isinstance(obj, dict) else None
        if not isinstance(value, str) or not value.strip() or len(value) > 4096:
            raise ValueError(f"Invalid {key}")
        return value

    row = {key: field(data, key) for key in (*IDENTITY, "title", "commit")}
    if row["slug"] != path.stem or not SLUG.fullmatch(row["slug"]):
        raise ValueError("Screen identifier differs from the filename")
    if row["device"] not in DEVICES or row["appearance"] not in APPEARANCES:
        raise ValueError("Unrecognized device or appearance")
    if not isinstance(data.get("issues"), list):
        raise ValueError("Missing audit results")
    row["issues"] = [{key: field(issue, key) for key in ("kind", "message")}
                     for issue in data["issues"]]
    return row


def screenshot(path: Path) -> Image.Image:
    require_file(path, MAX_PNG_BYTES)
    with Image.open(path, formats=["PNG"]) as source:
        if source.width * source.height > MAX_PIXELS or source.is_animated:
            raise ValueError("Unsupported screenshot dimensions or animation")
        # Compare visible pixels and discard unrelated image metadata.
        image = source.convert("RGB")
        if "A" in source.getbands() or "transparency" in source.info:
            image.paste("white", mask=ImageOps.invert(source.convert("RGBA").getchannel("A")))
        image.info.clear()
        return image


def png_pixels(path: Path) -> tuple[int, int, bytes]:
    """Bound the image before decoding and discard ancillary metadata on export."""
    require_file(path, MAX_PNG_BYTES)
    data = path.read_bytes()
    if len(data) < 33 or data[:16] != b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR":
        raise ValueError("Expected a PNG screenshot")
    width, height = struct.unpack_from(">II", data, 16)
    if not width or not height or width * height > MAX_PIXELS:
        raise ValueError("Unsupported screenshot dimensions")
    position = 8
    clean = bytearray(data[:position])
    has_pixels = False
    while position + 12 <= len(data):
        count, kind = struct.unpack_from(">I4s", data, position)
        end = position + 12 + count
        if end > len(data) or (position != 8 and kind == b"IHDR"):
            raise ValueError("Invalid PNG chunk")
        if kind in (b"acTL", b"fcTL", b"fdAT"):
            raise ValueError("Animated screenshots are unsupported")
        if kind in (b"IHDR", b"PLTE", b"tRNS", b"IDAT", b"IEND"):
            if zlib.crc32(data[position + 4:end - 4]) != struct.unpack_from(">I", data, end - 4)[0]:
                raise ValueError("Invalid PNG checksum")
            clean.extend(data[position:end])
        has_pixels |= kind == b"IDAT" and count > 0
        if kind == b"IEND":
            if count == 0 and has_pixels:
                return width, height, bytes(clean)
            break
        position = end
    raise ValueError("Incomplete PNG screenshot")


def mac_screenshot(path: Path) -> tuple[int, int, bytes]:
    """Use the system image decoder on Macs without Python imaging packages."""
    width, height, data = png_pixels(path)
    with tempfile.TemporaryDirectory() as folder:
        source, target = Path(folder) / "input.png", Path(folder) / "output.png"
        source.write_bytes(data)
        subprocess.run(["/usr/bin/sips", "-s", "format", "png", str(source), "--out", str(target)],
                       check=True, timeout=20, stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        w, h, clean = png_pixels(target)
        if (w, h) != (width, height):
            raise ValueError("Screenshot dimensions changed during conversion")
        return w, h, clean


def compare(row: dict, image: Image.Image, path: Path, baseline: Path, output: Path,
            *, local: bool = False) -> dict:
    prior = baseline / path
    if prior.parent.parent.is_symlink() or prior.parent.is_symlink():
        raise ValueError("Baseline directory contains a symbolic link")
    if not prior.exists():
        return {"reason": "No baseline for this screen"}
    before = metadata(prior)
    if any(row[key] != before[key] for key in IDENTITY):
        return {"reason": "Different baseline device, OS or appearance"}
    previous = screenshot(prior.with_suffix(".png"))
    if previous.size != image.size:
        return {"reason": "Different screenshot dimensions"}

    red, green, blue = ImageChops.difference(image, previous).split()
    difference = ImageChops.lighter(ImageChops.lighter(red, green), blue)
    pixels = image.width * image.height
    changed = pixels - difference.histogram()[0]
    result = {"previousCommit": before["commit"], "changedPixels": changed,
              "percent": 100 * changed / pixels}
    if changed:
        directory = Path("comparison") / path.parent
        (output / directory).mkdir(parents=True, exist_ok=True)
        result["previous"] = (directory / f"{path.stem}-previous.png").as_posix()
        result["diff"] = (directory / f"{path.stem}-diff.png").as_posix()
        previous.save(output / result["previous"], compress_level=1 if local else -1)
        overlay = ImageOps.colorize(ImageOps.grayscale(image), "#101b2b", "#516174")
        overlay.paste("#ff7279", mask=difference.point(lambda v: 255 if v else 0))
        overlay.save(output / result["diff"], compress_level=1 if local else -1)
    return result


# Preserve old checkpoint numbers for comparisons across releases.
AREAS = {
    "Setup": {1, 2, 3, 4, 5, 6, 7},
    "Scanner": {10, 11, 12, 13, 16, 18, 19, 191, *range(160, 167)},
    "Binder": {14, 15, 17},
    "Lists and offers": {*range(20, 26), *range(100, 110), *range(120, 124), 190},
    "Price tags": {*range(30, 36), *range(110, 120), *range(124, 130), *range(180, 185)},
    "Show and inventory": {40, 41, 42, 43, 130, *range(140, 146), 149, 150, 177, 178, 179},
    "Transactions": {50, 51, 52, 138, 139, 175, 176},
    "Budget and profit": {*range(131, 138)},
    "Counts": {70, 71, 72, 146, 147, 148, 158},
    "Picking": {75, 76, 77, *range(151, 158)},
    "Research": {*range(80, 90), 170},
    "Settings": {90, 91, *range(93, 100), 171, *range(185, 190)},
    "Feedback": {92, 172, 173, 174},
}
AREA_BY_STEP = {step: name for name, steps in AREAS.items() for step in steps}


def screen_area(slug: str) -> str:
    return AREA_BY_STEP.get(int(slug.split("-", 1)[0]), "Other")


def build_gallery(source: Path, output: Path, baseline: Path | None = None,
                  expected: set[str] | None = None, *, devices=DEVICES, appearances=APPEARANCES,
                  audited: bool = True, local: bool = False, failed_runs=(), cancelled=(),
                  recognition: str | None = None, expected_by_row=None) -> dict:
    """Keep partial runs inspectable. The caller checks the expected capture matrix."""
    if Image is None and not local:
        raise ValueError("Install Pillow from scripts/requirements-ci.txt to build this gallery")
    devices, appearances = tuple(devices), tuple(appearances)
    if not devices or not set(devices).issubset(DEVICES):
        raise ValueError("Choose at least one supported device size")
    if not appearances or not set(appearances).issubset(APPEARANCES):
        raise ValueError("Choose at least one supported appearance")
    # A retry may request different screens for each phone and appearance.
    # A normal gallery without a screen list accepts all slugs in its selected rows.
    plan = {}
    for device in devices:
        for appearance in appearances:
            required = expected
            if expected_by_row is not None:
                required = set(expected_by_row.get(device, {}).get(appearance, ()))
                if expected is not None:
                    required.intersection_update(expected)
                if not required:
                    continue
            plan[device, appearance] = required
    if not source.is_dir() or source.is_symlink():
        raise ValueError("Input must be a directory")
    if output.is_symlink() or (output.exists() and (not output.is_dir() or any(output.iterdir()))):
        raise ValueError("Choose a new or empty output directory")
    if baseline and baseline.is_symlink():
        raise ValueError("Baseline must not be a symbolic link")
    for root in filter(None, (source, baseline)):
        if output.resolve().is_relative_to(root.resolve()) or root.resolve().is_relative_to(output.resolve()):
            raise ValueError("Use separate input, output and baseline directories")
    output.mkdir(parents=True, exist_ok=True)
    warnings, captures = [], []
    if cancelled:
        warnings.append("Cancelled phone jobs · " + ", ".join(cancelled) + ". This review is incomplete.")
    if failed_runs:
        warnings.append("Review steps failed on " + ", ".join(failed_runs) + ". Check this run’s Xcode logs.")
    seen = set()
    comparison_skipped = Image is None and baseline is not None
    if comparison_skipped:
        warnings.append("Pixel comparison was skipped because Pillow is unavailable. Current screenshots are shown.")
        baseline = None
    elif baseline and not baseline.is_dir():
        warnings.append("The requested baseline folder is missing.")
        baseline = None

    # rglob does not follow directory symlinks. Validate identifiers before
    # using them in output paths. Never copy HTML or scripts from an artifact.
    attachments = sorted({p.with_suffix(".json") for p in source.rglob("[0-9][0-9]*-*")
                          if p.suffix in {".json", ".png"}})
    for attachment in attachments:
        try:
            row = metadata(attachment)
            required = plan.get((row["device"], row["appearance"]), ())
            if required is not None and row["slug"] not in required:
                raise ValueError("Outside the requested review")
            path = Path(row["device"]) / row["appearance"] / attachment.name
            if path in seen:
                raise ValueError("Duplicate capture")
            if Image is None:
                width, height, png = mac_screenshot(attachment.with_suffix(".png"))
            else:
                image = screenshot(attachment.with_suffix(".png"))
                width, height = image.size
        except IMAGE_ERRORS as exc:
            warnings.append(f"Skipped {attachment.name} · {exc if isinstance(exc, ValueError) else 'Unreadable attachment'}")
            continue
        seen.add(path)
        (output / path.parent).mkdir(parents=True, exist_ok=True)
        (output / path).write_text(json.dumps(row, indent=2) + "\n", encoding="utf-8")
        target = output / path.with_suffix(".png")
        if Image is None:
            target.write_bytes(png)
        else:
            image.save(target, compress_level=1 if local else -1)
        row.update(src=path.with_suffix(".png").as_posix(), width=width, height=height)
        if baseline:
            try:
                row.update(compare(row, image, path, baseline, output, local=local))
            except IMAGE_ERRORS:
                row["reason"] = "Unreadable baseline"
                warnings.append(f"Could not compare {path.as_posix()}")
        else:
            row["reason"] = "No comparison" if comparison_skipped else "No baseline"
        row["area"] = screen_area(row["slug"])
        captures.append(row)

    order = [*AREAS, "Other"]
    captures.sort(key=lambda r: (order.index(r["area"]), int(r["slug"].split("-", 1)[0]), r["slug"],
                                 APPEARANCES.index(r["appearance"]), DEVICES.index(r["device"])))
    if not captures and not cancelled:
        warnings.append("No usable screenshots were collected. Check the simulator run logs.")
    for (device, appearance), required in plan.items():
        if device in cancelled or not required:
            continue
        missing = [slug for slug in sorted(required)
                   if Path(device) / appearance / (slug + ".json") not in seen]
        if missing:
            warnings.append(f"{device} · {appearance} · Missing " + ", ".join(missing))
    summary = {
        "captures": len(captures),
        "screens": len({r["slug"] for r in captures}),
        "findings": sum(len(r["issues"]) for r in captures),
        "flagged": sum(bool(r["issues"]) for r in captures),
        "compared": sum("percent" in r for r in captures),
        "changed": sum(bool(r.get("changedPixels")) for r in captures),
        "warnings": warnings,
    }
    planned = {}
    for required in plan.values():
        for slug in required or ():
            planned.setdefault(screen_area(slug), []).append(slug)
    if planned:
        # Include areas with zero images. Exclude extra screenshots from other runs.
        summary["features"] = []
        for area in order:
            slugs = planned.get(area)
            if slugs:
                rows = [r for r in captures if r["area"] == area]
                summary["features"].append({
                    "area": area, "screens": len(set(slugs)), "expected": len(slugs),
                    "captures": len(rows), "flagged": sum(bool(r["issues"]) for r in rows),
                })
    if recognition is not None:
        summary["recognition"] = recognition
    if local or not audited:
        summary["audited"] = audited
    if comparison_skipped:
        summary["comparisonSkipped"] = True
    (output / "summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    # Escape the HTML raw-text terminator, including in issue messages and filenames.
    payload = json.dumps({"summary": summary, "captures": captures}).replace("<", "\\u003c")
    (output / "index.html").write_text(PAGE.replace("__REVIEW__", payload), encoding="utf-8")
    return summary


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--baseline", type=Path)
    parser.add_argument("--check-screens", action="store_true", help="List missing walkthrough screens in the gallery")
    args = parser.parse_args()
    try:
        expected = None
        if args.check_screens:
            from ui_review_capture import screens
            expected = screens()
        summary = build_gallery(args.input, args.output, args.baseline, expected)
        if args.check_screens:
            from review_diagnostics import hosted_gallery
            hosted_gallery(args.input, args.output, summary)
    except (OSError, ValueError) as exc:
        parser.error(str(exc))
    print(f"{summary['screens']} screens · {summary['captures']} captures · "
          f"{summary['findings']} findings · {summary['changed']} of {summary['compared']} compared images changed · "
          f"{len(summary['warnings'])} warnings")


PAGE = r"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src 'self' file:; style-src 'unsafe-inline'; script-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
<title>PokeDen · Simulator review</title>
<style>
:root { color-scheme:light; --ink:#152038; --muted:#56647c; --line:#dbe1eb; --teal:#086559; --purple:#5142ad }
* { box-sizing:border-box }
body { margin:0; font:15px/1.45 system-ui,sans-serif; color:var(--ink); background:#f3f6f9 }
h1,h2,h3,p { margin:0 }
h1 { font-size:clamp(1.6rem,4vw,2.6rem); letter-spacing:-.04em }
h2 { font-size:1.25rem; letter-spacing:-.02em }
header { background:#132139; color:white; padding:30px 0 }
.wrap { width:min(1140px,92%); margin:auto }
.flex { display:flex; gap:10px; align-items:center; flex-wrap:wrap }
.spread { justify-content:space-between }
.brand { font-size:.75rem; font-weight:750; letter-spacing:.14em; text-transform:uppercase; color:#81e2d3 }
.stats { display:flex; flex-wrap:wrap; gap:12px 30px; color:#c9d6ef; margin:16px 0 }
.stats strong { color:white; margin-right:6px; font-size:1.15rem }
.hint { font-size:.85rem; color:#b9c8e0; max-width:84ch }
.small { font-size:.85rem; color:var(--muted) }
button,input,select { font:inherit; background:white; border:1px solid #c2ccda; border-radius:9px; color:inherit; padding:8px 12px; min-height:42px }
button,select { cursor:pointer; font-weight:550 }
button:hover { border-color:var(--teal); color:var(--teal) }
button[aria-pressed=true] { color:white; background:var(--teal); border-color:var(--teal) }
:focus-visible { outline:3px solid #5a67f3; outline-offset:3px }
button:disabled { opacity:.45; cursor:default }
#filters { z-index:1; background:#f3f6f9; padding:16px 0; border-bottom:1px solid var(--line) }
#filters>* { flex:1 0 auto; max-width:100% }
#search { flex:3 1 230px; min-width:0 }
#notice { margin:14px 0 }
main { padding-bottom:64px }
section { margin-top:28px }
.step { font:600 .88rem ui-monospace,monospace; color:var(--teal); background:#ddf0ed; border-radius:8px; padding:6px 9px }
.grid { display:grid; grid-template-columns:repeat(3,minmax(0,1fr)); align-items:start; gap:16px; margin-top:14px }
.overview section { min-width:0; margin-top:0 }
.overview section>.flex { flex-wrap:nowrap }
.overview h2 { font-size:1.05rem; overflow-wrap:anywhere }
.overview article { margin-top:10px }
@media (min-width:541px) { .overview section>.flex { min-height:4.7rem } }
article { overflow:hidden; padding:14px; background:white; border:1px solid var(--line); border-radius:18px; box-shadow:0 3px 9px #13213906 }
.shot { width:100%; border:none; background:#e9edf4; border-radius:10px; margin:12px 0; padding:12px; display:block; cursor:zoom-in }
.shot:hover { box-shadow:0 0 0 2px var(--teal) }
.shot img { display:block; margin:auto; width:100%; max-height:595px; object-fit:contain }
.tag { font-size:.8rem; font-weight:650; border-radius:6px; padding:4px 8px; background:#f0f2f6; color:#485775 }
.change { color:var(--purple); background:#edeafe }
.issue,details { background:#fff3df; color:#793e07; border-radius:9px; padding:10px; font-size:.9rem; margin-top:10px }
summary { cursor:pointer; font-weight:650 }
#coverage { background:white; color:var(--ink); border:1px solid var(--line); padding:14px; overflow:auto }
#coverage table { width:100%; border-collapse:collapse; margin-top:10px; font-variant-numeric:tabular-nums }
#coverage td, #coverage th { text-align:right; padding:8px 6px; border-bottom:1px solid var(--line) }
#coverage tr>*:first-child { text-align:left }
#coverage button { background:none; color:var(--teal); text-align:left; border:none; padding:4px 0; text-decoration:underline }
#coverage .short { font-weight:700; color:#98430d }
p,strong,li,h2 { overflow-wrap:anywhere }
dialog { width:min(1100px,98%); max-width:100%; height:94dvh; max-height:98dvh; padding:0; border-radius:18px; border:none; color:var(--ink) }
dialog::backdrop { background:#081426cb }
body:has(dialog[open]) { overflow:hidden }
.panel { display:flex; flex-direction:column; height:100% }
.bar { padding:12px 16px }
.inspect { flex:1; overflow:auto; background:#e3e9f1; padding:12px }
#full { display:block; margin:auto; width:100%; height:100%; object-fit:contain; cursor:zoom-in }
#full.zoom { width:auto; height:auto; cursor:zoom-out }
#issues { max-height:18dvh; overflow:auto; margin:0 16px 12px }
#variant { max-width:100%; flex:1; min-width:185px }
@media (min-width:850px) { #filters { position:sticky; top:0 } }
@media (max-width:780px) { .grid { grid-template-columns:repeat(2,minmax(0,1fr)) } }
@media (max-width:540px) {
 .grid { grid-template-columns:1fr }
 .bar,article { padding:10px }
 .flex { gap:6px }
 button,select { font-size:.9rem; padding:7px }
 .stats { gap:8px 16px }
}
</style>
</head>
<body>
<header>
 <div class="wrap">
  <div class="flex spread"><div class="brand">PokeDen Collectibles</div><span class="hint" id="commit"></span></div>
  <h1>Simulator review</h1>
  <div class="stats" id="stats"></div>
  <p class="hint">Choose a screenshot to inspect it. Use the arrow keys to move between screens on the same phone. Pixel changes can include dates and status icons. Check flagged controls before treating them as bugs.</p>
 </div>
</header>
<main class="wrap">
 <noscript>Enable JavaScript to browse this offline gallery.</noscript>
 <div id="recognition" class="small"></div>
 <details id="coverage" hidden>
  <summary id="coverage-title">Coverage by feature</summary>
  <table>
   <thead><tr><th scope="col">Feature</th><th scope="col">Screens</th><th scope="col">Captures</th><th scope="col">Flagged</th></tr></thead>
   <tbody id="feature-rows"></tbody>
  </table>
 </details>
 <div id="warnings"></div>
 <form class="flex" id="filters">
  <input aria-label="Search screens and findings" placeholder="Search screens or findings" id="search" type="search">
  <select aria-label="Feature" id="area"><option value="">All features</option></select>
  <select aria-label="Device size" id="device"><option value="">All sizes</option><option value="compact">Compact</option><option value="standard">Standard</option><option value="large">Large</option></select>
  <select aria-label="Appearance" id="appearance"><option value="">Both appearances</option><option value="light">Light</option><option value="dark">Dark</option></select>
  <select aria-label="Review status" id="status"><option value="">All captures</option><option value="issues">With findings</option><option value="changes">Changed</option><option value="missing">No comparison</option></select>
  <button type="reset">Reset</button>
 </form>
 <div class="small" id="notice" role="status"></div>
 <div id="screens"></div>
</main>
<dialog id="viewer" aria-labelledby="title">
 <div class="panel">
  <div class="bar flex spread">
   <h2 id="title"></h2>
   <div class="flex">
    <button id="prev" aria-label="Previous screen">←</button>
    <span id="position" class="small"></span>
    <button id="next" aria-label="Next screen">→</button>
    <button id="close" autofocus>Close</button>
   </div>
  </div>
  <div class="bar flex">
   <select aria-label="Screen variant" id="variant"></select>
   <div class="flex" id="versions"></div>
   <button id="zoom">Actual size</button>
  </div>
  <div class="inspect"><img id="full" alt=""></div>
  <div class="bar small" id="caption" aria-live="polite"></div>
  <div id="issues"></div>
 </div>
</dialog>
<script type="application/json" id="data">__REVIEW__</script>
<script>
"use strict";
const $ = id => document.getElementById(id);
const {summary, captures} = JSON.parse($("data").textContent);
function node(tag, text = "", cls = "") {
  const element = document.createElement(tag);
  element.textContent = text;
  element.className = cls;
  return element;
}
const capital = name => name[0].toUpperCase() + name.slice(1);
const deviceName = r => capital(r.device) + " · " + capital(r.appearance);
const deviceInfo = r => r.model + " · iOS " + r.os;
const title = r => r.slug.split("-")[0] + " · " + r.title;
function change(r) {
  if (r.reason) return r.reason;
  if (!r.changedPixels) return "Identical pixels";
  return (r.percent < 0.01 ? "<0.01" : r.percent.toFixed(2)) + "% changed";
}
function findings(parent, r) {
  for (const item of r.issues) {
    const alert = node("div", "", "issue");
    alert.append(node("strong", item.kind), node("p", item.message));
    parent.append(alert);
  }
}
$("commit").textContent = [...new Set(captures.map(r => r.commit.slice(0,9)))].join(" · ");
const skippedAudits = summary.audited === false;
if (skippedAudits) $("status").querySelector('option[value="issues"]').remove();
const recognition = {
  passed: "Photo checks passed on five binder pages and 39 individual crops against saved references. Screen previews use replayed results.",
  skipped: "Replayed photos only. See the review log for missing recognition dependencies.",
  failed: "Photo checks failed. The screenshots show replayed results. Check the run log."
};
$("recognition").textContent = recognition[summary.recognition] || "";
for (const name of new Set(captures.map(r => r.area))) {
  const count = new Set(captures.filter(r => r.area === name).map(r => r.slug)).size;
  $("area").add(new Option(name + " (" + count + ")", name));
}
for (const key of ["area","device","appearance"]) {
  const available = new Set(captures.map(r => r[key]));
  $(key).hidden = available.size < 2;
  for (const option of Array.from($(key).options)) {
    if (option.value && !available.has(option.value)) option.remove();
  }
}
if (summary.features?.length) {
  const total = summary.features.reduce((sum, item) => sum + item.expected, 0);
  $("coverage").hidden = false;
  $("coverage-title").textContent = "Coverage by feature · " + summary.captures + " of " + total + " captures";
  for (const item of summary.features) {
    const row = node("tr"), cell = node("th");
    cell.scope = "row";
    if (item.captures && !$("area").hidden) {
      const jump = node("button", item.area);
      jump.onclick = () => {
        $("filters").reset();
        $("area").value = item.area;
        render();
        $("filters").scrollIntoView();
        $("area").focus({preventScroll:true});
      };
      cell.append(jump);
    } else {
      cell.textContent = item.area;
    }
    row.append(cell, node("td", item.screens),
               node("td", item.captures + " / " + item.expected, item.captures < item.expected ? "short" : ""),
               node("td", skippedAudits ? "—" : item.flagged));
    $("feature-rows").append(row);
  }
}
const auditStat = skippedAudits ? ["", "Accessibility audits skipped"] : [summary.findings, "findings"];
for (const [count,label] of [[summary.screens,"screens"], [summary.captures,"captures"],
     auditStat, summary.compared ?
     [summary.changed + " / " + summary.compared,"compared captures changed"] : ["","No comparable baseline"]]) {
  const stat = node("div");
  stat.append(node("strong", count), label);
  $("stats").append(stat);
}
if (summary.warnings.length) {
  const details = node("details");
  details.append(node("summary", "Capture warnings (" + summary.warnings.length + ")"));
  const list = node("ul");
  summary.warnings.forEach(w => list.append(node("li", w)));
  details.append(list);
  details.open = !captures.length || summary.comparisonSkipped === true || summary.warnings.join("").length < 900;
  $("warnings").append(details);
}
let visible = [];
function card(r, index) {
  const article = node("article");
  const top = node("div", "", "flex spread");
  top.append(node("strong", deviceName(r)));
  if (r.issues.length) top.append(node("span", "Findings · " + r.issues.length, "issue tag"));
  const button = node("button", "", "shot");
  const img = node("img");
  img.alt = "Inspect " + r.title + ", " + deviceName(r);
  img.loading = "lazy";
  img.width = r.width;
  img.height = r.height;
  img.style.height = "auto";
  img.src = r.src;
  button.append(img);
  button.onclick = () => { inspect(index); $("viewer").showModal(); };
  article.append(top, node("p", deviceInfo(r), "small"), button,
                 node("span", change(r), r.changedPixels ? "tag change" : "tag"));
  findings(article, r);
  return article;
}
function render() {
  const term = $("search").value.trim().toLowerCase();
  const filter = $("status").value;
  visible = captures.filter(r => {
    if (["area","device","appearance"].some(key => $(key).value && r[key] !== $(key).value)) return false;
    if (filter === "issues" && !r.issues.length || filter === "changes" && !r.changedPixels ||
        filter === "missing" && !r.reason) return false;
    return [r.area,r.slug,r.title,r.model,...r.issues.flatMap(i => [i.kind,i.message])].join(" ").toLowerCase().includes(term);
  });
  $("notice").textContent = visible.length ? "Showing " + visible.length + " of " + captures.length + " captures" :
    (captures.length ? "No matches. Try resetting the filters." : "No screenshots to display.");
  $("screens").replaceChildren();
  const single = new Set(visible.map(deviceName)).size === 1;
  $("screens").className = single ? "overview grid" : "";
  let last, grid;
  visible.forEach((r, i) => {
    if (last !== r.slug) {
      last = r.slug;
      const section = node("section");
      const heading = node("div", "", "flex");
      heading.append(node("span", r.slug.split("-")[0], "step"), node("h2", r.title));
      grid = node("div", "", single ? "" : "grid");
      section.append(heading, grid);
      $("screens").append(section);
    }
    grid.append(card(r,i));
  });
}
function zoom(on) {
  $("full").classList.toggle("zoom", on);
  $("zoom").textContent = on ? "Fit screen" : "Actual size";
}
function inspect(index) {
  if (index < 0 || index >= visible.length) return;
  const r = visible[index];
  $("title").textContent = title(r);
  const steps = visible.filter(other => other.device === r.device && other.appearance === r.appearance);
  const step = steps.indexOf(r);
  $("position").textContent = (step + 1) + " / " + steps.length;
  $("prev").disabled = step === 0;
  $("next").disabled = step === steps.length - 1;
  $("prev").onclick = () => inspect(visible.indexOf(steps[step - 1]));
  $("next").onclick = () => inspect(visible.indexOf(steps[step + 1]));
  $("issues").replaceChildren();
  findings($("issues"), r);
  $("variant").replaceChildren();
  visible.forEach((other,i) => {
    if (other.slug === r.slug) $("variant").add(new Option(deviceName(other) + " · " + deviceInfo(other), i));
  });
  $("variant").value = index;
  $("versions").replaceChildren();
  zoom(false);
  const version = key => {
    $("full").src = r[key];
    $("full").alt = title(r) + " · " + deviceName(r) + " · " + key;
    for (const b of $("versions").children) b.setAttribute("aria-pressed", b.value === key);
    const note = key === "diff" ? "Coral marks changed pixels." :
      "Commit " + (key === "previous" ? r.previousCommit : r.commit).slice(0,9);
    $("caption").textContent = note + " · " + r.width + " × " + r.height + " · " + change(r);
  };
  for (const [key,label] of [["src","Current"],["previous","Previous"],["diff","Difference"]]) {
    if (!r[key]) continue;
    const b = node("button", label);
    b.value = key;
    b.onclick = () => version(key);
    $("versions").append(b);
  }
  version("src");
}
$("filters").onsubmit = event => event.preventDefault();
$("filters").oninput = render;
$("filters").onreset = () => setTimeout(render,0);
$("variant").onchange = event => inspect(Number(event.target.value));
$("zoom").onclick = $("full").onclick = () => zoom(!$("full").classList.contains("zoom"));
$("close").onclick = () => $("viewer").close();
$("viewer").onkeydown = event => {
  if (event.target.tagName === "SELECT" || $("full").classList.contains("zoom")) return;
  if (event.key === "ArrowRight") $("next").click();
  if (event.key === "ArrowLeft") $("prev").click();
};
render();
</script>
</body>
</html>
"""


if __name__ == "__main__":
    main()
