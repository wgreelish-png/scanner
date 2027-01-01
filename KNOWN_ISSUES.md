# Open findings through Build 166

Earlier baseline `6d9cb49` · [Project context](PROJECT_CONTEXT.md) · [Proposed changes](ROADMAP.md)

The following findings came from Build 155. Build 156 passes the game from a missed single photo to PSA research. Verify other entry points separately. For the Build 156 scanner checklist, see [TestFlight notes](docs/TestFlightNotes.md) and [hosted validation](docs/HostedNSP.md#validation).

## List market prices on a device

Verify Build 164 against a large personal library. Compare the same printing, condition and language across a row, Research and Card Details. Check foreground refresh, airplane mode and relaunch after several different sets have loaded. Confirm quantities and sort order, then check that later quotes leave a recorded purchase and prepared labels unchanged.

## Ready for Show on a device

In Build 163, confirm that a saved game opens offline and compare it with a game missing files. The checklist checks the local manifest and file sizes. It cannot verify every byte or actual recognition. Test camera permission changes in Settings, a disconnected printer and the optional public sample price check. Confirm current profile stock and saved scan counts after switching profiles.

## Camera controls on iPhone

Build 166 adds a rear lens retry for unsupported capture settings and separates camera startup failures from preview errors. Physical verification on iOS 26.2 is still open. Use [Scan into Inventory with tag checking](docs/ScanConfirmationWorkflow.md#camera-controls) first. Compare with tag checking off and a new list. Verify the lens, the pending card count and the tag reading before and after a retry.

Check the new sharpness hint with small print, foil glare and a binder page. Confirm the shutter stays available and the focus button fits alongside Rear and Front on a mini. WebKit may omit focus control or the detected direction. Confirm an interruption never resumes behind a match or manual search. Review **Add camera details** in a draft report without sending it.

A tester reported that the scanner opened the front camera on an iPhone mini. Build 162 adds a camera switch and requests the selected side explicitly. Physical verification is pending. Cover one lens at a time to confirm the preview follows **Rear → Front → Rear** in Scan and Research. Repeat after a photo retake and manual search. Simulator previews can verify controls but cannot establish which lens iOS opens.

Use the [camera checklist](docs/ScanConfirmationWorkflow.md#camera-controls) with Live Scan and Photo Scan. On the smallest phone available, check the bottom row, a long location name, large text and price-tag visibility. Confirm that editing copies changes the Add button and that Finish List opens the intended saved list. Test the drawer both open and closed. Check the camera returns full screen after manual search and after reviewing a count.

## Scan home checks

Use a practice profile and follow the [Scan home steps](docs/ScanConfirmationWorkflow.md#scan-home). Check a skipped setup, two seller profiles and local and linked locations with matching names. Reopen a saved addition and a post-show count after relaunch. Verify that changing the new scan settings leaves the saved location and count review intact. Older and interrupted drafts may show only their location and type until reopened.

## Post-show count and binder checks

Build 159 checks paused counts before opening the camera. Check [recovery and binder pages](docs/InventoryCheck.md) on a practice profile. Confirm that moving stock in another location does not block this count. Move a counted lot in this location, reopen the count and export the saved rows. Verify page positions with glare, a skipped center, an identical pair and a partial last row. Older scans have no pocket coordinates. Check sticker reads on individual photos and the physical label order after a manual insertion.

The [Build 157 native label run](https://github.com/wgreelish-png/scanner/actions/runs/52577593366) also flagged the old completed-job success event in `LabelPrintRunOutcomeTests`. The focused count suite does not exercise that printer lifecycle test.

## Checkout changes awaiting verification

Build 158 removes the separate per-location checkout that cleared the cart on an inventory change. Use the [checkout test](docs/ShowInventoryTransactions.md#check-on-an-iphone) to verify filtering, manual amounts, Undo and restored quantities on a practice profile.

## Price-tag changes awaiting device verification

The [Build 165 UI run](https://github.com/wgreelish-png/scanner/actions/runs/52811557705/job/163474364334) failed to find the logo starter, print order and quantity controls. The hidden-selection test also exceeded its time allowance and read only the warning icon. Build 166 updates the controls and separates long tests. Run the label preview suite before marking those paths verified. Print a pair of equal-priced NM and LP copies with the same seller code on a D110 and compare with Preview.

Build 157 blocks hidden selections and preserves prepared batches when leaving the app. Check direct and queued returns, partial output and confirmed prices using the [label checklist](docs/LabelPrintOrder.md#check-on-an-iphone). The reopened scan test now supplies the draft location on each start. Its original failure remains below until a native run verifies the fix.

## Test failures

- [Native and UI run 52425852709](https://github.com/wgreelish-png/scanner/actions/runs/52425852709) reported one native failure in 405 tests. [The reopened scan test](Tests/ShowInventoryReconciliationTests.swift#L2234) threw `invalidInventory`. A likely cause is a Toploaders draft started without its location in the test. The scanner can default to Unassigned. The [app passes the draft location](CardShowScanner/ScannerView.swift#L1454) and [the store rejects mismatches](CardShowScanner/ShowBudgetStore.swift#L529). Reproduce with an explicit location on every start and verify four copies move stock from 21 to 25. Preserve the mismatch guard.
- UI annotations on the same run flagged website folder switching, finishing new and resumed scans, returning from manual search and confirming replacement.
- [Label queue UI run 52429597906](https://github.com/wgreelish-png/scanner/actions/runs/52429597906) flagged the [post-restart inventory selector](UITests/BetaSetupUITests.swift#L140) for Binder and Unassigned, a missing numeric print-order control and an app termination failure during queued print-order testing.

Both UI runs included restarts or timeouts. Inspect the failing step and simulator hierarchy before diagnosing a product defect. These failures alone do not establish customer data loss.

## Source review

These are code paths identified during workflow review. Physical reproduction remains open.

| Priority | Scenario | Current precaution |
| --- | --- | --- |
| Medium | The final setup screen can say “Ready to scan” before downloading a game. | Complete the first scan download online. |
| Medium | [Settings → Send Feedback](CardShowScanner/SettingsView.swift#L110) opens the manual TestFlight or share form. | For direct delivery, use the bug icon and check Settings → My Feedback. |
| Medium | [PSA lookup](CardShowScanner/PSAResearchFlow.swift#L6) initializes to Pokémon. | Verify the game before a slab lookup. |

## Device checks still needed

Use a practice profile. Test first launch and offline reopening, camera focus and full-screen return after manual search, and resuming an interrupted scan. Run A, B, A through a physical printer and compare the strip with Print Order. Check the logo, price and roll size. Interrupt a batch and reconcile actual output before retrying. Use a synthetic feedback note to verify delivery and duplicate prevention on a configured build.
