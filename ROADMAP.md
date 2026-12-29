# Proposed workflow improvements

Outstanding items from the Build 155 review have no committed release date. Build 157 added [price-tag search protection and batch recovery](docs/LabelPrintOrder.md). Build 158 added [mixed-location checkout](docs/ShowInventoryTransactions.md). See [open findings](KNOWN_ISSUES.md) for reproduction details and [project context](PROJECT_CONTEXT.md) for current behavior.

Build 159 added [paused-count validation, recovery export and saved binder pages](docs/InventoryCheck.md). Build 160 makes inventory and list scanning available after any setup path and separates Research’s game choice from Scan. Build 161 separates **Finish List**, **Add Cards** and **Review Count** on the camera. The physical checks remain open.

## Simplify everyday actions

1. **Setup and scanning.** Show actual game download readiness during setup.
2. **Lists and inventory.** Open a newly created list directly. Give empty lists and stock views obvious scan and manual-add actions. Separate filtering existing rows from searching the catalog. Keep printing and stock actions on Cards, with deal actions on Offer.
3. **Show and picking.** Make first-show creation explicit and let a seller start with zero cash. Confirm before discarding an edited pick plan. Explain when selecting all matches changes quantities.
4. **Research and feedback.** Carry the selected research game into PSA lookup. Route Settings and the bug icon to one composer, with manual sharing available. Dismissing either task should preserve the seller’s scan or sale.

## How to check a change

Use the [workflow scopes](.github/workflows/ios.yml) that match the change. Examples include `ui` with `label_queue` for printing, `ui` with `inventory_browse` for stock selection and `testflight` for onboarding. Check the selected cases before assuming they exercise a new scenario. Add focused regression coverage where a path is missing. Record simulator and [physical device checks](KNOWN_ISSUES.md#device-checks-still-needed) separately.
