# Card Show inventory

**Show → Inventory → Inventory Settings → View Scan List** opens an unfinished count. **Save & Close**
keeps the scanned cards in that list. **Continue Scanning** appends to it.
**Add to Inventory** transfers the pending copies to local stock. In a **Clear
and Rescan** count, **Finish Rescan** replaces local stock with the counted cards.

Under **Show → Inventory → Inventory Settings → Scan Lists and Rescan**, open a finished list to review it or scan more
cards for the same source. The camera preview separates previously added cards
from the ones waiting to be added. Swipe left on a pending row to delete that
row and its quantity.

With **Read printed price tags** enabled in Source, the scan preview shows the
holder sticker and the card's market price. After finishing, a sticker within
$1.00 of the scanned market value counts as that copy's last printed tag. For a
$5.00 market value, a $4 or $6 sticker stays on the card. A $3 sticker on another
copy puts just that copy in **Price Tags → Print Price Changed**. An unreadable
sticker or missing market price appears under **Check Tags**.

In Photo Scan, compare the top two matches by set, collector number and printing,
then tap the card you want to add. The camera starts preparing for your next
photo as the review closes. Use **Retake Photo** when there is no match.

Finishing a show inventory scan opens its sticker summary. **Keep existing tag**,
**Needs replacement** and **Check manually** count physical copies at the time
you finished. The replacement preview uses current stock and print history.
Reopen the summary under **Show → Price Tags → Finished Scans**. Continuing a
source creates a summary for the copies added in that session.

If **Record Transaction** is unavailable on show day, use **Choose Show** to
select or set up a show, or **Review Show Dates** to update the selected show.
Returning to Inventory keeps your filters and selected quantities.

**Settings → Diagnostics → Export Diagnostic Log** includes daily scan, sticker
and transaction counts for recorded periods in the last seven calendar days.
These totals remain available after the detailed camera events rotate out.
**Clear Log** clears the diagnostic history used for these totals.

## Print tags for one list

In **Show → Inventory → Inventory Settings**, choose a list under **Added from** and open **Print Tags for This Source**. You can also choose the source directly in **Show → Price Tags**.

- **Print Missing Tags** prepares copies with no known printed or detected
  sticker. Check the physical card when a sticker could not be read.
- **Print Price Changed** includes new prices and replacements for the selected
  source. Tap **Choose Cards in This Batch** to narrow a missing or changed
  batch further. **Select Individual Inventory** lets you pick cards and copy
  counts directly, including reprints. Review the total before printing.

If List A and List B both added the same card, choosing List A includes only
its available copies. Continuing List A adds its new copies to that source.
A full replacement rescan includes the surviving stock that it counted.

For a saved scan you haven’t added to show inventory, open it in **Lists** and
choose **Print Price Tags**. Select the cards and copies you want to label.
You can keep the list off the show floor and add it to inventory later.

## Export to TCGTracking

Open **Show → Inventory → Inventory Settings → Export for TCGTracking** to export committed show
stock across all games. Each row groups available copies of one exact TCGplayer
SKU. Finish any open scan first if its pending cards belong in the export.

- For a populated website location, tap **Refresh Website Counts** and
  choose **Additions only**. The refresh reads website quantities and keeps
  your local inventory intact. Five available copies here and three on the
  website produce a row with quantity two. If the website has five or more,
  the file skips that SKU. Offline, you can compare with the last saved import.
- For an empty destination, use **All available stock**. This file contains the
  full quantity of each SKU. Adding it to a location that already has those
  copies would count them twice.

Review the copy count and resolve any missing SKUs. Tap **Look Up Missing
SKUs** or enter the exact SKU for the card's printing, condition and language.
SKU corrections apply to this export. Save the CSV to Files or share it.
In TCGTracking's **Bulk Import**, upload the file, select
the same website location and **Add**, then verify the matched SKUs, destination and total
before confirming. Import each file once. After an upload, tap **Refresh
Website Counts** before preparing another additions file. The CSV carries
quantities and variants. Your listing prices stay under your control on
TCGTracking.

## Website inventory import

