# Updating scanner recognition

## Build 156 recognition update

The December 29 TCGTracking desktop capture contained 52 of the 55 bundled scripts. Relative to Build 155, 37 upstream files were identical, including the module loader, image scanner and lattice detector. The 15 changed files had no new dependencies. We retained the three files absent from this capture, `frame.js`, `card-watch.js` and the non-SIMD OpenCV build. The website's webcam UI and remote OCR assets are outside the iPhone bundle.

The manifest pins twelve changed files byte for byte. Three hand merges in the table below preserve iPhone behavior. All eight locally adapted files have both original and local hashes. The [Quick Scan Watch extension](../tools/quick-scan-watch/README.md) compares against the originals.

| Changed files | Behavior |
| --- | --- |
| `app/quickscan.js`, `app/desk-images.js`, `app/scan-engine.js` | The iPhone uses the finer 12 × 12 warp, tuned JPEG ladder and 65% body / 35% footer sharpness score. One strict rectification serves both edge and focus checks. Live uses best-crop search at initial motion lock and for up to three crop retries. Best-crop stages widen above distance 5.5, try line detection above 7.5 and exclude results above 6.5 from tracking and retained borders. |
| `app/image-ocr.js`, `core/ocr/layouts.js`, `core/ocr/tiebreak.js` | Higher-resolution OCR and Pokémon contrast enhancements. The iPhone adapter sends both Pokémon number corners and a normal/inverted pair of detail crops through one local Vision call. |
| `app/desk-results.js`, `core/setrank.js`, `app/reprint-rerank.js` | Updated printing groups, specialty set penalties and reprint comparisons. The iPhone still restricts recommendations to displayed candidates. Website-only pack expansion and automatic finish changes stay off. |
| `app/pokemon-pill.js`, `app/pokemon-watermark.js`, `app/variants/pokemon.js` | Revised footer and watermark guards, stamp, Basic Energy and foil evidence. Product recommendations require eligible sibling candidates and trusted artwork. |
| `app/variants/mtg.js`, `onepiece.js`, `yugioh.js` | Updated Magic collector star/dot and foil checks, One Piece alternate-printing comparisons and Yu-Gi-Oh! set-code and copyright reads. Magic uses the original high-resolution crop if available. Vision checks same-code 1996/2020 siblings and rejects ambiguous set-code evidence. |

The phone keeps the 2048-pixel long-edge cap for Live stills to limit memory use. Desktop allows 3840 pixels and can choose a later webcam frame for the thumbnail. On iPhone a blurry observation triggers a fresh match so the thumbnail and sticker always belong to the matched frame. The warp mesh controls geometric resampling and is independent of the binder pocket count.

The scanner runs bundled JavaScript from the app's local server. Quick Scan Watch helps a developer review future updates. Changing recognition code still requires building the app. Game pack downloads continue to use the app's separate database updater. Build 141 adds [optional hosted New Scan Plus recognition](HostedNSP.md) in Swift. The bundled modules, website UI and public TCGTracking Scan API remain separate.

## Capture and review

**Live Scan** freezes a frame before recognition. At the review gate, the app requires a fresh single-frame result, all corners in view, sufficient image detail and a check against the current preview. It rejects frames older than 750 ms and can request up to three quick retries before backing off. Crop retries can evaluate additional contours. A delayed absence cannot release duplicate protection. Review and optional sticker crops use the same verified frame.

**On-device Binder Scan** uses one stopped-camera still and the local image scanner with a 20-card limit. It preserves reading order and retains separate detections for identical products. Only detections with a usable crop and confidence of at least 50 enter review. The bridge returns one page to its original shutter command so per-card messages cannot overwrite one another. Swift presents each pocket separately and waits for confirmation. Skipping, ending review or leaving manual search does not automatically save anything. An unsuccessful save leaves the current selection in place. The pending queue is held in memory. It is lost if the app terminates.

Binder review uses the base visual candidates. A local, metadata-free preview can show validated card outlines for navigation. The additional single-card artwork and collector checks, automatic text fallback and sticker reading stay off for a page. On-Device mode sends no camera images to a hosted service.

### Close matches

The local adaptation of `quickscan.js` passes tentative results to the app bridge after motion checks. The bridge tracks the same two distinct catalog references in either order. A missing or unstable outline, tilt warning, movement, a different pair or a gap over one second restarts the count. The bridge requests a crop only when opening a review or offering a comparison.

| Live Scan outcome | Minimum observations and time | Evidence |
| --- | --- | --- |
| Open review early | 3 across 850 ms | Lead confidence at least 50, best distance at most 11.5, distance gap at most 1.5 |
| Offer **Compare Matches** | 5 across 2 seconds | Weaker pair with confidence at least 10, best distance at most 15 and gap at most 0.5, with no other match settling |

The weaker pair stays in the current camera session for up to 15 seconds. Compare retrieves it once. Only an explicit selection can save a candidate. Other unresolved cards retain the four-second manual search prompt. Verify both paths with physical cards, including removal, another identical copy, backgrounding and a rescan with tag reading enabled.

With diagnostics enabled, `web.recognition_plugin` records each collector or artwork check's decision and elapsed milliseconds. `web.recognition_review` records the overall result. Candidate indexes there are zero-based positions before any promotion. `recognition.choice` records the position the user saved in the displayed order. `recognition.choice_undone` reverses that choice by its local random ID. These counts describe selections. They cannot establish whether a card was identified correctly. No product references, card names, OCR text or images are included in these events.

