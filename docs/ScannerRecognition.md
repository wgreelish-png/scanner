# Updating scanner recognition

Build 137 integrates the December 15 Quick Scan capture. Of the 54 files used by the iPhone scanner, 36 changed, seven are new dependencies and 11 matched the previous bundle. Seven files contain iPhone adaptations. The manifest pins both the original and the adapted bytes for those files.

The scanner runs bundled JavaScript from the app's local server. Quick Scan Watch helps a developer review future updates. Changing recognition code still requires building the app. Game pack downloads continue to use the app's separate database updater. The hosted Scan API and website UI are outside this integration.

## Build 139 review behavior

The upstream capture remains pinned to December 15. The local adaptation of `quickscan.js` passes tentative results to the app bridge after motion checks. The bridge tracks the same two distinct catalog references in either order. A missing or unstable outline, tilt warning, movement, a different pair or a gap over one second restarts the count. The bridge requests a crop only when opening a review or offering a comparison.

| Live Scan outcome | Minimum observations and time | Evidence |
| --- | --- | --- |
| Open review early | 3 across 850 ms | Lead confidence at least 50, best distance at most 11.5, distance gap at most 1.5 |
| Offer **Compare Matches** | 5 across 2 seconds | Weaker pair with confidence at least 10, best distance at most 15 and gap at most 0.5, with no other match settling |

The weaker pair stays in the current camera session for up to 15 seconds. Compare retrieves it once. Only an explicit selection can save a candidate. Other unresolved cards retain the four-second manual search prompt. Verify both paths with physical cards, including removal, another identical copy, backgrounding and a rescan with tag reading enabled.

With diagnostics enabled, `web.recognition_plugin` records each collector or artwork check's decision and elapsed milliseconds. `web.recognition_review` records the overall result. Candidate indexes there are zero-based positions before any promotion. `recognition.choice` records the position the user saved in the displayed order. `recognition.choice_undone` reverses that choice by its local random ID. These counts describe selections. They cannot establish whether a card was identified correctly. No product references, card names, OCR text or images are included in these events.

## Where to change a feature

All paths below are relative to [ScannerRuntime](../CardShowScanner/Resources/ScannerRuntime/). The [manifest](../CardShowScanner/Resources/ScannerRuntime/manifest.json) assigns each vendor file to a feature.

| Responsibility | Feature names | Entry points |
| --- | --- | --- |
| Camera frames, card boundaries and still images | `capture`, `geometry`, `photo`, `opencv` | `app/quickscan.js`, `core/detect.js`, `app/image-scan.js` in `newscanplus/assets/js/` |
| Candidate generation, hashes and workers | `engine`, `matching` | `app/scan-engine.js`, `core/hash.js`, `core/localmatch.js` |
| Pack data and printing groups | `database`, `results` | `core/pack.js`, `app/desk-results.js` |
| Collector numbers | `ocr` | `features/collector.js`, `core/ocr/layouts.js`, `core/ocr/tiebreak.js` |
| Reprints and variants | `variants` and individual games such as `variants/pokemon` | `features/variants.js`, `app/variants/index.js`, individual game files |

### Add a review feature

Register an app-owned module in [features/review.js](../CardShowScanner/Resources/ScannerRuntime/features/review.js). Give it an `available(input)` check and a lazy `load()` that returns two functions.

1. `supports(pack, candidates, accepted)` checks if this match needs the feature before doing image work.
2. `refine(input)` returns the original candidate objects in the suggested order. Use the supplied `thumb` and check `signal.aborted` around asynchronous work. Return the original order if evidence is weak. Add tests to the appropriate `Tests/JavaScript/scanner-*.test.cjs` file.

The bridge runs these checks once on a settled Live match or a single Photo result. A timeout after 1.2 seconds, conflicting suggestions or missing evidence leaves the base result available. A suggested alternative requires confirmation and keeps its own score and printing options. Plugins cannot add products, set prices or confirm a scan. Retakes and manual search invalidate old work.

The collector module sends a sheet of number crops to Apple Vision on the phone through `readCollector`. It uses the December crop and tiebreak rules. The desktop OCR model binaries were absent from the capture. Sticker reading and manual text search have separate lifecycles.

The artwork module compares similar candidates locally. Through `getArtwork`, it can request up to four 400-pixel images by public product ID from the TCGTracking CDN. Camera images stay on the phone. The Pokémon Center comparison needs the stamped and regular products among the candidates and usable artwork. Missing references leave the original choices available.

## Review a new capture

Use an authorized DOT or Quick Scan Watch ZIP with its manifest. Run the full comparison first to see newly observed paths. Both commands are offline and read-only.

```sh
python3 scripts/scanner_update.py QuickScan-JS.zip
python3 scripts/scanner_update.py QuickScan-JS.zip --feature variants/pokemon
```

An unpinned file may be a new dependency or a website-only feature. Trace its imports before adding it. A missing observation does not establish that a file was removed. Compare hashes even when URL versions change.

After reviewing a changed, unmodified vendor file, update just that file and its pin with an explicit path.

```sh
python3 scripts/scanner_update.py QuickScan-JS.zip \
  --path /newscanplus/assets/js/app/variants/pokemon.js --apply
```

For an adapted file, merge by hand. Preserve the iPhone behavior described in `adaptation`, set `upstream_sha256` to the captured hash, and refresh the URL, local `sha256` and byte count. New dependencies also require a feature and a manifest entry. Rebuild the [Quick Scan Watch baseline and ZIP](../tools/quick-scan-watch/README.md#verify-the-download) with the build number containing those changes.

## Verify an update

```sh
python3 scripts/check_scanner_runtime.py
node --experimental-vm-modules --test Tests/JavaScript/*.cjs
python3 -m unittest discover -s scripts -p 'test_scanner_update.py'
```

Check both OpenCV builds against the unmodified capture before accepting a new decision fingerprint. The focused GitHub Actions scope `text_assist` runs the simulator checks for Vision, reference images, database updates, Photo and manual search.

On an iPhone, try a regular and a Pokémon Center stamped copy of the same card in Live and Photo modes. Check the suggested product, confirm printing, remove the card and scan the next one. Repeat offline, then retake a photo and open manual search during review. Check focus, camera size, price-tag capture and recovery from interruptions on the device.
