# Open findings through Build 158

Earlier baseline `6d9cb49` · [Project context](PROJECT_CONTEXT.md) · [Proposed changes](ROADMAP.md)

The following findings came from Build 155. Build 156 passes the game from a missed single photo to PSA research. Verify other entry points separately. For the Build 156 scanner checklist, see [TestFlight notes](docs/TestFlightNotes.md) and [hosted validation](docs/HostedNSP.md#validation).

## Checkout changes awaiting verification

Build 158 removes the separate per-location checkout that cleared the cart on an inventory change. Use the [checkout test](docs/ShowInventoryTransactions.md#check-on-an-iphone) to verify filtering, manual amounts, Undo and restored quantities on a practice profile.

## Price-tag changes awaiting device verification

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
| High | A [paused count](CardShowScanner/ShowInventoryScanDraft.swift#L202) can reopen after changes to the same location. The [stale-stock check](CardShowScanner/ShowInventoryScanDraft.swift#L346) can then block review or completion. | Finish the count before moving, selling or adding other stock there. |
| Medium | [Skipping setup](CardShowScanner/InventoryProfiles.swift#L247) on a fresh profile can hide the [standalone inventory shortcut](CardShowScanner/AppNavigation.swift#L143). The final setup screen can say “Ready to scan” before downloading a game. | Reopen setup, choose Use Standalone and complete the first scan download online. |
| Medium | [Settings → Send Feedback](CardShowScanner/SettingsView.swift#L110) opens the manual TestFlight or share form. | For direct delivery, use the bug icon and check Settings → My Feedback. |
| Medium | [Research](CardShowScanner/ResearchHubView.swift#L6) shares Scan’s game preference. [PSA lookup](CardShowScanner/PSAResearchFlow.swift#L6) initializes to Pokémon. | Verify the game before the next scan and slab lookup. |

## Device checks still needed

Use a practice profile. Test first launch and offline reopening, camera focus and full-screen return after manual search, and resuming an interrupted scan. Run A, B, A through a physical printer and compare the strip with Print Order. Check the logo, price and roll size. Interrupt a batch and reconcile actual output before retrying. Use a synthetic feedback note to verify delivery and duplicate prevention on a configured build.
