# Build 155 open findings

Baseline `6d9cb49` · [Project context](PROJECT_CONTEXT.md) · [Proposed changes](ROADMAP.md)

The following findings came from Build 155. Build 156 passes the game from a missed single photo to PSA research. Verify other entry points separately. For the Build 156 scanner checklist, see [TestFlight notes](docs/TestFlightNotes.md) and [hosted validation](docs/HostedNSP.md#validation).

## Test failures

- [Native and UI run 52425852709](https://github.com/wgreelish-png/scanner/actions/runs/52425852709) reported one native failure in 405 tests. [The reopened scan test](Tests/ShowInventoryReconciliationTests.swift#L2234) threw `invalidInventory`. A likely cause is a Toploaders draft started without its location in the test. The scanner can default to Unassigned. The [app passes the draft location](CardShowScanner/ScannerView.swift#L1454) and [the store rejects mismatches](CardShowScanner/ShowBudgetStore.swift#L529). Reproduce with an explicit location on every start and verify four copies move stock from 21 to 25. Preserve the mismatch guard.
- UI annotations on the same run flagged website folder switching, finishing new and resumed scans, returning from manual search and confirming replacement.
- [Label queue UI run 52429597906](https://github.com/wgreelish-png/scanner/actions/runs/52429597906) flagged the [post-restart inventory selector](UITests/BetaSetupUITests.swift#L140) for Binder and Unassigned, a missing numeric print-order control and an app termination failure during queued print-order testing.

Both UI runs included restarts or timeouts. Inspect the failing step and simulator hierarchy before diagnosing a product defect. These failures alone do not establish customer data loss.

## Source review

These are code paths identified during workflow review. Physical reproduction remains open.

| Priority | Scenario | Current precaution |
| --- | --- | --- |
| High | [Saved-list tag search](CardShowScanner/SavedListPriceTagsView.swift#L102) hides rows but keeps them selected. Select Results adds to a selection that can already contain the whole list. | Clear Selection, search, select results and read the total before printing. |
| High | In [Record Transaction](CardShowScanner/ShowTransactionViews.swift#L266), changing **Sell from** can clear cards while retaining negotiated cash. | Start a mixed sale from All Inventory. Verify the selected locations and cash together. |
| High | A [paused count](CardShowScanner/ShowInventoryScanDraft.swift#L202) can reopen after changes to the same location. The [stale-stock check](CardShowScanner/ShowInventoryScanDraft.swift#L346) can then block review or completion. | Finish the count before moving, selling or adding other stock there. |
| Medium | [Leaving the queue or backgrounding](CardShowScanner/LabelPrintingViews.swift#L2014) can discard a batch consisting entirely of [pending or failed labels](CardShowScanner/LabelPrintQueue.swift#L985). Queued list printing can return to an editor with printed copies still selected. | Check the physical strip and Print Order before resending. Preserve uncertain output for review. |
| Medium | [Skipping setup](CardShowScanner/InventoryProfiles.swift#L247) on a fresh profile can hide the [standalone inventory shortcut](CardShowScanner/AppNavigation.swift#L143). The final setup screen can say “Ready to scan” before downloading a game. | Reopen setup, choose Use Standalone and complete the first scan download online. |
| Medium | [Settings → Send Feedback](CardShowScanner/SettingsView.swift#L110) opens the manual TestFlight or share form. | For direct delivery, use the bug icon and check Settings → My Feedback. |
| Medium | [Research](CardShowScanner/ResearchHubView.swift#L6) shares Scan’s game preference. [PSA lookup](CardShowScanner/PSAResearchFlow.swift#L6) initializes to Pokémon. | Verify the game before the next scan and slab lookup. |

## Device checks still needed

Use a practice profile. Test first launch and offline reopening, camera focus and full-screen return after manual search, and resuming an interrupted scan. Run A, B, A through a physical printer and compare the strip with Print Order. Check the logo, price and roll size. Interrupt a batch and reconcile actual output before retrying. Use a synthetic feedback note to verify delivery and duplicate prevention on a configured build.
