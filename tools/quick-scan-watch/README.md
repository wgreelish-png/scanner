# Quick Scan Watch

[Download Quick Scan Watch 1.3.0](Quick-Scan-Watch.zip) · [Browse the source](extension/)

Quick Scan Watch checks for new and changed public JavaScript while you use [TCGTracking Quick Scan](https://tcgtracking.com/newscanplus/quick) in desktop Chrome or Edge. It runs independently of CardShowScanner. It never installs scanner updates.

## Install

1. Download the ZIP and extract it to a folder you can keep. If GitHub shows the file preview, click **Download raw file**.
2. Go to `chrome://extensions` or `edge://extensions` and turn on **Developer mode**.
3. Select **Load unpacked** and choose the folder containing `manifest.json`. If you cloned the repository, choose [extension](extension/) directly.
4. Pin **Quick Scan Watch**, then open or reload Quick Scan.

To update an existing installation, replace the files in its original folder, click **Reload** on the extension card, and reload Quick Scan. Observations and reviewed alerts from the December 15 checkpoint carry forward. Save a review ZIP first if the current tab still holds scripts you want to keep.

## Check a scan

Use Quick Scan as usual. Some scripts load only when you use a particular game or start the camera. A number on the extension icon counts pending reviews. A question mark indicates incomplete checks.

- **Review** compares the first check against the December 15, 2026 snapshot of 96 public script paths. Later visits compare against the last verified copy. A matching hash clears a version-only alert. **First seen** flags an unfamiliar path even when the filename is new.
- **All tracked** also compares against the original upstream hashes of 55 scripts in CardShowScanner Build 140. Seven have iPhone-specific changes, so the comparison uses their original vendor hashes. It can recheck previously observed hashes against the new pins offline. The exported report includes the iOS feature for each pinned script.
- **Save review ZIP** saves the report and verified scripts from the open tab. Review the contents before sharing. After the tab closes, only the report is available.
- **Mark reviewed** clears the displayed alerts. Future changes to the same paths can still trigger a review.

Expand **declared iOS scripts awaiting capture** in the popup to see the exact URLs. Versions that differ from the iOS pins appear first. The review ZIP lists these URLs in `report.json` under `unverifiedIOSVersions`. Worker imports can appear only in DevTools. Open **Network**, enable **Preserve log** and **Disable cache**, reload Quick Scan, then use live scanning, photo scanning and OCR. Save the JavaScript response bodies for matching URLs and include them with the review ZIP. A checkpoint or iOS hash identifies the earlier copy until a current response is verified.

The extension checks eligible URLs already requested by the page using a separate request without credentials. It stores hashes and metadata locally and keeps source text in tab memory until you export or close the tab. It does not upload data or access the camera. An unseen path may belong to a feature you haven't used, or a worker the browser doesn't expose. See the [included guide](extension/README.txt) for scope and size limits.

## Verify the download

To refresh the iOS comparison after updating the app’s scanner manifest, run the command below with the build that incorporated those pins. It writes public pin metadata to `extension/baseline.js`. The alert checkpoint and saved observations keep their own histories.

```sh
node tools/quick-scan-watch/sync-baseline.cjs 140
```

Run these offline checks from the repository root with Node.js 22 or later and Python 3.

```sh
node --test Tests/JavaScript/quick-scan-watch.test.cjs
python3 scripts/test_quick_scan_watch_package.py
```

To rebuild the ZIP from staged source files, run the following commands and repeat the checks. Only the extension folder is packaged.

```sh
git add tools/quick-scan-watch/extension
git archive --format=zip --output=tools/quick-scan-watch/Quick-Scan-Watch.zip "$(git write-tree):tools/quick-scan-watch/extension"
```
