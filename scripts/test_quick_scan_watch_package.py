"""Verify that the downloadable browser extension matches its source."""
import json
from pathlib import Path
import unittest
from zipfile import ZipFile


ROOT = Path(__file__).resolve().parents[1] / "tools" / "quick-scan-watch"


class QuickScanWatchPackageTests(unittest.TestCase):
    def test_download_matches_extension(self):
        source = ROOT / "extension"
        files = {path.name for path in source.iterdir() if not path.name.startswith(".")}
        with ZipFile(ROOT / "Quick-Scan-Watch.zip") as download:
            self.assertCountEqual(download.namelist(), files)
            for name in files:
                self.assertEqual(download.read(name), (source / name).read_bytes(), name)
            manifest = json.loads(download.read("manifest.json"))
            self.assertEqual(manifest["manifest_version"], 3)
            self.assertEqual(manifest["permissions"], ["storage"])
            self.assertIn(manifest["action"]["default_popup"], files)
            self.assertIn(manifest["background"]["service_worker"], files)
            for icon in manifest["icons"].values():
                self.assertIn(icon, files)
            for group in manifest["content_scripts"]:
                self.assertEqual(group["matches"], ["https://tcgtracking.com/newscanplus/quick*"])
                self.assertTrue(set(group["js"]) <= files)


if __name__ == "__main__":
    unittest.main()
