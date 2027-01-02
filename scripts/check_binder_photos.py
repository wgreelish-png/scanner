"""Run the bundled scanner offline on the repository’s binder photos."""

from __future__ import annotations

import base64
import io
import json
import math
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
SAMPLES = ROOT / "Tests/Fixtures/BinderPhotos"
PAGES = ("duplicates", "sleeves", "gaps", "vintage", "mixed")
RUNNER = ROOT / "scripts/binder_recognition.mjs"


def scan(frames, reference, *, single=False):
    # No pocket coordinates or expected matches are sent to the scanner.
    data = {"pages": frames, "reference": reference, "maxCards": 1 if single else 20}
    process = subprocess.run(["node", str(RUNNER)], input=json.dumps(data).encode(),
                             capture_output=True, timeout=120)
    if process.returncode:
        raise ValueError("Binder recognition failed. " + process.stderr.decode(errors="replace")[-480:])
    return json.loads(process.stdout)


def box(quad, width, height):
    if len(quad) != 4 or not all(len(p) == 2 and all(math.isfinite(x) for x in p) for p in quad):
        raise ValueError("Invalid card outline")
    axes = list(zip(*quad))
    bounds = []
    for values, limit in zip(axes, (width, height)):
        tolerance = min(8, 0.02 * limit)
        low, high = min(values), max(values)
        if low < -tolerance or high > limit + tolerance or high <= low:
            raise ValueError("Card outline outside the supported page bounds")
        bounds.append((max(0, low), min(high, limit)))
    return bounds


def overlap(a, b):
    """Intersection over union of axis-aligned boxes, independent of card identity."""
    width, height = (max(0, min(r, s) - max(l, t)) for (l, r), (t, s) in zip(a, b))
    common = width * height
    total = sum((r - l) * (bottom - top) for ((l, r), (top, bottom)) in (a, b))
    return common / (total - common) if common else 0


def score(page, found):
    label = page["id"]
    w, h = page["width"], page["height"]
    if (w, h) != (found["w"], found["h"]):
        raise ValueError(f"{label} changed the coordinate space")
    pockets = page["pockets"]
    if not pockets or len(pockets) != page["columns"] * page["rows"]:
        raise ValueError(f"{label} has an incomplete grid")
    anchors = [box(p["quad"], w, h) for p in pockets]
    wanted = [i for i, p in enumerate(pockets) if p["name"]]
    order, problems = [], []
    for card in found["cards"]:
        actual = box(card["quad"], w, h)
        similarity, i = max((overlap(actual, target), i) for i, target in enumerate(anchors))
        if similarity < 0.75:
            problems.append(f"misplaced crop near slot {i+1} ({similarity:.2f} overlap)")
        if not pockets[i]["name"]:
            problems.append(f"false detection in empty slot {i+1}")
        elif card["ref"] != pockets[i]["name"]:
            problems.append(f"wrong card in slot {i+1}")
        if i in order:
            problems.append(f"slot {i+1} detected twice")
        order.append(i)
    missing = [i + 1 for i in wanted if i not in order]
    if missing:
        problems.append(f"missed slots {missing}")
    if order != sorted(order):
        problems.append(f"wrong reading order {[i+1 for i in order]}")
    if problems:
        raise ValueError(f"{label} — " + ", ".join(problems))
    return len(wanted), len(pockets) - len(wanted)


def check_single_cards(samples, reference):
    """Decode only the photo bytes from each shutter reply. Expected names
    come from the manual pocket map and never travel with the frame."""
    from PIL import Image

    frames = []
    for label, _, jpeg in samples:
        with Image.open(io.BytesIO(base64.b64decode(jpeg, validate=True))) as image:
            w, h = image.size
            if image.format != "JPEG" or not (16 <= w <= 1200 and 16 <= h <= 1200):
                raise ValueError(f"Invalid single-card image at {label}")
            rgba = base64.b64encode(image.convert("RGBA").tobytes()).decode("ascii")
            frames.append(dict(width=w, height=h, rgba=rgba))
    if not frames:
        raise ValueError("No single-card samples")
    frames.append(dict(width=160, height=224, rgba=base64.b64encode(bytes([255]) * (160 * 224 * 4)).decode()))
    results = scan(frames, reference, single=True)
    if len(results) != len(frames) or results[-1]["cards"]:
        raise ValueError("Incomplete single-card results or false match on the blank photo")
    errors = []
    for (label, name, _), result in zip(samples, results):
        found = [c["ref"] for c in result["cards"]]
        if found != [name]:
            errors.append(f"{label} expected {name}, got {found}")
    if errors:
        raise ValueError("Single-card recognition — " + ", ".join(errors))
    print(f"Single-card check passed — {len(samples)} separate photos and no match on a blank frame.")
    return len(samples)


