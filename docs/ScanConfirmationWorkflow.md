# Card-show scan workflow

## Scan home

Set **Game**, **Camera**, **Condition** and **Destination** on the Scan tab. Changes apply to upcoming cards. The destination is saved per seller. More than six locations open a searchable browser. The app uses Unassigned if a destination is unavailable. Changing games in Research leaves the scanner game alone.

- **Scan into Inventory** stages cards for one location. Tap **Add 1 Card** or the displayed copy count to add them to local inventory. This also works if you skipped setup or connected TCGTracking.
- **Scan into List** saves a list with the first confirmed card. Leaving an empty draft keeps the previous session active. **Finish List** opens the saved list in one tap. You can add those cards to inventory later.
- **Resume Scanning** appears when there is work to continue. Tap the list, inventory location or post-show count. Expand the section to see other locations. To start a new inventory scan while one is paused, select a different destination. Post-show counts still require a review and an explicit Add or Replace.
- **Open Existing List** goes to Lists for older scans. Confirm before switching from an active session to a different saved list.

## Ready for Show

Open **Show → Ready for Show** before leaving Wi-Fi. Selecting a game also sets the game for new scans. If files are missing, tap **Scan** and start a scan to download them. Pull down to recheck. Open the other rows to review permissions, today's show, inventory and saved scans. The label printer and **Market pricing** are optional. Tapping the latter tests one public Pokémon sample, regardless of your game, without sending any inventory.

## Camera controls

Tap the preview to request focus, or use the viewfinder button to focus in the center. Some phones let WebKit target a point, others support only autofocus or no focus control. **Clear** means the center shows detail. **Hold steady** is a hint to check distance or glare. Either way you can take a photo.

After four seconds without frame progress the scanner tries the selected camera again once. A repeated stall before ten seconds of stable playback leaves retry to you. Active reviews and manual searches suspend automatic recovery. To share recent camera events, open the bug button from Scan or Research and choose **Add camera details** when diagnostic recording is enabled. Review the attachment before sending.

Each new scanner opens on **Rear**. In Scan and Research, use **Rear** or **Front** just below the header to switch cameras. Tap the selected side again to retry if the preview looks wrong. Retakes, manual search and changes between Live and Photo keep your selection until you leave the scanner.

If the rear camera rejects the capture settings, the scanner can try a specific rear lens identified by the phone. It checks the returned video track before starting recognition. Front remains a manual choice. If a retry fails, the message distinguishes camera access, the wrong side, unsupported settings, missing or busy hardware and playback. Only an iOS permission denial calls for changing Settings.

For a device check, start **Scan into Inventory** with price-tag checking on and the location **Unassigned**. Select **Front → Rear**, scan a tagged card, open and close Search, and retry Rear. Verify the physical lens by covering it. The pending card and its tag reading should appear exactly once. Repeat without tag checking and in **Scan into List**. Check a Photo retake and a fresh Research scan. Camera details include only approved event categories, never a device name, device ID, frame or raw camera error.

In Photo Scan, bring one card close enough to see its details while keeping all four corners visible. The white corner marks show the clear space between the controls. They do not crop the photo or set an exact size for the card. Use the centered shutter for one card. To scan a binder, keep the whole page visible and tap **Binder page** on the left. **Search** stays on the right.

The finish action sits beside the totals in Photo Scan and at the bottom left in Live Scan. Use the top-left arrow to close an empty scan. **Save & Close** keeps a scan available to continue. The pause icon stops the camera while you stay on this screen.

| Scan | Finish action | Verify on a practice profile |
| --- | --- | --- |
| Personal list | **Finish List** | Open the exact saved list in one tap. Return to it after resuming from both Scan and Lists. Inventory stays unchanged. |
| Inventory | **Add 1 Card** or **Add 3 Cards** | Change the quantity of a row or swipe to remove it. Only pending copies count toward Add. The previous copies in a continued source are already in stock. |
| Post-show | **Review Count** | Check the totals before choosing Add or Replace. Continue Scanning returns to the camera. |
| Older website comparison | **Finish Game** | Return to the comparison to finish any remaining games. |

The drawer starts collapsed unless you already chose a layout. The latest confirmation and sticker result stay visible beside the camera. Tap the chevron next to the total to show the list, then tap a card to edit or swipe to delete. **Undo** and **+ Copy** act on the most recent eligible confirmation. On a binder page this can be a different card from the final pocket. A condition abbreviation on the copy button identifies the grade being copied.

## Recognition

