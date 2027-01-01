# PokeDen Collectibles • Build 166 • TestFlight submission text

Copy each section separately after checking the uploaded build.

## Beta app description

PokeDen Collectibles helps trading card sellers prepare for shows. Scan cards, confirm their printing and condition, check market prices, organize stock by location and prepare price tags. Use Standalone to manage inventory on your iPhone without an account. Connect your own TCGTracking account for website imports and pick lists. Download a game to recognize cards offline. Fresh standard prices require internet access.

## What to test

Use a practice profile. Choose **Scan into Inventory** with **Read printed price tags** on. Check that the rear camera opens. Switch to Front and back to Rear. Scan a tagged card and confirm the count. Retry Rear and verify the card appears once. If the camera fails, note the message and use **Add camera details** in the bug report if available.

In **Settings → Price Tag Designer → New Template**, choose **Seller and condition**. Enter a short name or code, change the logo, and save. Reopen the template and set it as your profile default. Preview two copies of the same card with the same price but different conditions. Check the code, logo, price and NM or LP on each tag. If you have a printer, compare the printed strip with the preview.

Open **Show → Ready for Show**. Check the saved game in Airplane Mode, then reconnect and tap **Market pricing**. Confirm inventory and saved scans match your profile. A printer is optional.

Tap a card in the preview or tap **Focus**. Check that you can take a photo even when the hint says **Hold steady**. If the camera stalls, wait for one automatic retry. To report it, tap the bug icon in Scan and choose **Add camera details** if available. Review before sending.

On an iPhone mini if possible, start a scan and confirm the rear camera opens. Tap **Front** below the header. Retake a photo, open and close **Search**, then switch to Live Scan. Check that the front camera stays active. Tap **Rear** twice, waiting for the preview each time. Check focus and the card count. Start a fresh scan after using Front and verify it opens on Rear. Try both buttons in Research too.

Choose Photo Scan, Lightly Played and Binder on **Scan**. Tap **Scan into Inventory**, confirm one card and tap **Save & Close**. Resume from Scan, add another copy and check **Add 2 Cards**. Expand the drawer and edit the quantity. Verify the button updates before adding the cards to stock. Then try **Scan into List**. **Finish List** should open that list immediately. In **Post-Show Count**, tap **Review Count** and check both totals before choosing Add or Replace.

For binder pages, open **Show → Post-Show Count → Binder**. Try **Add Missed Card** in the middle of a page. Cancel once, then add the card. Confirm the rest out of order. Open **Pages**, tap cards to check them and verify your marks after reopening. In **Review Differences**, mark a missing copy **Still Owned**, save and reopen. Check both totals, then confirm one action. Verify stock and cash separately.

For checkout, use a practice show. In **Show → Record Transaction**, select a Binder card, enter a sale amount and add a Toploaders card using **Edit Cart**. Verify both locations, both copies and your original amount. Record the sale once. Tap **Undo**, review the copies and money, then confirm. Check both locations and the show balance. Try a purchase and a trade with cash. Check the payment direction before recording.

For price tags, open **Show → Price Tags → Lists**. Choose a practice list containing A, B, A. Search for B. Confirm that the app warns about the two hidden copies. Tap **Select Only Results**, preview one label and tap **Save Batch**. Switch apps and reopen **Resume Saved Batch**. With a connected printer, verify the strip against **Print Order**, then tap **Done**. Try **Missing Tags** again and verify that B is excluded. Repeat with a stock list or a finished count and confirm the location and source.

For binder scanning, try a practice page with two identical cards. Tap the last pocket first. Cancel a search, save a correction and skip another pocket. Verify the remaining copies and their order in the saved list, **Scan Order** and the physical label strip. Compare a stamped card to its ordinary version and check the selected product and printing. Try a missed single photo and open **Look Up PSA Slab**, then return to the camera. Cloud testing is optional. Use a non-sensitive photo and check the upload notice first.

## Additional regression checks