def check(directory=SAMPLES):
    from PIL import Image

    pages = json.loads((directory / "pages.json").read_text())
    if [p["id"] for p in pages] != list(PAGES):
        raise ValueError("Expected all five binder cases")
    reference = json.loads((directory / "reference.json").read_text())
    frames = []
    for page in pages:
        with Image.open(directory / (page["id"] + ".png")) as im:
            w, h = im.size
            if not (16 <= w <= 2048 and 16 <= h <= 2048 and (w, h) == (page["width"], page["height"])):
                raise ValueError("Unexpected frame size for " + page["id"])
            rgba = base64.b64encode(im.convert("RGBA").tobytes()).decode("ascii")
            frames.append(dict(width=w, height=h, rgba=rgba))
    frames.append(dict(width=444, height=593, rgba=base64.b64encode(bytes([255]) * (444 * 593 * 4)).decode()))
    results = scan(frames, reference)
    if len(results) != len(frames) or results[-1]["cards"]:
        raise ValueError("Incomplete binder results or false detection on the blank control")
    samples = []
    total = empty = 0
    for page, result in zip(pages, results):
        count, gaps = score(page, result)
        replay = json.loads((directory / (page["id"] + ".replay.json")).read_text())
        # Score recorded metadata independently of both image passes.
        score(page, dict(w=replay["w"], h=replay["h"], cards=[
            {"quad": card["quad"], "ref": card["candidates"][0]["name"]} for card in replay["cards"]]))
        occupied = [(i, p["name"]) for i, p in enumerate(page["pockets"], 1) if p["name"]]
        for (slot, name), card in zip(occupied, replay["cards"]):
            samples.append((f"{page['id']} pocket {slot}", name, card["capturedImageBase64"]))
        print(f"  {page['id']} — {count} cards, {gaps} empty, reading order correct")
        total += count
        empty += gaps
    print(f"Binder check passed — {total} cards, {empty} empty pockets and a blank page. "
          f"{len(reference)} frozen artwork references, no live catalog.")
    check_single_cards(samples, reference)
    return total, empty


def review_check(root) -> bool:
    """The screenshot walkthrough can replay the saved response on Macs without Node."""
    directory = root / "Tests/Fixtures/BinderPhotos"
    required = ["pages.json", "reference.json"]
    required.extend(page + suffix for page in PAGES for suffix in (".png", ".replay.json"))
    missing = [name for name in required if not (directory / name).is_file()]
    if missing:
        raise FileNotFoundError("Missing files in Tests/Fixtures/BinderPhotos — " + ", ".join(missing))
    problems = []
    try:
        from PIL import Image
    except (ImportError, OSError):
        problems.append(f"Pillow is unavailable to {sys.executable}. "
                        "Install Pillow in the review environment at .build/SimulatorReview/venv.")
    try:
        version = subprocess.check_output(["node", "--version"], text=True, timeout=5,
                                          stderr=subprocess.PIPE).strip()
        if tuple(map(int, version.lstrip("v").split(".")[:2])) < (22, 7):
            problems.append(f"Found Node {version}. Update to Node 22.7 or newer.")
    except FileNotFoundError:
        problems.append("Node was missing from the launcher's PATH. Install Node 22.7 or newer.")
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        problems.append(f"Could not verify Node 22.7 or newer. Check node --version. {error}")
    if problems:
        print("Binder and single-card recognition skipped. Screenshots will use saved responses. "
              + " ".join(problems), flush=True)
        return False
    print("Scanning five pages and the individual cards with the bundled image engine…", flush=True)
    check(directory)
    return True


if __name__ == "__main__":
    try:
        check()
    except (OSError, ValueError, KeyError, ImportError, subprocess.SubprocessError) as error:
        print(f"Binder photo check failed — {error}", file=sys.stderr)
        sys.exit(1)
