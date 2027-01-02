import io
import json
from contextlib import redirect_stdout
from pathlib import Path
import struct
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from PIL import Image, PngImagePlugin

from ui_review_gallery import build_gallery, main


class ReviewGalleryTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.source = self.root / "captures"
        self.source.mkdir()
        self.output = self.root / "gallery"
        self.prior = self.root / "prior"

    def capture(self, folder="run", slug="01-lists", size=(3, 2), **overrides):
        path = self.source / folder / f"{slug}.json"
        path.parent.mkdir(exist_ok=True, parents=True)
        data = {"slug": slug, "title": "My Lists", "device": "compact", "appearance": "light",
                "os": "18.5", "model": "iPhone SE (3rd generation)", "commit": "aa0123",
                "issues": [], **overrides}
        path.write_text(json.dumps(data))
        Image.new("RGB", size, "white").save(path.with_suffix(".png"))
        return path

    def report(self):
        page = (self.output / "index.html").read_text(encoding="utf-8")
        payload = page.split('<script type="application/json" id="data">', 1)[1].split("</script>", 1)[0]
        report = json.loads(payload)
        self.assertEqual(report["summary"], json.loads((self.output / "summary.json").read_text()))
        return report["captures"]

    def test_retry_counts_only_requested_screens_for_each_phone_and_appearance(self):
        plan = {"compact": {"dark": ["124-bulk-tag", "125-print-from-list"]},
                "large": {"light": ["06-download-size", "124-bulk-tag"], "dark": ["99-diagnostics"]}}
        self.capture("one", "124-bulk-tag", appearance="dark")
        self.capture("two", "124-bulk-tag", device="large")
        self.capture("three", "06-download-size", device="large")
        self.capture("unplanned-appearance", "124-bulk-tag")
        self.capture("wrong-row", "125-print-from-list", device="large")
        summary = build_gallery(self.source, self.output, devices=("compact", "large"),
                                expected={"06-download-size", "99-diagnostics", "124-bulk-tag", "125-print-from-list"},
                                appearances=("light", "dark"), expected_by_row=plan)
        self.assertEqual((summary["captures"], summary["screens"]), (3, 2))
        self.assertEqual(summary["features"], [
            dict(area="Setup", screens=1, expected=1, captures=1, flagged=0),
            dict(area="Price tags", screens=2, expected=3, captures=2, flagged=0),
            dict(area="Settings", screens=1, expected=1, captures=0, flagged=0)])
        self.assertEqual(sum("Outside the requested review" in w for w in summary["warnings"]), 2)
        self.assertEqual([w for w in summary["warnings"] if "Missing" in w],
                         ["compact · dark · Missing 125-print-from-list", "large · dark · Missing 99-diagnostics"])

    def test_partial_review_feature_counts_include_completely_missing_workflows(self):
        self.capture(slug="11-camera", issues=[{"kind": "contrast", "message": "Check text"}])
        summary = build_gallery(self.source, self.output, expected={"11-camera", "12-confirm-match", "110-tags"},
                                devices=("compact",), appearances=("light", "dark"))
        self.assertEqual(summary["features"], [
            dict(area="Scanner", screens=2, expected=4, captures=1, flagged=1),
            dict(area="Price tags", screens=1, expected=2, captures=0, flagged=0)])
        self.assertIn("110-tags", str(summary["warnings"]))

    def test_three_digit_steps_group_by_feature_and_expose_photo_check_status(self):
        self.capture("a", "110-price-tags-hub", area="Wrong")
        self.capture("b", "160-retake-match")
        self.capture("c", "30-price-tags")
        self.capture("d", "11-camera")
        for status in ("passed", "skipped", "failed"):
            with self.subTest(status=status), tempfile.TemporaryDirectory() as tmp:
                self.output = Path(tmp) / "gallery"
                summary = build_gallery(self.source, self.output, recognition=status)
                self.assertEqual(summary["recognition"], status)
                rows = self.report()
                self.assertEqual([r["area"] for r in rows], ["Scanner"] * 2 + ["Price tags"] * 2)
                self.assertEqual([r["slug"] for r in rows],
                                 ["11-camera", "160-retake-match", "30-price-tags", "110-price-tags-hub"])
                self.assertIn('id="area"', (self.output / "index.html").read_text())

    def test_cli_groups_variants_in_screen_order_and_counts_findings(self):
        self.capture("a", "02-tags", title="Price Tags")
        self.capture("b", appearance="dark")
        self.capture("c", device="large", model="iPhone 16 Pro Max")
        self.capture("d", issues=[{"kind": "contrast", "message": "Check the title"},
                                  {"kind": "hit region", "message": "Inspect the quantity button"}])
        argv = ["gallery", "--input", str(self.source), "--output", str(self.output)]
        with patch("sys.argv", argv), redirect_stdout(io.StringIO()):
            main()
        rows = self.report()
        self.assertEqual([r["src"] for r in rows], [
            "compact/light/01-lists.png", "large/light/01-lists.png",
            "compact/dark/01-lists.png", "compact/light/02-tags.png",
        ])
        self.assertTrue(all((self.output / row["src"]).is_file() for row in rows))
        self.assertEqual(json.loads((self.output / "summary.json").read_text()), {
            "captures": 4, "screens": 2, "findings": 2, "flagged": 1,
            "changed": 0, "compared": 0, "warnings": [],
        })

    def test_local_dark_review_marks_skipped_audits_and_only_requires_requested_variant(self):
        self.capture(appearance="dark")
        summary = build_gallery(self.source, self.output, expected={"01-lists"},
                                devices=("compact",), appearances=("dark",), audited=False, local=True)
        self.assertEqual(summary["warnings"], [])
        self.assertIs(summary["audited"], False)
        self.assertEqual([row["src"] for row in self.report()], ["compact/dark/01-lists.png"])
        self.assertIn("Accessibility audits skipped", (self.output / "index.html").read_text())

    def test_partial_review_excludes_other_screens_sizes_and_appearances(self):
        self.capture()
        self.capture("other-size", device="large")
        self.capture("other-appearance", appearance="dark")
        self.capture("other-screen", slug="03-inventory")
        summary = build_gallery(self.source, self.output, expected={"01-lists", "02-tags"},
                                devices=("compact",), appearances=("light",), local=True)
        self.assertIs(summary["audited"], True)
        self.assertEqual(summary["findings"], 0)
        self.assertEqual(summary["captures"], 1)
        self.assertEqual(sum("Outside the requested review" in w for w in summary["warnings"]), 3)
        self.assertEqual([w for w in summary["warnings"] if "Missing" in w],
                         ["compact · light · Missing 02-tags"])
        self.assertEqual([row["src"] for row in self.report()], ["compact/light/01-lists.png"])
        self.assertEqual(len(list(self.output.rglob("*.png"))), 1)

    def test_empty_or_invalid_review_variants_are_rejected(self):
        for options in ({"devices": ()}, {"devices": ("compact", "tablet")},
                        {"appearances": []}, {"appearances": ("unknown",)}):
            with self.subTest(options=options), self.assertRaises(ValueError):
                build_gallery(self.source, self.output, **options)
        self.assertFalse(self.output.exists())

    def test_local_comparison_uses_fast_lossless_pngs_for_all_three_views(self):
        path = self.capture()
        build_gallery(self.source, self.prior)
        Image.new("RGB", (3, 2), "black").save(path.with_suffix(".png"))
        save = Image.Image.save
        with patch.object(Image.Image, "save", autospec=True, side_effect=save) as recorder:
            summary = build_gallery(self.source, self.output, self.prior, local=True)
        self.assertEqual([call.kwargs.get("compress_level") for call in recorder.call_args_list], [1, 1, 1])
        self.assertEqual(summary["changed"], 1)
        row, = self.report()
        for key, color in (("src", (0, 0, 0)), ("previous", (255, 255, 255)), ("diff", (255, 114, 121))):
            with Image.open(self.output / row[key]) as image:
                self.assertEqual(image.getpixel((0, 0)), color)

    def test_mac_without_pillow_reencodes_with_sips_and_skips_only_pixel_comparison(self):
        text = PngImagePlugin.PngInfo()
        text.add_text("Description", "unrelated metadata")
        for slug in ("01-lists", "02-tags"):
            path = self.capture(slug=slug).with_suffix(".png")
            Image.new("RGB", (3, 2), "blue").save(path, pnginfo=text)

        def convert(command, *, check, timeout, **options):
            self.assertEqual(command[:4], ["/usr/bin/sips", "-s", "format", "png"])
            self.assertTrue(check)
            self.assertGreater(timeout, 0)
            self.assertNotIn(b"unrelated metadata", Path(command[4]).read_bytes())
            with Image.open(command[4]) as image:
                image.save(command[-1], pnginfo=text)

        with patch("ui_review_gallery.Image", None), patch("ui_review_gallery.subprocess.run", side_effect=convert) as sips:
            with self.assertRaisesRegex(ValueError, "Pillow"):
                build_gallery(self.source, self.output)
            summary = build_gallery(self.source, self.output, self.prior, local=True, audited=False)
        self.assertEqual(sips.call_count, 2)
        self.assertEqual(summary["compared"], 0)
        self.assertTrue(summary["comparisonSkipped"])
        self.assertEqual(len(summary["warnings"]), 1)
        self.assertIn("Pillow", summary["warnings"][0])
        self.assertEqual(summary["captures"], 2)
        for row in self.report():
            self.assertEqual((row["width"], row["height"]), (3, 2))
            saved = self.output / row["src"]
            self.assertNotIn(b"unrelated metadata", saved.read_bytes())
            with Image.open(saved) as image:
                self.assertEqual(image.getpixel((0, 0)), (0, 0, 255))

    def test_mac_fallback_bounds_input_before_sips_and_survives_decoder_failure(self):
        self.capture("timeout", "01-timeout")
        oversized = self.capture("oversize", "02-large").with_suffix(".png")
        data = oversized.read_bytes()
        oversized.write_bytes(data[:16] + struct.pack(">II", 5000, 5000) + data[24:])
        animated = self.capture("animation", "03-animation").with_suffix(".png")
        Image.new("RGB", (3, 2), "blue").save(animated, save_all=True,
            append_images=[Image.new("RGB", (3, 2), "yellow")])
        corrupt = self.capture("corrupt", "04-corrupt").with_suffix(".png")
        corrupt.write_bytes(data[:-2])
        self.capture("linked", "05-link").with_suffix(".png").unlink()
        (self.source / "linked/05-link.png").symlink_to(oversized)
        with patch("ui_review_gallery.Image", None), patch("ui_review_gallery.subprocess.run",
                side_effect=subprocess.TimeoutExpired("sips", 20)) as sips:
            summary = build_gallery(self.source, self.output, local=True)
        sips.assert_called_once()
        self.assertEqual(summary["captures"], 0)
        self.assertEqual(len(summary["warnings"]), 6)
        self.assertTrue(any("dimensions" in item for item in summary["warnings"]))
        self.assertTrue(any("Animated" in item for item in summary["warnings"]))

    def test_previous_gallery_is_reusable_and_changes_count_pixels_once(self):
        self.capture()
        self.capture("b", appearance="dark")
        build_gallery(self.source, self.prior)
        path = self.capture(commit="bb2345")
        current = Image.new("RGB", (3, 2), "white")
        current.putpixel((0, 0), (0, 0, 0))
        current.putpixel((2, 1), (255, 254, 255))
        current.save(path.with_suffix(".png"))
        summary = build_gallery(self.source, self.output, self.prior)
        self.assertEqual((summary["compared"], summary["changed"]), (2, 1))
        light, dark = self.report()
        self.assertEqual(light["previousCommit"], "aa0123")
        self.assertEqual(light["commit"], "bb2345")
        self.assertEqual(light["changedPixels"], 2)
        self.assertAlmostEqual(light["percent"], 100 / 3)
        with Image.open(self.output / light["diff"]) as diff:
            self.assertEqual(diff.getpixel((0, 0)), (255, 114, 121))
            self.assertNotEqual(diff.getpixel((1, 0)), (255, 114, 121))
        with Image.open(self.output / light["previous"]) as prior:
            self.assertEqual(prior.getpixel((0, 0)), (255, 255, 255))
        self.assertEqual(dark["percent"], 0)
        self.assertNotIn("diff", dark)

    def test_incompatible_baselines_are_never_counted_as_unchanged(self):
        for step in range(1, 6):
            self.capture(slug=f"0{step}-test")
        build_gallery(self.source, self.prior)
        self.capture(slug="01-test", model="iPhone 13 mini")
        self.capture(slug="02-test", os="18.6")
        self.capture(slug="03-test", size=(2, 3))
        self.capture(slug="04-test", appearance="dark")
        self.capture(slug="05-test", device="standard")
        self.capture(slug="06-new")
        summary = build_gallery(self.source, self.output, self.prior)
        self.assertEqual(summary["compared"], 0)
        self.assertTrue(all(row["reason"] and "percent" not in row for row in self.report()))

    def test_rejects_unsafe_paths_and_malformed_captures_without_losing_valid_rows(self):
        self.capture("valid")
        self.capture("duplicate")
        self.capture("bad-device", device="../../../outside")
        self.capture("bad-appearance", appearance="/tmp")
        self.capture("bad-issues", issues=None)
        self.capture("bad-image").with_suffix(".png").write_bytes(b"not PNG")
        self.capture("missing-json").unlink()
        self.capture("missing-image").with_suffix(".png").unlink()
        self.capture("mismatch").write_text('{"slug":"../../traversal"}')
        link = self.capture("symlink").with_suffix(".png")
        link.unlink()
        link.symlink_to(self.source / "valid/01-lists.png")
        summary = build_gallery(self.source, self.output)
        self.assertEqual(summary["captures"], 1)
        self.assertEqual(len(summary["warnings"]), 9)
        self.assertEqual(len(self.report()), 1)
        self.assertFalse((self.root / "outside").exists())

    def test_no_executable_attachment_content_and_unknown_fields_are_omitted(self):
        injection = '</script><script>alert("test")</script>'
        self.capture(issues=[{"kind": "audit", "message": injection}], unrelated="private-value")
        build_gallery(self.source, self.output)
        page = (self.output / "index.html").read_text(encoding="utf-8")
        self.assertNotIn(injection, page)
        self.assertNotIn("private-value", page)
        self.assertNotIn("private-value", (self.output / "compact/light/01-lists.json").read_text())
        self.assertEqual(self.report()[0]["issues"][0]["message"], injection)

    def test_empty_runs_are_explicit_and_output_cannot_overwrite_evidence(self):
        summary = build_gallery(self.source, self.output)
        self.assertEqual(self.report(), [])
        self.assertTrue(summary["warnings"])
        with self.assertRaises(ValueError):
            build_gallery(self.source, self.output)
        with self.assertRaises(ValueError):
            build_gallery(self.source, self.source / "gallery")
        with self.assertRaises(ValueError):
            build_gallery(self.source, self.prior, self.prior)


if __name__ == "__main__":
    unittest.main()