## White Flare patterns

Build 153 adds a manual version picker when the top match is a listed English Pokémon White Flare product. Compare the physical card with **Regular**, **Poké Ball** and, where available, **Master Ball**. Tap the card to save the chosen version. The image ranking and the two-card **Compare Matches** flow stay unchanged. A version selection requests pricing for that product, printing and condition.

For Mienfoo 052/086 the regular product is 642164, Poké Ball is 642406 and Master Ball is 642334. Both patterns use Holofoil. Mienfoo 133/086 is a separate illustration. With the English Pokémon pack installed, search also accepts `Mienfoo pokeball`, `Mienfoo Poké Ball` and `Mienfoo Poke-Ball WHT` when an artwork entry is missing.

[PokemonPatternCatalog.swift](../CardShowScanner/PokemonPatternCatalog.swift) loads [WhiteFlarePatterns.json](../CardShowScanner/Resources/WhiteFlarePatterns.json). To update the data, cross-check English group 24326 (WHT) against the [product and finish snapshot](https://raw.githubusercontent.com/nemixis/tcgpricedrop/1661057adfbb0e47991d825dd5e7a7d27baee901/prices/wht.json) and the [second product list](https://raw.githubusercontent.com/Angello15/coleccion-tcg-datos/76616b2a1f7da5df7e2c0e307dbb56c83879d0a3/tcgcsv/24326.json). Keep only verified names, numbers, finishes and distinct product IDs. Never infer missing variants from ID sequences or include prices and SKUs. The current file contains 80 regular products, 80 Poké Ball products and 72 Master Ball products.

## Where to change a feature

All paths below are relative to [ScannerRuntime](../CardShowScanner/Resources/ScannerRuntime/). The [manifest](../CardShowScanner/Resources/ScannerRuntime/manifest.json) assigns each vendor file to a feature.

| Responsibility | Feature names | Entry points |
| --- | --- | --- |
| Camera frames, card boundaries and still images | `capture`, `geometry`, `photo`, `opencv` | `app/quickscan.js`, `core/card-watch.js`, `core/detect.js`, `app/image-scan.js` in `newscanplus/assets/js/` |
| Candidate generation, hashes and workers | `engine`, `matching` | `app/scan-engine.js`, `core/hash.js`, `core/localmatch.js` |
| Pack data and printing groups | `database`, `results` | `core/pack.js`, `app/desk-results.js` |
| Collector numbers | `ocr` | `features/collector.js`, `core/ocr/layouts.js`, `core/ocr/tiebreak.js` |
| Reprints and variants | `variants` and individual games such as `variants/pokemon` | `features/variants.js`, `app/variants/index.js`, individual game files |

### Add a review feature

Register an app-owned module in [features/review.js](../CardShowScanner/Resources/ScannerRuntime/features/review.js). Give it an `available(input)` check and a lazy `load()` that returns two functions.

1. `supports(pack, candidates, accepted)` checks if this match needs the feature before doing image work.
2. `refine(input)` returns the original candidate objects in the suggested order. Use the supplied `thumb` and check `signal.aborted` around asynchronous work. Return the original order if evidence is weak. Add tests to the appropriate `Tests/JavaScript/scanner-*.test.cjs` file.

The bridge runs these checks once on a settled Live match or a single Photo result. A timeout after 1.2 seconds, conflicting suggestions or missing evidence leaves the base result available. A suggested alternative requires confirmation and keeps its own score and printing options. Plugins cannot add products, set prices or confirm a scan. Retakes and manual search invalidate old work.

The collector module sends a sheet of number crops to Apple Vision on the phone through `readCollector`. It uses the December crop and tiebreak rules. The desktop OCR models are excluded from the app and the local adapter never requests them. Sticker reading and manual text search have separate lifecycles.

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

Check both OpenCV builds against the unmodified capture before accepting a new decision fingerprint. The GitHub Actions scope `photo_scan` runs the native scanner checks and a two-card binder review with a simulated camera. The scope `text_assist` runs the simulator checks for Vision, reference images, database updates, Photo and manual search.

On an iPhone, try a regular and a Pokémon Center stamped copy of the same card in Live and Photo modes. Check the suggested product, confirm printing, remove the card and scan the next one. Repeat offline, then retake a photo and open manual search during review. Check focus, camera size, price-tag capture and recovery from interruptions on the device.

Try a dark and a light Pokémon number strip, an older bottom-right collector number, same-code Yu-Gi-Oh! reprints with different copyright years, a modern Magic star/dot pair and a One Piece reprint. Cover the number or tilt a foil into glare. Check that a weak or contradictory read still allows manual selection. Switch cards during focus recovery and verify the thumbnail and sticker belong to the final matched card.

For a physical binder test, include two identical cards and an empty pocket. Check reading order and the number of detected cards. Add one copy, skip the next, try manual search and finish the page. Verify the saved count, condition, location, Undo and the return to a focused full-screen camera. Try a page with glare, then a blank page. With sticker reading on, confirm a single-card scan reads the tag. Confirm that a binder page never assigns one sticker to multiple cards.
