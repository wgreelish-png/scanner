# PokeDen Collectibles — confirmed physical scans

Native SwiftUI and SwiftData app for iPhone running iOS 17 or later. Version 1.0 (170) includes [TestFlight setup and access guidance](docs/TestFlight.md), [Mac signing instructions](docs/TestFlightSigning.md) and [beta review notes](docs/TestFlightNotes.md).

For development, start with [Project context](PROJECT_CONTEXT.md) and [Working in this repository](AGENTS.md). See [Integrations](INTEGRATIONS.md) for service boundaries, [Known issues](KNOWN_ISSUES.md) for open findings, [Roadmap](ROADMAP.md) for proposed work and [Changelog](CHANGELOG.md) for build history.

Double-click **review.command** on a Mac for a [local simulator review](docs/SimulatorReview.md#run-on-your-mac). Run `./review.command tags` for just the label workflow or `./review.command full` for 150 checkpoints on three iPhone sizes in light and dark mode (900 screenshots). Filter the gallery by feature, phone, appearance or findings. Use `./review.command photo` to review single-card photos, missed scans and the simulated NSP exchange.

Build 170 adds **Settings → Diagnostics → Automatically share failure logs**. Each seller can opt in separately when a private feedback service is configured. [Failure reports](docs/DeviceHealthMonitoring.md#automatic-failure-logs) include up to 30 minutes of active use before an error. A clean session sends nothing.

Build 169 updates the seller workflow from setup through checkout. In Photo Scan, center one card and keep its four corners visible. The open guides leave room for the controls. Recognition still uses the whole image. [Print Order](docs/LabelPrintOrder.md) separates printed and applied totals and highlights the next sticker. Quick Feedback can save a private draft on the phone before you decide whether to send it.

Build 168 keeps binder pocket numbers in place when an edge card extends a few pixels beyond the photo. [Binder photo checks](docs/SimulatorReview.md#binder-photo-checks) include five pages in the repository. Run `./review.command binder` to review the angled page or select another with `--binder-page`.

Build 167 asks for a seller name once per profile. **Settings → Price Tag Name** shows a sample tag and lets you change or remove the name. The built-in PokéDen price layout places the seller beside the illustrated wordmark and the condition below the price. [Label settings](docs/PriceTagDesigner.md) carry across inventory, saved lists and individual custom tags. Saved print batches keep their original artwork.

Build 166 retries a [rear camera](docs/ScanConfirmationWorkflow.md#camera-controls) that rejects the requested settings when it can identify a rear lens. It also adds the [Seller and condition template](docs/PriceTagDesigner.md#identify-a-sellers-cards) for a logo, seller name or code, price and card condition.

Build 165 adds [Price Tag Designer](docs/PriceTagDesigner.md) in **Settings**. Import a logo, move and resize fields, save templates and choose a different default for each inventory location. Use **Show → Price Tags → Custom → Deal** for signs such as **3 for $5**.

Build 164 shows [market prices in saved lists](docs/StandardMarketPricing.md#market-prices-in-saved-lists). Open **Lists** to update personal list values. Pull down for a fresh check. Card Details and Research share quotes for the selected printing, condition and language. Checkout keeps the prices you reviewed.

Build 163 adds **Show → Ready for Show** to check game files, camera permission, show dates, inventory, saved scans, printer connection and optional public pricing. The scanner adds [focus hints and a single automatic retry](docs/ScanConfirmationWorkflow.md#camera-controls) for a stalled preview.

Build 162 starts each new scan on the rear camera. Tap **Rear** or **Front** below the preview header to switch cameras in Scan or Research. Tap the same button again to retry.

Build 161 simplifies the [camera controls](docs/ScanConfirmationWorkflow.md#camera-controls). The bottom-left button reads **Finish List**, **Add 3 Cards** for three pending copies, or **Review Count**. **Save & Close** leaves the scan available to resume. Open the drawer beside the total to edit or remove a scanned card.

Build 160 puts **Scan into Inventory**, **Scan into List** and **Resume Scanning** on the [Scan tab](docs/ScanConfirmationWorkflow.md). Set your game, camera, condition and destination before opening the camera. Resume a paused inventory scan, post-show count or active list from the same screen.

Build 159 adds [saved binder pages and count decisions](docs/InventoryCheck.md). **Add Missed Card** opens catalog search for a pocket. Tap cards in **Binder Pages** to keep track of what you have checked. **Post-Show Count → Review Differences** separates quantity changes, missing, new and matching cards. Mark unscanned copies before replacing stock. The app never infers revenue from a recount.

Build 158 uses [one checkout](docs/ShowInventoryTransactions.md) for sales, trades and purchases. Open **Show → Record Transaction** or select cards in **Inventory**. Filter between locations without losing cards, check market and cash totals together, and record once. Tap **Receipt** or **Undo** on the screen you return to.

Build 157 brings inventory, finished counts and saved lists into [one price-tag workflow](docs/LabelPrintOrder.md). Open **Show → Price Tags → Lists**, choose a list and filter to **Missing Tags** or **Changed Prices Only**. Search and tap **Select Only Results** to narrow the batch. Preview, print and match the strip using **Print Order**. **Save Batch** lets you resume later.

Build 156 lets you tap any outlined card or number in **Scan Binder Page**. Review in any order. Saved cards and labels in **Scan Order** follow the original numbered positions. Check the physical stamp and printing when two editions tie. A missed single photo offers **Look Up PSA Slab**. [Recognition updates](docs/ScannerRecognition.md) include 15 revised scanner modules.

Build 155 adds delivery details and retry controls to **My Feedback**. If reports from Build 154 stay queued, [update the existing Worker](server/feedback/README.md#recover-reports-stuck-on-queued) and retry the saved report. Build 154 can deliver it without a new app installation.

Build 154 adds a small **Quick Feedback** button to the five tabs, scanner, match review and frequently used inventory and printing screens. Write a note without leaving the current task. Use **Save** for a local report or **Share Report** to choose a recipient. [Connect a private feedback inbox](server/feedback/README.md) before archiving to enable **Send**, offline retries and issue status in **My Feedback**. Reports saved locally require a separate send action even after setup.

Build 153 adds a [White Flare version picker](docs/ScannerRecognition.md#white-flare-patterns) for English Pokémon. When Mienfoo 052/086 comes up, select **Poké Ball** and tap the card to add it. You can also search for `Mienfoo pokeball`.

Build 152 moved the main action to the bottom left and **Search** to the right. **Condition** and **Location** have their own row.

Build 151 adds **Scan Binder Page** to Binder inventory scans and post-show counts with tag reading enabled. Use **Photo Scan** to review up to 20 cards per page. Page scans skip stickers. Single-card photos keep your tag setting.

Build 150 lets you choose **Add to Inventory** or **Replace Inventory** at the end of [Show → Post-Show Count](docs/InventoryCheck.md). Scan just the extra cards to add them, or scan every copy across all games to replace a location. Review shows both resulting totals before confirmation.

Build 149 brought post-show stock review into one place with resumable counts and a comparison CSV.

Build 148 added saved condition matching during rescans. Regular scans still start with your scanner preference.

Build 147 starts new inventory scans in **Unassigned**. Standalone users also get **Toploaders** and **Binder**. Add categories under **Show → Inventory → Inventory Settings → Add Local Location**. [Price tags](docs/LabelPrintOrder.md) now default to scan order and the PokéDen logo. Match each printed sticker to its card, or make a graded tag from Research or an eBay sold-listings search.

Build 146 added a [manual checklist](docs/InventoryCheck.md#manual-checklist-for-missed-transactions), now under **Post-Show Count → … → Manual Checklist**. Review shortfalls, export a CSV and record missed sales or moves without clearing inventory.

Build 145 shows [Print Order](docs/LabelPrintOrder.md) after printing inventory or saved-list tags. Follow the numbered stickers, check off each card and reopen the checklist in **Price Tags → Last Print Order**.

On a new iPhone choose **Use this iPhone** for local inventory or **Connect TCGTracking** for website locations, imports and pick lists. You can reopen either path in **Settings → Review Scanner Setup**. Skipping setup remains available. Each installation stores its own inventory and transactions. Installing on another phone does not copy the first phone’s records.

Choose **Scan → Destination** to select a location. New profiles start with **Unassigned**. Tap **Scan into Inventory**, confirm the matches and check the quantity on the **Add** button before tapping it. For a list you want to review first, use **Scan into List → Finish List**. You can choose **Add to Inventory** later. See the [show-day checklist](docs/TestFlight.md#before-the-show) for an offline rehearsal.

Connecting later keeps the standalone destinations available alongside selected website locations. Local stock stays separate even if a website location has the same name. Website IDs distinguish matching names. A location previously bound by ID keeps that binding. Setup never deletes stock, signs out a user or grants premium access. **Feature Access** shows connection options. **Send Feedback** previews a report before you share it.

Before connecting a different account on this phone, use **Settings → Inventory Profiles → Create and Switch**. The original profile keeps existing stock, lists and settings. Anyone with access to the unlocked phone can switch profiles.

Use **Resume Scanning** to reopen a saved scan. The location stays reserved for that scan until you finish or discard it. Choose another destination to start adding stock elsewhere. Older lists remain available through **Lists** or **Open Existing List**. The sample scanner is available only in Debug builds.

Settings → **TCGTracking sign-in** offers native username/password fields or **Use the Website Instead** for account features. Market pricing uses Open API without website sign-in. **Remember sign-in on this iPhone** opts into device-only Keychain storage and a single automatic sign-in attempt on later connection visits. **Forget Saved Sign-In** removes that record. The helper follows the website's actual Login link, fills only a uniquely identified first-party POST login form and submits normally, preserving its verification and hidden fields. Unsupported forms stay on the website; failed logins never loop. When returning from a website visit, confirm the account for the active profile or leave website inventory paused. Form submission never claims successful authentication.

The website session is remembered in WebKit's persistent store. Settings and scanner options reopen the account connection screen. Its fixed, full-width Return button ends editing and closes the presenting cover in one action; scanner startup waits for dismissal. Returning preserves the current list and session; opening an account connection from scanner Options pauses capture until dismissal.

## Show inventory

Open **Show → Pick Lists → New Pick List** to review catalog cards across your active TCGTracking locations, including boxes outside your local show inventory. TCGTracking can also report custom stock separately. The app identifies that exclusion when it occurs. Filter by game, set, condition, and minimum or maximum USD market price per copy. Sort by price to compare cards across boxes. Price limits include their endpoints. Leave both limits blank to include unpriced cards.

Select the cards and quantities to bring. Your selection stays with you as you change filters. Review the selected copies, choose the website location you use for the show, and confirm. You can edit the plan until you start picking.

During a run, follow the cards by source location or jump to another box. Pick the full quantity or enter how many you found. **Skip** sets a card aside for later. **Not in Location** records the outstanding copies as missing from that box. Your progress is saved on this iPhone and reopens offline.

Finish the list to save or share its transfer CSV. Each row identifies the source stock row, the destination, the card variant, and the number of copies you actually picked. Use the file to apply the moves in TCGTracking. Its documented **Bulk Import → Add** operation adds copies at the destination and leaves stock at the source. A direct CSV transfer importer is unverified.

Open **Settings → Website Inventory Locations** to choose locations from your TCGTracking account. Browse **BATCH → PKMN → 001** to select **BATCH_PKMN_001**, or search for a folder or a full or partial location name. Each selected location gets its own inventory under **Show → Inventory**. The app uses the website’s location ID and displays its spelling. Turning a location off hides its stock. Turning it back on restores access to its cards and history. Existing local stock remains accessible.

**Show → Inventory** opens on **All Inventory** the first time. Search by name, set, card number, or SKU to see how many physical copies match across the included locations. Choose a location beneath the search field to narrow the list and its count. The app remembers that choice when you reopen Inventory. A link from a saved list still opens its specific location. [Inventory browse and selection mockup](docs/mockups/ShowInventory.png)

Tap **Select** to choose copies for a **Transaction**, **Price Tags**, or **Delete**. Each row starts at one copy. Adjust the quantity for that card and location, or keep searching to add other cards to the selection. A transaction can include copies from several locations on one receipt. Deleting shows the cards and quantities by location for confirmation.

Open the gear in **Show → Inventory** for **Inventory Settings**. There you can filter by game or source, import from TCGTracking or a saved list, scan, add cards manually, resume an unfinished scan, and export. From All Inventory, choose the location for an import, export or clear. To recount, open **Show → Post-Show Count → Start Scanning**.

In **Inventory Settings → From TCGTracking**, choose **Merge** or **Replace** and tap **Preview Import**. Check the location, website quantity, local totals and copies to add or remove. Merge can remove previously imported copies when website stock drops. Cancel leaves your inventory unchanged. Confirm to apply the reviewed download. If local stock or the saved source changed in the meantime, preview it again.

A saved scan list can contain cards for multiple locations. Choose **Scan location** to set the destination for upcoming cards. The list’s **Add to Inventory** action respects the destinations saved on its rows. In an individual inventory, use **Inventory Settings → Move Cards** to transfer a specific quantity to another location, or filter by source to print tags for one list. **Export for TCGTracking** uses the website name for the selected inventory. **Additions Only** compares quantities against that same website location.

## Scan and confirm

Build 140 checks the captured card for motion, blur and clipped edges before Live Scan opens review. Hold the card steady with all four corners visible. For show rescans with tag reading enabled, the app takes the sticker and the review image from the same frame.

Live Scan can bring up closely matched cards earlier when it sees the same two repeatedly. For weaker pairs, choose **Compare Matches**, **Search Manually**, or **Keep Scanning**. Opening a comparison never saves a card. Check the set and number before tapping a match.

**Settings → Diagnostics → Recent visual scan choices** shows how often you saved the first displayed match or an alternate in Live or Photo Scan. The counts cover the retained diagnostic files. A recorded Undo reverses a choice. Manual search, text recognition, failed saves and extra copies are excluded.

Build 113 streamlines manual confirmation into the existing search sheet, adds
optional set/collector-number filters, verifies the local scanner before loading
a page, and records aggregate delivered-frame/camera-on measurements when
diagnostics are enabled. See [scanner polish and phone checks](docs/ScannerPolish113.md).

Use **Scan condition** on the camera screen to set the grade for upcoming cards.
For example, choose **Lightly Played** for a stack, then change one card to
**Damaged** on its results screen. The next card still starts at **Lightly
Played**. The camera remembers your choice when you reopen the app.

**Photo Scan** is available in scanner Options → Scan Mode, alongside Live Scan.
By default, tap **Take Photo** to capture one card, stop the camera and recognize the static
image using the saved on-device database. The camera returns to full-screen
framing after you add or discard a match. The frozen photo keeps the same
framing until the next live picture arrives. On return the app requests the same rear lens
and gives the preview time to refocus before enabling the shutter. If there is
no match, choose **Take Another Photo** or search manually. The capture-mode
preference is remembered.

**Scan Binder Page** is a second shutter in Photo Scan. Choose the game, condition and scan location, then frame the whole page. The app looks for up to 20 cards in one photo. Compare the count with your page and check each crop, printing and condition before tapping a match. Two copies in separate pockets can both be added. **Skip This Card** moves to the next detection. **Search Manually** advances after you save a correction. Closing search without adding returns to the same pocket. **End Binder Scan** keeps saved cards and discards the remaining suggestions. Use **Take Photo** for any missing pockets. With **Read printed price tags** on, page scans are available on-device for **Binder** and locations with “Binder” or “Binders” as a whole word, such as “Card Show - Binder”. Each confirmed pocket shows **Price tag skipped**. With tag reading off, page scans remain available for every location.

**Optional New Scan Plus** is in **Settings → New Scan Plus**. Save your separate NSP key, tap **Test Connection**, then choose **Cloud** to preview each Photo Scan or **Hybrid** to check a local match on demand. Only **Upload This Photo** sends the displayed image. NSP stores matched images. Live Scan and show price-tag checks stay on the phone. Hosted binder reviews show numbered results in service order. Outlines appear when the reported corners fit the photo. Check each card before saving it.

See [New Scan Plus setup and limits](docs/HostedNSP.md) and [Photo Scan and phone checks](docs/PhotoScan112.md).

Live scanning uses an edge-to-edge camera with floating controls. Matches use a two-column grid with large full-card artwork (one column at accessibility text sizes). A short consistency check filters early guesses before opening a full-height list of possible matches. Tap the correct match to save it and return to the camera; Discard stays pinned. Tentative names and cached prices never flash over the camera. The camera is no longer confined to a small embedded window.

When a scan finds a match, the app starts loading artwork for the first candidates. A thumbnail can appear while the larger image loads. You can select the card as soon as you recognize it.

The app bundles camera capture, recognition JavaScript, worker/module dependencies and scalar/SIMD OpenCV (embedded WASM) in `Resources/ScannerRuntime`. A loopback-only asset server supplies a stable local WebKit origin. The selected game’s database is saved to native Application Support files with atomic writes, independently of WebKit quota/eviction. A complete validated database is reused when the camera reopens; existing valid IndexedDB data migrates without redownloading. Scanner options → Check Database Updates explicitly checks updates; missing/damaged files are repaired, and storage failures are shown. Market pricing uses the public Open API for exact-condition SKU quotes. Open API can reuse previously downloaded exact-SKU prices from up to four recent sets during connectivity failures, with cached/offline labels and original timestamps.

A settled recognition freezes its image and alternative candidates/reprints. Later frames and hide/refresh events cannot replace that review. The **Condition** dropdown is always visible above the matches, and each match has its own **Type / printing** dropdown. Choose these before tapping the card to add it; opening or changing a dropdown never saves. Condition applies to whichever match you add, while printing stays specific to its card. Each new card uses the **Scan condition** from the camera screen. The initial setting is **Near Mint**. A new selection immediately clears the prior price/SKU, requests the exact returned `language|condition` quote, and ignores stale lookup responses. Zero is a known price; missing quotes show **Price unavailable**, without estimated discounts or an inherited NM price.

**Tapping a candidate is explicit confirmation and saves that card.** There is no second Confirm button. An exact quote already loaded is reused; otherwise pricing has a four-second confirmation deadline and failure saves an unpriced row. Save failure retains the entire selection for retry; only a successful transaction releases the review. Repeated frames and double taps cannot save another row. Remove the card, explicitly **Scan Next Card** for an identical copy, or **Discard & Scan Again** to abandon a result. Confirmation shows market value only. Cash/trade/maximum offers remain in list review.

Every new physical confirmation appends its own quantity-one row: A, B, A remains three rows. Review and CSV default to persisted scan order. Editing never merges rows. Legacy merged quantities are retained as historical rows; the original order of their individual copies is unknown. Existing sessions, list identity, offer snapshots, export, diagnostics, and the unchanged storage migration path are retained. Continuing a different list explains and confirms finishing the other active session.

In a saved list, tap **Qty** beside a card to change the number of copies in that row. Enter the total or use the plus and minus buttons, then tap **Save**. Other rows for the same card keep their own counts. The list total, current offer and list CSV use the saved quantity. Copies already transferred to Show Inventory keep their recorded quantities.

From list review, **Search & Add Card** searches the downloaded game catalog as you type. Up to five matches appear with large artwork previews; add a number or set to narrow them (`Darkrai` → `Darkrai 99` → `Darkrai 99 Triumphant`). Select a preview, choose printing and condition, then explicitly **Add to List**. This appends one physical copy without opening the camera. Text lookup uses saved metadata; artwork and exact market quotes may need internet. See [manual catalog search and the later phone check](docs/ManualCardSearch.md).

Build 22 originally added [market evidence summaries and native charts](docs/EvidenceVisualizations.md): exact-SKU price comparisons, selectable sales-volume windows, separate graded daily-price/sales charts, and visible coverage/freshness facts. It preserves daily API caching and existing scanning, inventory and offer behavior.

Build 28 combines Market and Graded Research in [one card page](docs/CombinedCardResearch.md). Printing and language stay shared, Market adds condition choices, and Graded adds grader/grade choices. A compact update label and information sheet replace the large evidence block. Chart enhancements remain deferred.

## Quick Scan Watch for Chrome and Edge

[Install Quick Scan Watch](tools/quick-scan-watch/) to flag new or changed JavaScript during visits to TCGTracking Quick Scan. The desktop extension keeps comparisons local and runs separately from the iPhone app.

Quick Scan Watch 1.3.1 compares captures against the 55 Build 156 pins. It lists the exact URLs of modules that were declared but whose contents still need verification. The [scanner update guide](docs/ScannerRecognition.md) explains how to compare an authorized capture, update one feature and verify Live and Photo scanning.

## Build and tests

Build 104 fixes completed custom-label queue cleanup and pins search in saved
lists. **Add to Inventory** adds already-owned scanned cards as local stock
with unknown cost, without a purchase or cash movement. The source list stays
intact and repeated adds cannot duplicate its existing rows. See the
[show-day checks](docs/ShowReadiness104.md).

Build 103 reduces [scanner workload](docs/DeviceHealthMonitoring.md) behind
card review and manual search, requests lower camera frame rates during those
states, and applies stronger throttling when iOS reports warmth. Existing
critical-heat camera protection stays enabled; sustained iPhone results are
pending. New diagnostics distinguish requested and reported camera rates.

Build 102 shows the saved last printed tag value in inventory rows and card
details, separately from market value. Preparing a different price keeps the
previous printed value visible until its replacement is confirmed printed.

Build 101 keeps the inventory lookup field in the fixed header, so name, set
and card-number searches stay reachable while scrolling. Clear the query to
restore the selected game’s stock; existing inventory sorting still applies.

Build 100 adds a [shared, remembered game filter](docs/InventoryByGame.md) to
Show Inventory and Price Tags. Inventory summaries and new label batches use
the selected game; All Games retains the existing default. Existing label
price order, prepared queues, inventory records and transaction selections
remain intact.

Build 99 resolves missing roll products such as `03032380` through the public
template API on first use, then caches validated geometry for offline reuse.
The existing bundled catalog stays unchanged and offline. Only the nonunique
product code is requested. See [roll detection](docs/RollDetection.md).

Build 98 improves [roll detection and its diagnostics](docs/RollDetection.md).
RFID reads prefer acknowledged writes and report explicit read/detection results;
matched rolls show their detected dimensions. Idle stock/readiness changes
coalesce a refresh, and valid unsolicited roll updates apply while idle.
Label artwork, saved preferences, inventory and print ordering are retained.

Build 97 adds a saved [label print order](docs/LabelPrintOrder.md): card name
(the existing preparation default), price ascending or price descending.
Preparation and review use the selected order; an explicit Sort Labels action
reorders only pending queue entries. Equal-price copies stay stable and blank
prices stay last in both price orders. Receipts, artwork, inventory and transfer
settings are preserved.

Build 96 smooths enlarged on-screen label previews and aligns dimension-driven
branded frame/divider strokes to the printer's native dot grid. The current
wordmark, 4× supersampling, paper dimensions, text and saved preferences
remain in place. Existing queue artwork and acknowledged transfer settings are
preserved. See the [label quality print check](docs/LabelPrintQuality.md).

Build 95 adds saved printer-transfer tuning in Settings → Diagnostics. Adjust
image frames per write, batch bytes and image pacing; defaults retain the
working build-94 profile (2 frames, 64 bytes, 10 ms per image frame). Settings
are captured per job and Bluetooth limits still cap each batch automatically.

Build 94 combines two adjacent image frames into one acknowledged write on the
verified D110-M v4 path, capped at 64 bytes and the negotiated payload limits.
Card order, artwork, native copies and printer-confirmed completion are preserved.
The next export records actual image writes and batches for comparison; hardware
speed and output checks remain pending.

Build 93 restores the working acknowledged printer transport and removes the
failed image-transport experiment from the app. Existing preview, progress,
unprinted-queue cleanup, label preferences and inventory behavior are retained.
The stage timings from build 85 remain available for future transfer comparisons.

Build 91 originally cleared an unprinted label queue when leaving its print
screen or sending the app to the background. Previews retain the queue; active,
printed and uncertain jobs retain their existing review handling. Label
preferences, inventory and financial records are unchanged. Build 157 supersedes this cleanup and keeps unsent batches.

Build 89 fixes initial inventory-label preparation: the preview and
Prepare button read the current selected drafts on the first navigation, without
requiring another layout-control tap. Layout, saved prices and print transport
settings are preserved.

Build 87 separates live sending progress from the printer-confirmed label count.
Upload activity updates from completed transfers while physical counts continue
to use saved printer receipts. Card order and the existing transfer sequence
are preserved. See the [diagnostic comparison](docs/PrinterStageTimings.md).

Build 86 renders inventory-label previews on their initial presentation and
whenever the selected draft changes, without requiring a style toggle. A
preview is displayed only while it matches the current draft.

Build 85 adds [printer stage timings and cache checks](docs/PrinterStageTimings.md):
preparation, encoding, Bluetooth acknowledgement and printer-response waits,
polling, exact model/command path and intervals between print attempts. Current
custom previews and fresh automatic RFID reads can be reused without changing
saved artwork, stock, settings or the print command pacing.

Build 84 keeps the [printing progress counts](docs/PrintProgressAndConnection.md)
live in the presented screen, starting with the requested batch total and
updating from each saved physical completion receipt.

Build 83 adds [printing progress and return to Price Tags](docs/PrintProgressAndConnection.md).
The progress screen waits for the final job confirmation, then returns to Price
Tags while retaining an idle foreground printer connection. Buffered mixed-label
jobs check available progress immediately after uploading each window.

Build 82 leaves the [price area blank for unavailable or $0 prices](docs/WriteInPriceTags.md)
while still printing the label, ready for a handwritten price. Known positive
prices and saved 2-for-$1 deals keep their usual artwork.

Build 81 gives [every selected inventory copy a tag](docs/AllInventoryCardTags.md),
including the saved 2-for-$1 category. Counts, previews, preparation and print
history include these cards without changing their prices.

Build 80 makes Select Individual Inventory a full-size action beside Print All
in Price Tags, retaining the existing card-selection flow.

Build 79 adds [offline RFID paper detection and generated label layouts](docs/OfflineLabelCatalog.md).
The bundled 13 KB catalog matches roll product codes to dimensions and media,
then fits the existing vector design to the available printable region. Saved
price-side and manual-paper preferences remain available; queued artwork stays
an immutable snapshot.

Build 78 adds an [estimated labels-remaining display](docs/EstimatedLabelCount.md)
from the printer's RFID counters. Reads happen on connection, after printing,
or through Refresh Roll. Unknown or stale counts never block printing.

Build 77 adds a remembered [Price Left / Price Right label option](docs/LabelPricePosition.md).
It swaps the price and PokéDen logo without mirroring their text, shares the
choice across inventory/custom/bulk labels, and preserves already queued art.

Build 76 adds [device health diagnostics and camera heat protection](docs/DeviceHealthMonitoring.md):
foreground-only health summaries, memory/thermal warnings, available iOS crash
and hang report counts, and reduced scanner work in Low Power Mode or elevated
heat. Serious heat uses reduced card scanning; critical heat pauses capture without changing saved inventory.

Build 75 adds [warm manual-search return and recent scan review](docs/WarmScannerReview.md):
Search Manually is available in Choose the Card, scan-origin catalog entry opens
the keyboard, and returning reuses the loaded camera/database. The expandable
scanner panel shows the list newest first with direct card editing, while a
compact top strip keeps scanner status beside the camera controls.

Build 74 simplifies [inventory label preparation](docs/DirectInventoryLabels.md):
selected price, copies, paper and preview, followed by Prepare Labels. Printing
no longer offers suggested-price actions or requires cost/profit warning
approval. Price edits remain optional and printing remains explicit.

Build 73 adds [buffered continuous label printing](docs/BufferedLabelPrinting.md).
D110-M batches send the next labels before waiting for each physical copy, and
identical consecutive labels use the printer's native copy count. Verified
acknowledged transfers stay in place. Completed copies remain durable; buffered
copies are checked explicitly after interruption. Physical timing needs testing.

Build 72 restores [reliable printer transfers and explicit selected-card
reprints](docs/PrintTransferRecovery.md). Every packet uses the negotiated write
type, including acknowledged raster writes on the verified D110-M. Manually
selected cards can prepare replacement labels even after a prior completed job;
Price Changed retains its automatic skip rule. Physical printing needs a rerun.

Build 71 adds [branded PokéDen price tags](docs/BrandedPriceTags.md): the wordmark,
divider, rounded border and a large whole-dollar price, plus standalone
2-for-$1 bulk-bin tags. This is the default for newly prepared inventory labels;
Card Details remains selectable. The 30 × 15 mm paper option joins existing
sizes, using the supported printer's 12 mm printable strip.

Build 70 removes duplicate card codes from printed label titles, adds direct
approval/preparation from Label Details with optional full review, and puts
Clear Print Queue in the price-tag toolbars. See [label approval and queue
controls](docs/LabelApprovalAndQueueControls.md). Existing saved rasters keep
their original artwork; clear and prepare them again to apply title cleanup.

Build 69 adds [continuous D110-M print batches](docs/ContinuousLabelPrinting.md),
automatic foreground search/reconnection when opening Price Tags and a shared,
remembered physical label size. Each copy still requires a saved physical
completion receipt, and reconnecting never resumes printing. Native execution
and physical batch timing remain to be checked on the phone.

Build 24 adds a [persistent show cash budget](docs/ShowBudget.md): record purchases, sales and cash trades, reinvest 65% of gross receipts, and reserve 35% for yourself. Fees reduce buying funds separately. Open Show Budget from Lists or Scan, or record cash linked to a list from its review screen.

Build 25 adds [automatic Beta IP access](docs/AutomaticBetaIP.md). With a saved Direct connection and matching website sign-in, the app updates this phone’s recorded address while preserving the other allowed addresses (build 33). Checks run only while the app is active and stop when you leave it.

Build 26 adds [compact Card Details](docs/CompactCardDetails.md): artwork, human-readable card identity, prominent per-card market value, quick condition buttons, printing/language menus and quantity. Technical identity fields and the card-level provider picker are removed. Find Correct Card searches the saved catalog, while manual price adjustment and offer overrides are collapsed. Explicit Save/Cancel and the provider selected in Settings are preserved. Chart enhancements are deferred.

Build 27 adds [one standard pricing source](docs/StandardMarketPricing.md): all market quotes use Open API. Provider selectors and the scanner’s first-use website-price sign-in prompt are removed. Existing provider preferences are ignored, while historical saved prices, source metadata and offers remain intact. Account sign-in and Beta API access stay separate; daily caching is unchanged.

Build 29 adds [Card Show inventory import](docs/CardShowInventory.md). Lists → **Card Show Inventory** connects the existing TCGTracking account and imports its exact Card Show location into one saved list. Explicit refresh updates source rows and quantities without duplication; failed/partial refreshes keep the previous copy. Card details, quantities and last imported values stay available offline. An editable duplicate supports local scanning and corrections; the imported list mirrors the website.

Build 30 applies the PokéDen Collectibles logo as the app icon and [streamlines list review](docs/StreamlinedListReview.md). CSV export and offer percentages live in the top-right options menu; outcome buttons join the offer tile, live custom cash and save-estimate controls are removed, and card rows include thumbnails. Research links open TCGplayer listings/history, and show budgets support optional show dates.

Build 31 adds precise [inventory import rejection diagnostics](docs/CardShowInventory.md), separating response validation from authentication and persistence guards without changing saved data or accepting partial imports.

Build 32 adds a dedicated **Show** tab, applies scheduled budgets only on their local show dates, and [records calculated outcome cash automatically](docs/AutomaticOutcomeBudget.md). Open Existing List always returns to the Lists root. Lists now supports multi-select deletion with one confirmation; swipe deletion remains. Public pricing retains its daily set cache.

Build 33 corrects [automatic Beta IP management](docs/AutomaticBetaIP.md): keep all other addresses, replace only this iPhone’s recorded previous IP, and add its current IP when needed. Per-account history stays in device-only Keychain across relaunches; a first run without history only adds the current address. A full allowlist stops with a clear message rather than evicting another entry. [Inventory imports](docs/CardShowInventory.md) decode JSON numeric prices directly as decimals; unusable optional prices become unavailable without blocking valid cards, while identity, quantity and pagination checks stay strict. A [Postman measurement collection](docs/PricingCacheMeasurement.md) measures a sample or full category’s metadata and daily SKU download sizes before planning a larger pricing cache.

Build-33 local checks passed 151 JavaScript tests, 24 pricing-measurement Postman script tests, grammar parsing of 133 Swift files, app/native/UI target membership and all 47 pinned scanner assets. New native inventory/IP cases are registered but have not run locally; Xcode compilation, native tests, live Postman measurements and physical-iPhone import/IP behavior remain unverified for this build.

Build 34 repairs [Opportunities metadata handling](docs/MarketData.md): a structurally unsupported HTTP-200 index no longer blocks an independently validated exact-set lookup. Test Market Activity uses the same complete index validator as lookups, and fixed schema stage/reason/shape diagnostics identify failures without response contents. Daily cache times, HTTP versus data ETags, authentication and rate limits remain enforced. Swift grammar, target/resource membership and asset checks passed after implementation. Seventeen new native regression cases are registered; Xcode/native and iPhone verification remain pending for this build.

Build 35 adds [local show inventory and stock-aware transactions](docs/ShowInventoryTransactions.md). **Show** contains Inventory, Budget, Record Transaction and History. Sell multiple cards/quantities, buy a scanned list using its Cash Offer, or trade with editable Trade Offer values and explicit even-trade concessions. All trade cash received returns to buying funds; sales keep the show’s 65/35 default split. Stock, cash and immutable receipts commit together; Undo restores the original effects with dependent-transaction protection. Delete Show removes its menu entry while retaining stock and receipt history. Build 44 supersedes the original one-time seed: explicit website imports now reconcile available quantities while retaining cost and receipt history. Financial v1/v2 migration is preserved; no TCGTracking transaction synchronization or scanner engine change is included.

Build-35 local verification passed 151 JavaScript and 27 Python tests, grammar parsing of 141 Swift files, all app/native/UI target assignments and 47 pinned scanner assets. Twenty-five new native cases and two transaction UI cases are registered in existing CI jobs; Xcode/native execution and physical-iPhone transaction/migration verification remain pending.

Build 36 streamlines [transaction checkout](docs/ShowInventoryTransactions.md#checkout-corrections-in-build-36): Record Transaction stays at the top, inventory selection is searchable with thumbnails and quantity controls, and selected outgoing cards automatically use whole-dollar market prices. Adjusted sale totals allocate the same market percentage across selected cards with exact cent rounding, visible in checkout and receipts. Review/Edit Selected List returns to the current deal with saved changes; negotiated totals remain for review. Search keyboard Done now dismisses the keyboard. Local grammar parsing of 143 Swift files, app/native/UI target membership and all 47 scanner assets passed. Six native and two UI regressions are added; Xcode/native/UI execution and physical-iPhone verification remain pending.

Build 37 isolates sale cash entry in a small editor with local text/focus, Done and Cancel. Typing no longer changes the checkout's summary layout or triggers inventory/price-allocation work for each keystroke. Preview validation uses an inventory index and a single calculation per render; collapsed allocation details do not sort rows. Fixed-phase timing breadcrumbs support the next device check without recording amounts or credentials. The build-36 log shows keyboard/layout warnings but does not establish the exact hang cause. Swift grammar parsing of 143 files, target/resource membership, 47 scanner assets and whitespace checks passed. Two UI regression cases are added; Xcode/native/UI execution and iPhone verification remain pending.

Build 38 [simplifies long lists and primary actions](docs/SimpleListNavigation.md): transaction types use visible buttons; lists open on Cards with an adjacent Offer section and fixed Record/Scan actions; working inventory pins its quantity and Record button with Source in the toolbar. Incoming/receipt card rows start collapsed, money comes first, Undo stays fixed, and budget Create/Save/Record actions use navigation toolbars. Offer draft inputs survive section changes; export and percentages remain in the three-dot menu. Financial calculations, persisted stock/order, source import behavior and the isolated cash editor are retained. Swift grammar, target/resource membership, 47 scanner assets and whitespace checks passed; Xcode/native/UI execution and iPhone layout checks remain pending.

Build 40 adds **Quick Sell** from an inventory card and [cost and profit tracking](docs/CostProfitTrackingPlan.md). New purchases retain actual allocated acquisition costs, trades carry original costs forward, and sales record fees and profit without charging acquisition cash again. **Sales & Profit** separates known profit from missing costs. Existing stock starts at Cost unknown, with audited edits for remaining lot costs; Undo restores exact costs, stock and original budget effects. A $7 purchase sold for $10 earns $3 profit before fees while the $10 sale still splits $6.50 buying / $3.50 saved. Financial v1-v3 migrate to v4 while retaining cash, stock and receipt history. Portable and native validation status is recorded in the linked document; physical-iPhone acceptance remains pending.

Build 41 removes the experimental label-printing feature, its setup/inventory actions, protocol and rendering code, permissions and printer-only tests. Local verification passed grammar parsing of 147 Swift files, all target/resource assignments, 47 scanner assets, no remaining printer references and portrait/foreground metadata. Build 40's macOS rerun passed 681 native tests and the Release iPhone build; build 41's Xcode rerun and physical-iPhone checks remain separate.

Build 42 adds [inventory label printing](docs/InventoryLabelPrinting.md): individual or searchable batch selection, Price only/Card details templates, editable local asking prices, copy controls and actual raster previews. A saved queue tracks each physical label, blocks automatic retry of uncertain output and works offline. Settings provides an explicit NIIMBOT D110 Bluetooth connection; printing is foreground-only and independent of stock/financial records. Physical iPhone/D110 compatibility and output remain pending acceptance.

Build 43 applies the [final sticker rules](docs/TagPricingRules.md): 2 for $1 below $0.75, $1 through $0.99, whole-dollar floor below $100 and $5 floor at $100+. Pricing review uses asymmetric approval-based thresholds, competitiveness flags, actual-cost profit floors, bounded offers and bundle checks. Approval history survives queue cleanup, manual prices stay intact, unchanged stickers avoid reprints, and approved stickers become checkout suggestions. Unknown cost/profit remains a review item. Existing inventory/financial snapshots and printer transport are preserved.

Open `CardShowScanner.xcodeproj` in Xcode 16+, select **CardShowScanner**, and Run. Set personal signing using the local configuration instructions below. Use a physical iPhone for live camera verification.

For the final personal-use installation, select **CardShowScanner Personal**: Run uses Release without attaching a debugger, with the same bundle ID and your ignored signing configuration. [Final phone test and weekly Personal Team refresh](docs/PersonalIPhone.md) explains how to keep the app/data installed; free signing normally expires after seven days.

```sh
node --experimental-vm-modules --test Tests/JavaScript/*.cjs
python3 -m unittest discover -s scripts -p 'test_*.py'
python3 scripts/check_xcode_sources.py
python3 scripts/check_scanner_runtime.py
```

**Passed in this Linux workspace:** 142 JavaScript tests (42 bridge, 20 border/flow/transport, 23 database-cache, 5 automatic-update adapter, 13 public-pricing request, 13 website sign-in form, 23 Beta IP allowlist, 2 real bundled OpenCV/engine smoke tests and 1 quick-scan diagnostic test); 27 Python helper tests (2 signing, 11 native-failure annotation, 7 simulator crash reporting, 7 native-result summary); Swift grammar parsing; app/test source and bundled-resource membership; 47-asset hash/dependency verification. Bridge tests include the four-second card-presence timeout, same-art next-card rearming, brief tracking loss, empty-camera behavior, same-attempt suppression, popup/confirmation races and resume without camera reacquisition. The real-engine tests initialize each WASM build in an isolated Node process, hash and match synthetic input, and reject an empty frame. They do not exercise an iPhone camera or establish real-card recognition accuracy.

Build 25 adds 36 native IP-access cases. Its [initial CI run](https://github.com/wgreelish-png/scanner/actions/runs/41113528001) compiled Release and passed the budget UI persistence case; 481 native cases ran with two IP validation failures (Apple URL trailing-slash normalization and Darwin accepting leading-zero IPv4 octets). Both checks have been corrected; their native rerun and live iPhone IP updates remain pending. The earlier [build 24 CI](https://github.com/wgreelish-png/scanner/actions/runs/41074050090) passed 445 native tests and the Release iPhone build, while its simulator UI jobs timed out. That is not a full UI pass.

**Native validation:** [macOS CI at `e33c3bd`](https://github.com/wgreelish-png/scanner/actions/runs/40581364071) passed all 188 native cases, all three simulator UI tests and the unsigned Personal-scheme Release iPhone build. The UI tests cover recording/changing/clearing list outcomes across six relaunches, unmarked lists, swipe deletion across relaunch and explicitly selecting Mock, editing condition/printing before confirmation, saving, reopening the one-card inventory and reaching its CSV export/share controls. Native cases cover copy/undo with failure rollback and double taps, exact quotes/SKUs, frozen draft identity, same-art and tentative next-card handoff, queued release during startup, catalog search, stale replies, separate persisted rows, session/offer preservation, listener lifecycle, permissions, Keychain and migrations. The simulator-only workaround for the [iOS 18.4/18.5 Swift WebKit Cryptex defect](https://github.com/WebKit/WebKit/pull/46146) is working. Xcode is unavailable locally on Linux. Choose an installed iPhone simulator ID from `xcrun simctl list devices available` on a Mac:

```sh
xcodebuild test -project CardShowScanner.xcodeproj -scheme CardShowScanner \
  -destination 'platform=iOS Simulator,id=YOUR_SIMULATOR_UDID'
```

Keep normal simulator signing enabled for Keychain tests. CI generates temporary simulator-only application/keychain entitlements and ad-hoc signs its test host without an Apple account; the Release iPhone compile remains unsigned. Personal signing configuration is unchanged.

Before relying on this app, complete [the physical-iPhone acceptance checks](docs/ScanConfirmationWorkflow.md). **Bundling/caching is not verified offline support.** The October 23 build-4 phone log confirms worker/camera startup, 426 cached shards with zero downloaded bytes, HTTP 200 pricing and a priced card saved. Repeated pricing, exact condition changes, offline relaunch, native remembered sign-in and single-tap return still require device checks. Keep existing data installed to test migration; export valuable lists before development upgrades.

Build 7 fixes condition-price refreshes in Edit Card, reuses exact catalog condition quotes in both review screens, populates Type / printing dropdowns and repairs the list-delete confirmation target. See [the changes and short phone check](docs/ConditionPricingFixes.md). Recognition code and camera settings are unchanged.

Build 8 repairs local-server startup recovery and adds sampled border/lighting diagnostics plus **Mark Scan Issue** actions. Recognition thresholds, matching, camera settings and confirmation behavior are unchanged. See [the later phone test and logging guide](docs/StartupRecoveryDiagnostics.md).

Build 10 adds the manual catalog search above and includes the swipe-delete repair: normal and full swipes keep their gestures, confirmation uses a stable list ID, and failed deletion restores the live relationships for retry. See [swipe deletion validation](docs/SwipeListDeletion.md). No upstream recognition-engine refresh or top-loader detection change is included.

Build 11 makes condition and per-match printing menus visible directly on scan confirmation. The existing batch detail response populates printing choices for every frozen match, including alternatives whose downloaded metadata initially lists only Normal. After four seconds of an observed card without a settled result, the scanner offers **Search Manually** or **Keep Scanning**. Search opens the existing catalog for the same list and stops camera capture until you close it. Keep Scanning resumes without reopening the camera or repeatedly prompting for that attempt. A Search Manually button is also available when no border can be detected. See [the short phone check](docs/ScanConfirmationWorkflow.md#build-11-phone-check). Recognition thresholds and camera settings are unchanged.

Build 12 adds **Steady Card Border**, a 650ms geometry retry after a real accepted match, requiring fresh validation before green returns. It repairs next-card handoff, pins Condition above confirmation and moves printing menus above artwork. **Export CSV to Files** and **Share CSV** are visible at the top of list review. Settings → About shows the installed build; install build 12 over the existing app to receive these changes. See [implementation limits and phone acceptance](docs/SteadyCardBorder.md).

Build 13 adds **Undo Last Add** and **Add Another Copy** directly to the scanner. Copies preserve the confirmed printing, condition and exact quote as separate quantity-one rows. Undo reopens a recognized card's frozen matches for correction; undoing a copy stays camera-ready. Verified card removal now resets stale same-art state automatically, and different tentative cards use the ordinary settling rule after a save. There is no required Scan Next button. See [quick actions and the phone check](docs/ScannerQuickActions.md).

Build 14 adds a saved **List outcome**. **Record Transaction** offers Purchase, Trade + Purchase and Trade, then shows the selected operation on the button. **Nothing Happened** records a separate explicit outcome; leaving the list unmarked keeps **No status**. Outcomes and dates survive app relaunch and appear in saved-list rows. List options → Clear List Outcome resets the label. Existing lists upgrade to schema V3 without an inferred transaction. See [outcomes, migration and the phone check](docs/ListOutcomes.md).

Build 15 adds **Automatic Database Updates** in Settings → Scanner, enabled by default. The active Home screen checks the selected game's saved database at most once every seven days, stages only changed files and publishes a complete saved pack for the next scan. Settings → Refresh Database Now bypasses the weekly schedule, including when automatic updates are off. Opening the scanner cancels optional maintenance. First downloads and manual updates remain available; recognition code still ships with tested app updates. See [automatic updates and the phone check](docs/AutomaticDatabaseUpdates.md).

Historical build 16 (superseded by build 27) added **Price source** in Settings, scanner Options and card review/editing: keep **Existing TCGTracking** or select **Open API** for public condition-level SKU quotes. The existing source remains the default; failed lookups never switch sources automatically. Exact condition, printing and language matching preserves zero versus missing prices. Saved rows and offers change only through explicit saves. See [source switching, freshness and the iPhone check](docs/SelectablePricing.md).

Build 21 adds **Market Details & Sales Activity** in Edit Card and scan confirmation. Public details show the exact SKU's market/low/high/listing context; optional live OppsV2 data supplies reported sold averages/quantities, comparable listings and provider trends independently of experimental graded Research. An exact product-ID lookup can recover a missing catalog set mapping, and bounded disk caching supports previously downloaded OpenAPI prices offline. The existing pricing selector/default, scanner recognition, inventory values and saved offers are preserved. Settings → **TCGTracking API Connection** tests market activity and graded Research separately. See [Market Details, API access, cache behavior and acceptance checks](docs/MarketData.md) and the [Postman collections](postman/README.md).

## Review, offers and diagnostics

Saved lists retain search, sorting, edits, conditions, quantities, renaming, duplication and native CSV sharing. Offer review retains independent cash/trade/maximum rates, per-card overrides and immutable saved estimates. Scanning does not record a purchase. CSV remains app-defined; TCGTracking import compatibility is unverified.

Offer review leads with **My Card Price** and a prominent **Customer Pays You**, **You Pay Customer**, **Even Trade** or **Unused Trade Credit** result. Choose Cash Only, Trade + Cash or Trade Credit Only. Adjusting **Custom cash offer** updates the selected whole-list cash value and its unused-trade payout immediately; clearing it restores calculated cash. Transaction Math shows configured and applied cash/trade percentages. It recalculates from already-scanned values without fetching prices. Saved estimates preserve their original inputs, cash basis and results in optional JSON without a schema migration. See [trade calculations, examples and allocation assumptions](docs/TradeTransactions.md).

Offer controls have explicit independent tap targets; scanner/saved-estimate routes are registered outside lazy List rows. Reviews opened from the camera return to that same scanner on Continue Scanning. The scanner alone may reuse native camera authorization for its exact active local main frame and video-only capture; other origins, subframes and audio are denied. First-time native requests are coalesced, and denied/revoked access requires the user's Settings change. Pricing and sign-in pages remain unable to capture media.

Settings → Diagnostics can clear/export `CardShowScanner-diagnostics.jsonl`. Logs record startup stages, pricing outcomes, save errors and recognition lifecycle without card/list contents, credentials, raw payloads or images. Upload the exported file with the failed step when reporting device behavior. Unconfirmed review is held in memory across navigation/backgrounding within the current screen; it is not persisted across force-quit.

When running a Debug build on a connected iPhone, these same filtered events also appear live in Xcode's debug console. Press **Shift–Command–Y**, select console output, and filter for **`[CardShowScanner]`**. Keep **Settings → Diagnostics → Record diagnostics** enabled, reproduce the issue, and copy the relevant lines directly. macOS Console can also display them with the connected iPhone selected and the **Diagnostics** category. Release builds retain the file export without the console mirror.

For network debugging, enable **iPhone Settings → Apps → Safari → Advanced → Web Inspector** and **Mac Safari → Settings → Advanced → Show features for web developers**. Mac Safari's **Develop → iPhone** menu can inspect the website running in iPhone Safari. Debug builds also expose the app's recognition and public pricing web views under **CardShowScanner**; inspect the pricing page's **Network → detail.php** entry to compare its actual status, Origin, Referer and response with the working Safari request. Share neither Cookie nor Authorization values. Release builds do not enable app web inspection.

The user's permission for TCGTracking integration remains established. This uses observed module and catalog interfaces, not a claimed stable official API. Asset provenance/adaptations/hashes are recorded in the bundled manifest. Source comments are preserved. See [workflow and device checks](docs/ScanConfirmationWorkflow.md) and [release gates](docs/ReleaseReadiness.md).

## Keep personal signing settings out of Git

The project inherits `Config/Signing.xcconfig`, which optionally includes **`Config/Signing.local.xcconfig`**. The local file is ignored by Git. Set your team there once, rather than selecting a team again in Xcode's project editor. Structural project changes still belong in `project.pbxproj`; do not ignore that file or use skip-worktree/assume-unchanged.

For an existing checkout with local signing edits, **close Xcode** and run these commands from the repository folder. They save the old project and stash its tracked edits before pulling. Do not use them while Git reports an unresolved merge/rebase; resolve that operation first.

```sh
signing_backup=$(mktemp -t CardShowScanner-signing)
cp CardShowScanner.xcodeproj/project.pbxproj "$signing_backup"
git stash push -m "Preserve local Xcode project settings" -- CardShowScanner.xcodeproj/project.pbxproj
git pull origin main
python3 scripts/configure_signing.py --from-project "$signing_backup"
```

Reopen `CardShowScanner.xcodeproj` and build. The backup and any stash remain available for review. Do not reapply the old project wholesale; doing so can remove new source references again. If the backup contains multiple team IDs, the helper asks for an explicit team instead:

```sh
python3 scripts/configure_signing.py --team YOUR_10_CHARACTER_TEAM_ID
```

For a new checkout, use the explicit-team command. The helper is idempotent for the same team and refuses to overwrite a differing local configuration. Edit the local xcconfig directly when switching teams. No Apple account passwords, certificates or provisioning profiles are stored in it. You still need the Apple account available in Xcode and normal device provisioning; this does not change Personal Team expiration limits.

## Graded Research and PSA slabs — build 136

Open **Settings → API connection** to save your credentials and run **Test Graded Research**. In **Research**, search or scan a card, open **Graded**, and select the exact printing, language, grader and grade. Alternatively, choose **Research a PSA Slab** to start with a certification number. [Graded Research](docs/ResearchAndPSA.md) supports the ten games in the December Beta index through Direct TCGTracking and the updated optional server.

The headline shows TCGTracking’s **Research market value** when available, then a labeled **Guide estimate**. A missing value stays unavailable. Browsing grades leaves raw inventory prices, price tags and saved offers unchanged.

Settings → API connection offers **Direct TCGTracking** or **My Server**. Direct mode saves your user-entered shipper ID/API key in device-only Keychain and requests the fixed Beta API from the phone. Build 25 adds [automatic IP access](docs/AutomaticBetaIP.md): while the app is active, the matching signed-in website session replaces only this phone’s recorded previous IP and retains other devices/servers (build 33). It stops when you leave the app. The optional HTTPS [Research server](server/research/README.md) keeps upstream keys on a server with a stable IP and uses a separate device token. The Research API does not resolve PSA certificates; automatic metadata still needs an authorized server adapter, which can remain available while Research uses direct mode. Otherwise use manual catalog/grade selection. Live IP-update/network-switch behavior, direct access, server deployment and physical PSA-label acceptance remain unverified; see the feature guides for checks and limitations.

## Latest diagnostics and public pricing

Earlier phone logs show HTTP 401 price failures after the pricing view was ready. The supplied HAR establishes the successful POST URL, candidate payload and response, but its omitted cookies do not establish anonymous access. Subsequent user-provided headers show the same first-party `detail.php` request returning 401 and later 200. The user reports an in-app price without signing in, and different private-browser behavior on iPhone and Chrome. A universal login requirement is not established; the app now provides an explicit connection/sign-in step at the user's request.

Pricing uses the actual Quick Scan document context through WebKit, with a bundled request function. The visible connection browser and hidden pricing page share the active inventory profile’s persistent website store. Switching profiles invalidates the old pricing page. Returning from sign-in invalidates the old pricing document, pending startup and old response generations; the next request prepares a fresh document with the current website session. The app does not fabricate browser headers or use remote recognition. Capture is denied and redundant remote OpenCV loads are blocked in the pricing page. Requests use the real candidate batch, a four-second timeout and a two-MB response limit. Native sign-in passes user-entered details as structured JavaScript arguments to the visible website's guarded form helper. Remembered credentials use `WhenUnlockedThisDeviceOnly` Keychain storage with synchronization disabled. Credentials, cookies and form values never enter diagnostics or fixtures.

`Tests/Fixtures/quickscan-detail.json` contains only the public response, without HAR request headers, cookies or tokens, and belongs to the native test target only. Tests cover selecting Nidoran instead of the first guess, exact condition/printing/SKU quotes and missing `market_price` fields despite other price fields being present. A passing fixture/request test is not a verified successful live iPhone price lookup.

## Build 2: native storage, portrait and negotiated offers

The fresh device log confirms WebKit cache writes failed after an 8.3 MB download and the previous pricing view still received 401. Build 2 uses an authenticated loopback API to store opaque database records in the app’s dedicated Application Support directory; filenames are hashes, writes are atomic, limits are bounded and reconstructable files are excluded from backups. This changes downloaded recognition data only, never saved lists or SwiftData stores. Initial migration/download may still be needed once; subsequent complete-cache reopens should report `cache_backend=native`, `source=cache`, `downloaded_bytes=0`. Disk-full/cache errors remain visible; clearing cache reports failures instead of claiming success.

The app is portrait-only. List review includes **Custom cash offer**, a whole-list USD amount independent of market prices, rates and per-card overrides. Blank uses calculated cash, zero is valid, and **Save Offer Estimate** preserves the selected amount. Old saved estimates decode without it. The selected cash total and difference from calculated cash are displayed; no SwiftData schema change was made.

Pricing uses ordinary public Quick Scan initialization and sends actual candidate refs together. Diagnostic errors classify the server's rejection into a fixed set of reasons without logging raw responses, tokens or card contents. Build 2 phone logs show HTTP 401 classified as authentication required; that server message alone does not prove a login requirement.

Build 3 reports revision `native-cache-alias-inspection`. It accepts valid cached records through equivalent iOS directory paths and reports native inventory counts. Build-2 logs showed writes followed by another download; the later build-4 phone log confirms native-cache reuse with zero downloaded bytes. Debug builds expose both web views to Safari Web Inspector. The successful priced scan establishes one working flow; repeated and offline acceptance remains required.

Build 4 reports revision `pricing-connection-save-retry`. It adds the website connection step and exact-quote retry described above. Main-window navigation stays on the HTTPS TCGTracking website; external identity-provider redirects are not implemented and require device review if the site's login uses them. Failed scan saves explicitly remove only their new card rows and restore session counters, keeping the frozen selection, saved offers and unrelated pending edits. An invalid replacement game is rejected before finishing the current session. Native regressions check that failure leaves no card row and a retry adds exactly one.

Build 44 fixes [website-authoritative inventory refresh](docs/AuthoritativeInventoryRefresh.md): complete imports replace available working quantities, preserving costs, receipts, tag approvals and cash. Durable snapshot markers prevent duplicate application after interrupted saves; stale responses cannot overwrite intervening activity. The supplied log contains 74 rows / 80 physical cards, versus the stale 86-card working stock.

Build 45 keeps [main navigation visible through card details, Market and API settings](docs/AppNavigation.md). Cards open within their tab’s navigation stack, tab changes retain unsaved drafts and interrupted pricing resumes for the selected condition. Save/Cancel behavior is preserved; no financial or scanner-engine changes are included.

Build 46 fixes the diagnostic’s Market Activity metadata rejection by raising the bounded category capacity from 32 to 256 while retaining schema, identity and size checks. Safe observed/allowed counts are logged for future limit failures. See [Market Activity index capacity](docs/MarketData.md#market-activity-index-capacity--build-46).

Build 47 improves [UI reliability](docs/UIReliability.md): show date checks use foreground-only minute schedules, toolbar tests avoid invalid accessibility scrolling, card rows have stable interaction IDs, and UI jobs prepare a fresh compatible iPhone simulator. Existing save/Undo assertions and CI timeout limits are retained.