Choose your account locations in **Settings → Website inventory locations**. Each selected website ID has its own inventory. In **Show → Inventory**, choose a location and tap **Actions → From TCGTracking** to review a Merge or Replace. **Source from List** adds newly eligible copies of a saved list to the selected inventory. **Add New Cards** offers manual entry and scanning. **Clear Inventory** removes all local copies in the selected inventory after confirmation.


Build 64 adds [inline transaction selection and Merge/Replace imports](InventorySelectionAndImportModes.md).
Merge keeps unmatched local acquisitions and reconciles later matching website
copies; Replace explicitly makes all available stock match TCGTracking. Origins
remain visible and acquisition/financial history stays recorded.

Build 44 makes explicit website imports [replace available working quantities](AuthoritativeInventoryRefresh.md), preserving cost/transaction history and providing a retryable handoff. Primary stock remains in **Show → Inventory** with [local sales, trades, purchases and Undo](ShowInventoryTransactions.md). Website quantities are authoritative on refresh; local transactions are not uploaded. The downloaded source and financial acquisition lots remain separate records.

Build 29 adds **Lists → Card Show Inventory**. Import connects to the existing TCGTracking website sign-in, finds the active location named exactly **Card Show** and saves a dedicated list on this iPhone. **Card Show Need To Price** is a different location and is never included by a partial name match. The location ID is discovered from the account rather than hardcoded.

1. Open Card Show Inventory and tap **Import Inventory**.
2. If sign-in is required, choose **Sign In to TCGTracking**, complete the existing account flow and return to inventory. Returning retries the import.
3. Open **Saved Inventory** to browse card details and research; use the top-right **•••** menu for CSV export. The imported rows retain the website's quantities, including multiple copies in one source row.
4. Use **Refresh Inventory** to update the saved copy, or **Make an Editable Copy** to create an ordinary list for scanning, editing and the existing session/offer workflow.

Opening the importer or saved list makes no inventory request. Card data, quantities and last imported prices remain available after closing/reopening the app and with poor reception. Artwork that is not cached and new market/research lookups can need internet. The update label shows the last successful import time and does not claim that old data is current.

## Refresh behavior

Refresh is a one-way read from TCGTracking. Source card fields and quantities are read-only in the imported list; editable copies are independent. CSV export, research, list outcomes and explicit budget receipts remain available. Public price research still uses the standard Open API. The imported `market_price` is the inventory response's last saved value, labeled as imported; it is not relabeled as a fresh Open API quote or replaced with a listing/custom asking price.

Market price is optional. Missing, null, blank or unusable quotes keep the card and quantity with **Price unavailable**; they never become zero and never fall back to `my_price` or `low_price`. A valid zero remains zero. Numeric JSON quotes decode directly as decimals, including supported small values written in scientific notation, rather than relying on an `NSNumber`'s decimal text rendering. Existing bounded decimal price strings remain supported.

All pages are fetched and validated before any saved row changes. Refresh matches each row by the website's stable `inventory_id`, preserves local row/list UUIDs and updates returned fields/quantities. Different inventory IDs remain different rows even for identical cards. Existing row order is retained and new source rows append; **Import Order** describes this order rather than implying an original physical scan sequence. A source row missing from a complete successful snapshot is removed locally. An empty complete snapshot clears source rows.

The entire update, including its timestamp and location link, commits in one SwiftData save. Partial pages, duplicates, changing totals, another location/account, invalid required fields, connectivity/authentication errors and save failures retain the previous saved copy. Overlapping taps cannot start duplicate imports; canceled/late replies cannot overwrite a newer refresh. An unrelated unsaved draft prevents import rather than being rolled back.

Swipe **Remove Saved Copy** on the pinned entry to remove the local list. It stays removed until an explicit import. No website inventory is changed. An existing ordinary list named Card Show is never adopted or overwritten. Refresh remains linked to the originally imported location; sign into the original account or remove the local copy before importing a different account's location.

## Endpoints and storage

| Purpose | Read-only request |
| --- | --- |
| Find the exact location | `GET https://tcgtracking.com/dash/controllers/ajax/inventory-locations.php?action=list` |
| Read each location page | `GET https://tcgtracking.com/dash/controllers/ajax/inventory-stock.php?action=list&location_ids={id}&page={page}&limit=500&sort=live_desc` |

