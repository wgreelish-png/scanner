import io
import json
from contextlib import redirect_stdout
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from PIL import Image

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