Recognition code, its module graph, and scalar/SIMD OpenCV builds are bundled in `Resources/ScannerRuntime`. A loopback-only server exposes those assets to WebKit on a stable local origin, serving the selected game’s native App Support cache across app launches and migrating valid earlier IndexedDB entries. The camera does not load the remote quick-scanner page; the separate pricing-only context described below uses its public first-party document. `manifest.json` records exact upstream URLs, retrieval date and SHA-256 values. Source comments are retained. One recorded adaptation adds `resolveCandidates=false` to bypass CDN/image-assisted reranking, preserving local hash candidates and the captured thumbnail for manual confirmation. The existing user authorization for this integration remains established.

The selected game's recognition pack downloads from the existing static host and retains its original integrity checks and storage schema. Camera startup first attempts a complete validated cached v2/v1 database with zero network fetches. Check Database Updates explicitly checks the index; unchanged shards are retained. Missing or damaged cache entries are repaired. Cache writes/complete markers are awaited and cache failure is visible. Prices are looked up separately through the catalog-detail endpoint and the app's persistent first-party website session, using the exact printing plus `language|condition` quote. No credentials are bundled; users may opt to remember their own sign-in in device-only Keychain storage. A captured public price fixture belongs to the test target only. Offline price storage remains out of scope. Card artwork URLs may still require network access; the captured camera thumbnail is kept for review in memory.

Recognition waits for at least three consistent observations spanning 600 ms when accepted, or 1,500 ms for a stable ambiguous result, with confidence at least 50. A different full winner restarts settling. Slow-frame gaps restart the observation window without losing partial-update metadata. These are review heuristics, not a measured accuracy guarantee. The camera overlay draws the outline without a guessed name or cached NM price.

The full-height candidate sheet freezes the image and up to five matches. For a single match, check the captured card, identity, condition, printing and destination. If the catalog image is available, expand **Compare with catalog image**. The pinned Add button names the next pocket on a binder page or finishes the page when no other pockets remain. **Show full page** expands the on-device binder photo and its position overlays. The strip shows the current pocket and any added or skipped cards.

For multiple matches, a two-column grid shows large 5:7 artwork with name, set, number, printing and selected condition below. Verified 400px CDN artwork is requested for known 200px product URLs. Accessibility text sizes use one column. New cards start at the preferred scan condition, initially Near Mint. A visible Condition dropdown above the grid applies to the physical card. Each match has a separate Type / printing dropdown below its artwork/Add button, so an alternative card's finish can be selected without saving it or changing an unrelated card's printing. Opening or changing these menus never confirms a card. Tap the correct match to explicitly confirm and save using its displayed condition/printing; no second confirmation is required. An option change refreshes the exact market quote/SKU, retaining the frozen recognition snapshot. Market value is shown when available, without offer calculations.

The first batch detail response also supplies printing choices for alternative matches, so Normal-only downloaded metadata does not hide a returned Reverse Holofoil option. This enriches separate menu choices without changing the recognized candidate snapshot, order or identities. Late responses cannot update another selection or scanning attempt.

After four seconds of observed card-like outline/solid scan activity without a settled review, the app offers Search Manually or Keep Scanning. Brief tracking loss up to one second keeps the attempt; a longer absence starts a new attempt. The prompt is offered once for continuous observation and is suppressed during confirmation, saved-card removal wait, pause/background and stopped capture. It arrives on the next observed frame at or after four seconds, not from an empty-camera timer. Before recognition, continuous observation cannot prove two physical cards are the same; changing cards without removing them from view is not an identity guarantee. If no outline is detected, the permanent Search Manually button remains available.

While the prompt is open, result/hide delivery is held. Keep Scanning rearms complete candidate delivery with the same camera stream and retains the offered attempt. Search Manually stops capture and opens the existing catalog against the current list/session; its condition, printing, exact pricing and explicit-add behavior are unchanged. Closing search returns to the existing scanner. No automatic mock fallback or save is introduced.

The green outline is the engine's current accepted match on a tracked quad. The app separately requires repeated observations before presenting the frozen confirmation. Movement invalidates scan state and can replace the accepted card outline with a newly detected holder outline; a visible holder outline does not establish a newly accepted holder match. Build 11 did not change border tracking. [Build 12](SteadyCardBorder.md) adds a bounded geometry-only retry and requires a fresh accepted match before green returns.

## Build 11 phone check