These are the website/session endpoints verified from the provided inventory capture, separate from Beta and Seller Connect. The native client copies scoped, unexpired WebKit cookies into an ephemeral HTTP session. It permits only fixed-host HTTPS GET requests, rejects redirects, limits response/page/row sizes and cancels when the importer is left or the app becomes inactive. It does not poll or refresh in the background. Only card fields needed by the app are decoded; source notes, costs, account settings and raw responses are not saved or logged. Initial support is the verified catalog stock format, up to 10,000 rows; custom inventory or changed response contracts fail without replacing the cache.

Schema V4 adds nullable source metadata to lists and an optional source inventory ID to rows. Released V1/V2/V3 schemas remain frozen, with lightweight migration through V4. Existing lists, legacy quantities, scan order, outcomes, sessions, offers and personal signing configuration are retained. No separate sidecar file can recreate a deleted import or link a partial save.

## Verification and phone acceptance

Tests are written for full pagination, wrong accounts/locations, exact numeric and string prices, scientific numeric prices, missing/invalid versus zero prices, malformed optional quotes on mixed pages, duplicates, cancellation, single-flight refresh, stable row identity, quantity changes, removals, failed-save retry, offline reopening, editable copies and V3 migration. They run only after all implementation is complete. Synthetic fixtures do not prove live website access.

On the iPhone:

1. Keep the existing installation/data. Import the Card Show location and compare the current website row count and total quantity; the provided historical sample contained 92 rows and 99 cards.
2. Refresh twice and verify one list, unchanged row identities and no extra copies. Change a quantity or move a card on the website, refresh, and verify the phone follows that location.
3. Enable Airplane Mode, close/reopen the app and browse saved cards, prices/quantities and export CSV. A failed refresh must keep the previous contents and timestamp.
4. Test an expired sign-in, a canceled refresh, leaving the page and locking/resuming the phone. Check the new diagnostics for safe phase/count/status events; no account cookies or raw inventory are logged.
5. Make an editable copy and test its normal scanning/offers. Remove only the imported saved copy, reopen Lists and confirm it stays removed until Import. Existing scan lists and their offers must remain unchanged.

For the original inventory implementation, local checks passed all 142 JavaScript tests, 27 Python helper tests, grammar parsing of 122 Swift files, target membership for 70 app/43 native-test/9 UI-test files, all 47 pinned scanner assets/dependency closure and shell/whitespace checks. The 36 original native cases and one UI fixture case are registered in the existing CI jobs; no new simulator job was added. These results predate the build-33 price change. Native migration, HTTP cookie/session compatibility, the unsigned Release build and physical-iPhone behavior still require macOS/device validation; Linux checks cannot establish these results.

Build 31 added precise import diagnostics after the build-30 phone log showed successful HTTP 200 location/stock requests followed by an unclassified failure. Rejection logs identify fixed validation stages/field codes, page/row positions and counts, plus a separate unsaved-context/save-error classification. No response bodies, field values, account cookies or credentials are logged.

The build-32 phone log identifies `market_price_invalid` on page 1 at zero-based record 14. The subsequently supplied response contains an ordinary numeric quote at that position, so an invalid source-price format has not been established. Build 33 decodes numeric quotes directly into `Decimal` and makes an unusable optional quote unavailable without rejecting a complete snapshot. Page diagnostics add only priced, unpriced and invalid-price record counts; source values are excluded. Synthetic regressions cover literal numeric `6.77`, `8.28`, `8.6`, higher precision, scientific notation and mixed pages with an unusable quote at index 14. The private response is not stored in the repository.

After all build-33 implementation completed, local checks passed 151 JavaScript tests, 24 pricing-measurement Postman script tests, grammar parsing of 133 Swift files, app/native/UI target membership and all 47 pinned scanner assets. The new native inventory tests are registered but have not run in this Linux environment. Native decimal precision, Xcode compilation and successful import on the iPhone still require macOS/device validation. Retry Import on build 33 and compare the 80 source rows with the saved list; subsequent refreshes must retain row identities without duplicates.
