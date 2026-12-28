# Post-Show Count

Open **Show → Post-Show Count**. The checklist button in **Show → Inventory** opens the same screen with the selected location. There is no need to clear saved inventory first.

## Rescan with the camera

1. Choose one location, such as **Toploaders**, **Binder** or **Unassigned**. The number in inventory includes every game and source there, after recorded sales, trades and moves.
2. Choose a starting game and whether to read printed price tags. Tap **Start Scanning**. The app keeps your current inventory until you confirm.
3. If you finished earlier and found more cards, scan just the extra copies. For a complete recount, scan every remaining copy in this location across all games. You can switch games in the scanner menu or use **Search** for a missed match.
4. Tap **Finish** at the bottom left of the scanner to see the current quantity, this scan and both possible totals. **Continue Scanning** returns to this count. **Export Comparison CSV** saves the differences for a replacement.
5. Choose how to save and confirm the location and total. Neither option records a sale, changes receipts or touches other locations.

**Counting a binder** — In **Binder** or a location such as **Card Show - Binder**, tap **Use Photo Scan for Binder Pages** in Live Scan or choose **… → Photo Scan**. Frame one page and tap **Scan Binder Page**. Check each detected pocket and confirm or skip it. Count any missing pockets with **Take Photo**. Only confirmed copies enter the count. You can leave **Read printed price tags** on. The page stays on-device and skips sticker checks, and individual photos still read tags.

| Finish option | With 100 in stock and 5 scanned |
| --- | --- |
| **Add to Inventory** | 105 copies. Keeps all existing stock and adds every copy in this scan, including matches. Use this only for extra physical copies. |
| **Replace Inventory** | 5 copies. Sets this location to exactly the scanned cards. Unscanned copies across all games are removed. Check the missing games warning first. |

**Save and Close** keeps a partial count. Return to **Post-Show Count** and use **Resume Count** or **Review Count**. **Start Over** asks before discarding the unfinished count. If you have an unfinished addition, finish adding those cards or discard that draft first. If the saved stock changes during a count, start a fresh count for that location.

An empty count cannot erase stock. If a location is completely empty, confirm the location and quantity under **Show → Inventory → Inventory Settings → Clear Inventory**.

### Matching and conditions

The camera and manual search look for remaining copies of the same game, product, printing and language. They use saved conditions, without trying to grade wear from the photo.

- If all remaining copies have the same condition, review the preselected condition and tap the match. Change it first if necessary.
- If you have both Near Mint and Lightly Played copies, tap the match and choose which one you are holding. When only one condition remains, the next scan will use it automatically. **Other Condition** lets you record a correction.
- When no matching copies remain, the scanner uses your usual default. An override changes only the current copy. The duplicate button deliberately repeats the previous copy including its condition.
- A saved count resumes with the copies already counted deducted. Undo, deletion and changes to a row’s quantity update the remaining choices.

When you replace inventory, a confirmed match can retain the original inventory entry, acquisition cost and approved price. An unchanged lot can also keep its confirmed sticker history if you skip tag checking. New tag readings take priority. A different condition, a conflicting SKU or a change in quantity can require fresh review.

When you choose **Add to Inventory** after a post-show scan, check the suggested conditions for the extra copies. Existing cards keep their own conditions, costs and tag history. Ordinary scans outside Post-Show Count still start with your preferred condition.

### TCGTracking

The count works without an account. For a linked location, choose **Export for TCGTracking** in the finished scan summary to prepare a website CSV from the same stock. After a replacement the default is **All available stock**. After an addition it is **Additions only** when a website baseline is available. Check the website counts before importing. Review the destination, SKUs and quantities. Import a full inventory only into an empty destination to avoid duplicating copies. No automatic website update occurs.

An unfinished website count from an older build remains available under **Post-Show Count → … → Resume TCGTracking Comparison**. It uses the original downloaded website snapshot and keeps its own CSV. New counts use local stock.

## Manual checklist for missed transactions

If you need to record missed sales or moves, use **Post-Show Count → … → Manual Checklist** before applying a fresh count. Choose **All Inventory** or one location. The checklist works offline with all games and sources on the current profile.

Choose an order that matches how you packed. **Scan / Added Order** follows the original local inventory entries within each location. Imports and cards retained by a later rescan keep their original positions. A grouped card appears at its first position. Other choices include name, game, set and collector number, and market price.

- Swipe right for **Still Have** if all expected copies are there.
- Swipe left for **Don’t Have** if none are there.
- Swipe up to **Skip**. Use **Check Skipped Cards** to circle back.
- For duplicates, tap **Set Remaining Copies** and enter how many you still have. If four were expected and you found three, enter three.
- Use **Undo** to reverse a recent decision. Switch to **Checklist** to search and edit individual counts. Closing or leaving the app saves your count and decisions. Choose **Resume Check** to continue.

The original condition, language and printing stay on each card. Copies with the same confirmed SKU and variant are counted together within a location. Unverified lots stay separate. If a group spans acquisitions, shortages come from the oldest lots first. An optional image can be unavailable offline. You can still check the saved details and price.

### Resolve shortages

Open **Review**. Use **Export Missing Cards CSV** before confirming changes if you want a copy of the shortages. The CSV is a review report. It excludes skipped and unchecked cards.

Choose a decision on a card or use **Set All Missing**, then adjust exceptions.

| Decision | Effect when confirmed |
| --- | --- |
| Keep for Review | Leave stock and money unchanged and return to the card later. This is the default. |
| Mark as Sold | Deduct only the missing copies. Choose the show and enter the total actually received for all marked cards. One sale receipt records that amount at the time of the correction. |
| Remove from Inventory | Remove the missing copies without recording any money. |
| Move to another location | Transfer the missing copies to the selected local inventory with their cost and source. |

An ended show can receive a missed sale through this screen. Normal checkout still respects show dates. Avoid recording proceeds again if you already entered the money separately. Enter the amount again if you leave Review or change the sold selection. To record separate sales, confirm one group at a time and leave the other shortages for review.

Tap **Apply Changes** and check the final totals before confirming. The app saves all selected stock changes and the sale together. Skipped, unchecked and unresolved cards remain in a follow-up check. If all copies are accounted for, **Finish Check** closes it without changing stock. **Discard Check** only discards pending work.

If you sell, move, rescan or otherwise change stock during a break, resume to refresh the count. Counts carry forward only when the same lots, copies and stock versions are still available. Re-enable an excluded location to resume its saved check.
