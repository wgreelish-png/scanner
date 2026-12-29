# Proposed workflow improvements

These are review recommendations for the build after 155. They describe intended outcomes, with no committed release date. See [open findings](KNOWN_ISSUES.md) for reproduction details and [project context](PROJECT_CONTEXT.md) for current behavior.

## Protect stock, cash and labels first

| Change | Acceptance example |
| --- | --- |
| Show hidden selected copies and add **Select Only Results** when printing a list. | For A, B, A, searching for B and selecting only results prints one sticker. An empty search result cannot silently print three. Explicitly selecting the whole list still prints A, B, A. |
| Reuse mixed-location checkout or confirm before removing cart items. | Start with a Binder card, enter cash and add a Toploaders card. The final review clearly accounts for both cards and the agreed cash. Undo restores the correct copies and amounts. |
| Validate paused counts before reopening the camera. Keep the final stock check and offer a way to inspect or export the saved rows. | Pause a Binder recount, move a Binder card and resume. Explain the conflict before scanning more. An unrelated change in another location leaves the count usable. |
| Preserve an unsent batch across app switches. Make discard explicit and return to the same list after either printing path. | Switch apps and return without losing the draft. After a disconnect, distinguish confirmed, uncertain and pending copies. Never send uncertain output automatically. |

## Simplify everyday actions

1. **Setup and scanning.** Keep the local shortcut available when setup is skipped. Show actual game download readiness. Label the last action by outcome, for example **Finish List**, **Add 3 Cards** or **Review Count**.
2. **Lists and inventory.** Open a newly created list directly. Give empty lists and stock views obvious scan and manual-add actions. Separate filtering existing rows from searching the catalog. Keep printing and stock actions on Cards, with deal actions on Offer.
3. **Show and picking.** Make first-show creation explicit and let a seller start with zero cash. Confirm before discarding an edited pick plan. Explain when selecting all matches changes quantities.
4. **Research and feedback.** Keep research game changes local to research and carry them into PSA lookup. Route Settings and the bug icon to one composer, with manual sharing available. Dismissing either task should preserve the seller’s scan or sale.

## How to check a change

Use the [workflow scopes](.github/workflows/ios.yml) that match the change. Examples include `ui` with `label_queue` for printing, `ui` with `inventory_browse` for stock selection and `testflight` for onboarding. Check the selected cases before assuming they exercise a new scenario. Add focused regression coverage where a path is missing. Record simulator and [physical device checks](KNOWN_ISSUES.md#device-checks-still-needed) separately.