1. Choose **Use Standalone**, select your game and finish setup. Try **Scan into Inventory** on Wi-Fi. Confirm one card and tap **Add 1 Card** to add it to inventory. Reopen the app and check **Show → Inventory**. Confirm the card is in Unassigned. Add a local location in Inventory Settings and check that **Destination** on Scan offers it after relaunch.
2. Optionally open **Settings → Review Scanner Setup → Connect TCGTracking**. Sign into your own TCGTracking account. In **Show → Inventory → Inventory Settings**, choose **Manage Website Locations**. Preview a small import using **From TCGTracking**. Check the location and quantities before confirming. Avoid clearing live stock.
3. Choose **Scan into List** and download a game database. In **Photo Scan**, check that **Take Photo** and **Finish List** are legible in both light and dark mode. Confirm that **Finish List** is on the left and **Search** on the right. Add a card and check that the camera returns full-screen and refocuses. Try a duplicate and a different condition. Finish the list and check the saved cards.
4. If you have hosted access, open a Hybrid preview and close it. Confirm the original match remains. New Scan Plus stores matched images. Only approve uploads of card photos you are comfortable sharing.
5. If you have a supported printer, scan three cards in the order A, B, A. Try **Add & Prepare Price Tags** from the saved list. Check the logo and order on the strip against **Print Order** and mark one sticker applied. Tap **Done**, then reopen **Price Tags → Last Print Order** to check your progress.
6. In a practice location, save one Near Mint and one Lightly Played copy of the same printing. Open **Show → Post-Show Count → Start Scanning**. Count the Lightly Played copy, save and close. Verify stock is unchanged. Use **Review Count** to check the missing copy, then continue scanning and check that the next match starts at Near Mint.
7. For practice stock only, finish the two-card recount with **Replace Inventory**. Return to **Post-Show Count**, scan one additional copy and check that the review offers 3 total for **Add to Inventory** and 1 for **Replace Inventory**. Cancel once, then confirm **Add to Inventory**. Reopen the app and verify all three copies, the other locations and the original conditions.
8. In **Show → Post-Show Count**, select **Binder** and leave **Read printed price tags** on. Tap **Start Scanning**, choose **Photo Scan** and tap **Scan Binder Page**. Confirm one pocket, skip another and take a single photo of a tagged card. Save, resume and tap **Review Count**. Check that only the single photo has a tag reading and both save options show the right totals. Discard the practice scan if you are using real inventory.
9. Scan White Flare Mienfoo 052/086. Select **Poké Ball**, check the Holofoil printing and tap the card. Verify one Poké Ball copy in the list. Try **Search** with “Mienfoo pokeball” and check that Mienfoo 133/086 stays separate.
10. Tap the small bug icon on the scanner or match screen. Add a note, cancel and confirm that you can keep editing. Discard it and verify the same scan and card count. Try **Save** for a local copy or, if this build has **Send**, submit a harmless practice report. Check **My Feedback** for the status. Try sending offline. Restore the connection and retry the same report. Check that it receives just one issue number. Attach screenshots or recent diagnostics only after checking for private information.
11. For a detailed TestFlight report, use **Settings → Send Feedback**. Explain what happened and how to reproduce it. Preview your report and copy the summary into TestFlight. Leave out credentials, private inventory details and customer information.

## Beta App Review notes

Choose **Use Standalone**, select a game and tap **Continue → Go to Scan**. No login is required for local inventory. In **Scan**, select a game and **Scan into List**. Allow the game pack to download and grant camera access. Frame a trading card for that game. Select the correct match and finish the list. A supported NIIMBOT Bluetooth printer is only needed for physical label printing.

To add local inventory, choose **Add to Inventory** on a finished list and confirm the quantities. For optional website inventory, open **Settings → TCGTracking sign-in**. Complete the website login and confirm the account when returning. Choose **Show → Inventory → Inventory Settings → Manage Website Locations**, select a sample location, then **From TCGTracking** to preview stock. The app keeps a local working copy.

Standard market prices use the public Open API. Market activity and Graded Research use separate eligible access. Hosted photo scanning is optional. On-Device is the default. The user previews and confirms each upload. New Scan Plus reports that it stores matched images.

## Private checklist for the operator

Supply a working sample inventory account using Apple’s private review fields. Include exact sample location and game names, an example card image and directions for every enabled gated feature. Arrange authorized test access before submission. Keep personal keys, live orders and customer data out of the demo. Include a monitored feedback address, review contact, and any required privacy and support links. The sample scanner is available only in Debug and cannot be used in TestFlight.