[macOS CI at `48d50a3`](https://github.com/wgreelish-png/scanner/actions/runs/40404140351) passed 146 native cases, the swipe-delete simulator UI test and the unsigned Personal Release iPhone build. All 75 JavaScript tests (including six new timeout/prompt regressions), 20 Python tests, 38 Swift grammar checks, source/resource membership and 47 pinned runtime assets passed. This proves automated logic and compilation, not actual iPhone popup timing, camera transitions or top-loader recognition accuracy.

1. Scan a card, select a condition above the matches and an alternate match's printing below its artwork. Check the market quote, tap the card, then verify its stored condition, printing and SKU. Start another card and verify Near Mint resets.
2. Leave a difficult card in view for four seconds after its outline is detected. Check the manual-search prompt. Choose Keep Scanning and verify capture resumes without a new camera prompt or repeated popup for the continuously observed card.
3. Remove the card for over a second, then try again. Choose Search Manually; search, confirm and add the correct card to the same list. Verify prior rows/offers remain and a new quantity-one row is appended. Close search and check scanner return.
4. Verify an empty camera does not prompt, ordinary successful scans go directly to confirmation, a pending confirmation is not interrupted, and no-outline failures can use the permanent Search Manually button. Pause/background/resume and check for stale popups. Real iPhone timing, dropdown interaction and sheet transitions require this device pass.

An exact quote already loaded for the selected product/printing/condition is retained. Otherwise the confirmation waits at most four seconds for its online quote, then saves unpriced if necessary. Stale responses cannot replace a newer selection or change a saved row. Missing quotes remain unavailable; zero remains a known price. No condition discounts are estimated. HTTP failures log their status code without response content; the fresh phone log identifies repeated HTTP 401 responses even after the earlier public pricing view was ready. The supplied successful signed-out HAR has no Cookie/Authorization header and uses the genuine Quick Scan first-party origin. The new pricing transport follows that public browser context. Successful live iPhone pricing still needs verification.

A successful Add or candidate tap appends a distinct quantity-one row and releases the review. Failure keeps all selections and permits another tap to retry. Double taps, subsequent frames and a late quote after Discard cannot save a second row. After saving, remove the card for the next recognition, or intentionally choose **Scan Next Card** for an identical physical copy. **Discard & Scan Again** abandons an incorrect snapshot. Review survives background stop/restart within the current view; unconfirmed cards are not persisted across app termination. Camera-track interruption or a rejected scanner operation stops the loop, releases the stream/overlay and offers explicit retry without switching to mock.

New scan rows use strictly increasing `addedAt` timestamps with an ID tie-breaker for historical ties. Review defaults to Scan Order; CSV, duplication and saved offer lines use the same order. Editing a row never merges it into another matching row. The existing storage schema is unchanged. Historical merged quantities remain intact: the original physical scan order cannot be recovered from already merged data.

## Validation

Run:

```bash
node --experimental-vm-modules --test Tests/JavaScript/*.cjs
python3 -m unittest discover -s scripts -p 'test_*.py'
python3 scripts/check_xcode_sources.py
python3 scripts/check_scanner_runtime.py
xcodebuild test -project CardShowScanner.xcodeproj -scheme CardShowScanner -destination 'platform=iOS Simulator,name=iPhone 16' CODE_SIGNING_ALLOWED=NO
```

Choose an available simulator name on your Mac. The pull-request workflow chooses an available iPhone automatically. The supplied native tests cover persistence, freeze/retry behavior, exact condition quote parsing, separate duplicate rows, reopened order and session continuation. JavaScript tests use fake camera/module objects; they do not establish recognition accuracy.

Required real-iPhone checks before using with customers:

1. Tap **Scan into List** and verify no mock result and the local WebKit camera permission/startup path. Verify local-origin camera security, worker/OpenCV startup, and large pack memory usage.
2. Download Pokémon; scan a real card. Compare captured image, candidate/reprint identities and accuracy. Test the other supported games separately.
3. Hold a recognition while moving the camera to another card: the review must not change. Check alternative selection and each condition's online market value/SKU. Test denied permission, network failure and unavailable quotes.
4. Confirm A, B, A as three distinct rows; remove each card between scans. Test intentional identical copies with Scan Next Card. Review physical-stack order, background/resume, completed/standalone list continuation and CSV.
5. Close and reopen the app without connectivity after a successful database download. Recognition startup and cached-pack behavior are required to work, but are **not yet device-verified**. Prices should clearly be unavailable. Do not describe offline recognition as production-ready until this passes.

No successful Xcode build or iPhone validation is implied by Linux grammar/JavaScript checks.

## Recovery and verification for this continuation

The prior workspace commits `3a369dc` and `c6538bf` were not present in the available checkout or advertised remote branches. Inspection found the substantial implementation at remote commit `225ac77` on `codex/scan-confirmation-flow`, already associated with PR #1; this work continues that branch rather than recreating its bundled assets.

Further fixes remove the editor's residual merge path, require explicit service-level acknowledgment of switching active lists, clear the editor's price/SKU on a condition change, preserve diagnostics, and test stale pricing, partially mutated failed-save rollback, same-identity edits, legacy quantities, saved offers and list resumption.

Passed locally: 62 JavaScript tests, including guarded website sign-in, actual packaged scalar/SIMD WASM initialization, synthetic hash/match and blank-frame pipeline rejection; 20 Python helper tests; 47-asset integrity/dependency checks; Swift grammar and Xcode source/test/resource membership checks. The scalar and SIMD runtimes are isolated in separate Node processes, matching the app's one-build-per-JavaScript-realm design.

`xcodebuild` is unavailable on this Linux machine. macOS CI at 4ab1c5d passes all 83 native tests and the unsigned Personal-scheme Release iPhone build, including camera authorization policy, actual Keychain access, negotiated cash and transaction cases. The build-5 phone log confirms repeated zero-download cache loads, real recognition and four priced saves. New offer taps, permission dialogs and scanner reuse still need the [final phone check](PersonalIPhone.md). Cached files, Node initialization and mocked camera callbacks are not evidence of offline iPhone scanning.

## Full-screen camera UI

Live camera fills the scanner edge-to-edge; it is no longer a fixed-height panel in a scrolling page. Floating controls provide back, pause/resume, game/provider options and retry. The bottom overlay shows market-only batch totals, list review, finish, and an explicit next-card action after saving. Mock mode remains explicitly labeled and lives under Developer Testing.

Recognition presents a full-height candidate sheet over the camera. Candidate, printing, condition and market details scroll inside it; Discard and in-progress feedback stay pinned. Use the pinned Add button for a single match or tap the correct candidate in the grid. Check editions or conditions when prompted. Swipe dismissal is disabled so a pending result cannot be abandoned accidentally. Saving or discarding closes the review and returns to the full camera. Camera backgrounding/navigation guards are retained. Native rendering, safe-area layout, rotation, larger text and sheet behavior still require an iPhone/Xcode check.

## Cache, grid and public-request validation

The packaged pricing function runs through `WKWebView.callAsyncJavaScript` in the HTTPS Quick Scan page's own world after normal public-page initialization and full document completion. Camera/microphone capture is denied there; only the redundant remote OpenCV vendor loads are blocked. Browser fetch supplies the real first-party context; no Origin, Referer, user-agent, authorization token or cookie value is manufactured. The function rejects redirects and responses over two MB, times out at four seconds, and preserves returned HTTP errors. The recognition engine continues to use the local bundled runtime. Warmup is asynchronous and does not block cached recognition. The explicit connection step supports native remembered sign-in or the website, and users may continue without prices.

New diagnostic fields distinguish `downloaded_bytes`, `cached_shards`, `source`, `cache` and `persisted`. A short load time alone never proves a download or a durable cache. Real WebKit eviction, disk-full behavior and the pricing view’s native execution remain required iPhone checks.

The captured price-only response tests Nidoran normal NM/LP and reverse NM, selection of the third alternative, and unavailable market fields that must not use direct/live/top-level substitutes. Source checks verify PricingRequest.js is in the app target and the captured response is in the test target only. No raw HAR or credentials are committed.

## Native cache and negotiated totals

Build 2 replaces reliance on WebKit writes with `ScannerDatabaseCache`, an actor-backed store under Application Support/ScannerDatabase-v1. The localhost server accepts cache requests only with its per-process token and exact host/origin. Entries use SHA-256 filenames, bounded binary/JSON framing and atomic replacement; cached bytes never choose filesystem paths. Limits are 32 MiB per encoded entry, 512 MiB total and 8,192 keys. Valid old web entries migrate on read. Complete-pack markers commit before old data is pruned; a failed replacement preserves the last complete database. Native files are excluded from backup and cleared only by the explicit scanner-cache action. Lists/sessions/saved estimates use their existing separate persistence.

Database tests exercise fresh pages with unavailable IndexedDB, migration, v1/v2, corruption repair, failed writes and failed complete-marker replacement. Five native cache tests are supplied for real file reopen/overwrite, clear isolation, corruption/symlinks, limits and request policy. Native tests and physical persistence remain unrun here.

Offer review accepts a custom whole-list cash amount, shows its difference from the calculation and updates the selected cash total/spread. Blank returns to calculated cash; $0 is preserved. Values must be valid USD cents and nonnegative. Saving an estimate stores an optional custom amount in its existing JSON; old snapshots and the SwiftData schema remain intact. Five native offer tests cover legacy decoding, zero, validation, snapshot preservation and reopen with unpriced cards.

App orientation is portrait-only, including full-screen iPad compatibility. Six pricing transport tests cover trusted public-page navigation, reason redaction, actual candidate batching and WebKit content-rule compilation. These 59 total native tests require Xcode. Branch pushes now trigger macOS simulator tests and Release compilation; a configured workflow alone is not a passing result.

Build 3 adds directory-alias cache reopening, a native regression case and accepted/rejected cache inventory counts. Debug web views are inspectable in Mac Safari for comparison with the working public website. The latest phone logs still show HTTP 401 pricing and another download after successful native writes; these remain device acceptance failures until reproduced successfully.
