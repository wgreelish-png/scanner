"""Portable checks for page detection, pocket scoring and the Mac review hook."""
import base64
import contextlib
import copy
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import check_binder_photos as binder
import review_mac


def grid():
    pockets = []
    for i, name in enumerate(("A", "A", "B", "B", None, "A")):
        x, y = 16 + (i % 3) * 176, 24 + (i // 3) * 242
        pockets.append(dict(name=name, quad=[[x, y], [x+150, y], [x+150, y+210], [x, y+210]]))
    return dict(id="grid", width=542, height=520, columns=3, rows=2, pockets=pockets)


class BinderPhotosTests(unittest.TestCase):
    def test_detects_repeated_patterns_and_ignores_one_empty_slot(self):
        if not shutil.which("node"):
            self.skipTest("Node is needed to run the offline scanner")
        # Synthetic patterns exercise the engine independently of the photos.
        page = grid()
        w, h = page["width"], page["height"]
        pixels = bytearray([20, 20, 20, 255]) * (w*h)
        for pocket in page["pockets"]:
            if not pocket["name"]:
                continue
            x, y = pocket["quad"][0]
            salt = 0 if pocket["name"] == "A" else 235
            for b in range(210):
                for a in range(150):
                    value = ((a // 9 * 17) ^ (b // 12 * 31) ^ salt) % 210 + 15
                    if min(a, b, 149-a, 209-b) < 10:
                        value = 235
                    offset = 4 * ((y+b)*w + x+a)
                    pixels[offset:offset+3] = bytes([value]) * 3
        frame = dict(width=w, height=h, rgba=base64.b64encode(pixels).decode())
        request = json.dumps({"pages": [dict(page, **frame)]}).encode()
        references = json.loads(subprocess.check_output(
            ["node", str(binder.RUNNER), "--make-reference"], input=request, timeout=60))
        self.assertEqual(len(references), 2)
        blank = dict(width=w, height=h, rgba=base64.b64encode(bytes([255]) * (w*h*4)).decode())
        hits, empty = binder.scan([frame, blank], list(reversed(references)))
        self.assertEqual(binder.score(page, hits), (5, 1))
        self.assertEqual(empty["cards"], [])

    def test_rejects_missed_repeated_misidentified_out_of_order_and_empty_slots(self):
        page = grid()
        records = [dict(quad=p["quad"], ref=p["name"]) for p in page["pockets"] if p["name"]]
        for change in ("missed", "repeated", "swapped copies", "wrong", "empty", "poor crop", "off page"):
            with self.subTest(change=change):
                cards = copy.deepcopy(records)
                if change == "missed":
                    cards.pop()
                elif change == "repeated":
                    cards.append(cards[-1])
                elif change == "swapped copies":
                    cards[0], cards[1] = cards[1], cards[0]
                elif change == "wrong":
                    cards[0]["ref"] = "B"
                elif change == "empty":
                    cards.insert(4, dict(quad=page["pockets"][4]["quad"], ref="A"))
                elif change == "poor crop":
                    cards[0]["quad"] = [[50, 60], [110, 60], [110, 150], [50, 150]]
                else:
                    cards[0]["quad"][0][0] = -12
                with self.assertRaises(ValueError):
                    binder.score(page, dict(w=542, h=520, cards=cards))

    def test_review_forwards_selected_replay_and_scores_once(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            args = review_mac.options(["binder", "--binder-page", "vintage", "--device", "all", "--no-open"])
            _, env = review_mac.device_command({}, root, "large", args, False)
            self.assertEqual(env["TEST_RUNNER_POKEDEN_BINDER_PAGE"], "vintage")
            _, env = review_mac.device_command(env, root, "compact", review_mac.options(["tags"]), False)
            self.assertNotIn("TEST_RUNNER_POKEDEN_BINDER_PAGE", env)
            with patch.object(binder, "review_check") as check, patch.object(review_mac, "schedule",
                    side_effect=InterruptedError("end after preflight")):
                with self.assertRaises(InterruptedError):
                    review_mac.review(root, args, {}, {"14-binder-page"})
                check.assert_called_once_with(root)

    def test_review_uses_gaps_for_every_scope_with_binder(self):
        for scope in ("binder", "quick", "scanner", "scan-review", "full"):
            with self.subTest(scope=scope):
                args = review_mac.options([scope])
                self.assertEqual(args.binder_page, "gaps")
                self.assertEqual(review_mac.review_key(args),
                                 review_mac.review_key(review_mac.options([scope, "--binder-page", "gaps"])))

    def test_missing_photo_or_replay_fails_even_without_node(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            folder = root / "Tests/Fixtures/BinderPhotos"
            shutil.copytree(binder.SAMPLES, folder)
            with patch.object(subprocess, "check_output", side_effect=FileNotFoundError("node")):
                self.assertFalse(binder.review_check(root))
                for name in ("gaps.png", "mixed.replay.json", "pages.json", "reference.json"):
                    with self.subTest(missing=name):
                        (folder / name).unlink()
                        with self.assertRaisesRegex(FileNotFoundError, name):
                            binder.review_check(root)
                        shutil.copyfile(binder.SAMPLES / name, folder / name)

    def test_recognition_skip_reports_only_the_unavailable_dependencies(self):
        for version, pillow, expected in (("v22.6.1", True, "Found Node v22.6.1"),
                                          ("v22.7.0", False, sys.executable),
                                          (None, False, "launcher's PATH")):
            with self.subTest(version=version, pillow=pillow), \
                 patch.dict(sys.modules, {} if pillow else {"PIL": None}), \
                 patch.object(subprocess, "check_output", return_value=version,
                              side_effect=None if version else FileNotFoundError("node")), \
                 contextlib.redirect_stdout(io.StringIO()) as output:
                self.assertFalse(binder.review_check(binder.ROOT))
                message = output.getvalue()
                self.assertIn("saved responses", message)
                self.assertIn(expected, message)
                self.assertEqual("Pillow" in message, not pillow)
                self.assertEqual("Node" in message, version != "v22.7.0")

    def test_supported_dependencies_run_image_check(self):
        with patch.object(subprocess, "check_output", return_value="v22.7.0\n"), patch.object(binder, "check") as check:
            self.assertTrue(binder.review_check(binder.ROOT))
            check.assert_called_once_with(binder.SAMPLES)

    def test_finder_prefers_checkout_python_with_pillow_and_keeps_arguments(self):
        with tempfile.TemporaryDirectory(prefix="PokeDen review ") as tmp:
            root = Path(tmp)
            launcher = root / "review.command"
            shutil.copyfile(binder.ROOT / launcher.name, launcher)
            python = root / ".build/SimulatorReview/venv/bin/python3"
            python.parent.mkdir(parents=True)
            python.write_text('#!/bin/bash\nif [ "$1" = "-c" ]; then exit 0; fi\necho "venv $*"\n')
            python.chmod(0o755)
            result = subprocess.run(["/bin/bash", str(launcher), "binder", "--plan"], cwd=root.parent,
                                    check=True, capture_output=True, text=True)
            self.assertEqual(result.stdout.strip(), "venv -u scripts/review_mac.py binder --plan")
            other = root / "bin/python3"
            other.parent.mkdir()
            other.write_text(python.read_text().replace("venv", "path"))
            other.chmod(0o755)
            python.write_text('#!/bin/bash\n[[ "$2" != *PIL* ]]\n')
            result = subprocess.run(["/bin/bash", str(launcher), "binder", "--plan"], cwd=root.parent,
                                    env=dict(os.environ, PATH=f"{other.parent}:{os.environ['PATH']}"),
                                    check=True, capture_output=True, text=True)
            self.assertEqual(result.stdout.strip(), "path -u scripts/review_mac.py binder --plan")

    def test_single_shutter_rejects_wrong_missing_extra_and_blank_matches(self):
        replay = json.loads((binder.SAMPLES / "mixed.replay.json").read_text())
        jpeg = replay["cards"][4]["capturedImageBase64"]
        photo = [("mixed pocket 5", "Pikachu ex", jpeg)]
        hit = {"cards": [{"ref": "Pikachu ex"}]}
        blank = {"cards": []}
        with patch.object(binder, "scan", return_value=[hit, blank]) as scan:
            self.assertEqual(binder.check_single_cards(photo, []), 1)
            self.assertTrue(scan.call_args.kwargs["single"])
            self.assertEqual(set(scan.call_args.args[0][0]), {"width", "height", "rgba"})
        for bad in ([blank, blank], [hit, hit], [hit], [{"cards": hit["cards"] * 2}, blank],
                    [{"cards": [{"ref": "Wrong"}]}, blank]):
            with self.subTest(bad=bad), patch.object(binder, "scan", return_value=bad):
                with self.assertRaises(ValueError):
                    binder.check_single_cards(photo, [])

    def test_five_repository_pages(self):
        self.assertEqual(binder.check(), (39, 3))
