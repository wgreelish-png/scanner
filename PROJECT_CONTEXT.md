# PokeDen Collectibles

PokeDen helps trading card sellers prepare stock, apply price labels, run a table and count what remains. The iPhone app targets iOS 17 or later. Its Xcode project, scheme and source folder still use **CardShowScanner**. This guide describes version 1.0, build 161.

[Changes](CHANGELOG.md) · [Open issues](KNOWN_ISSUES.md) · [Proposed work](ROADMAP.md) · [Integrations](INTEGRATIONS.md) · [Branch and validation workflow](AGENTS.md)

## Seller workflows

The five tabs are Lists, Scan, Show, Research and Settings. The app opens on Scan after setup. Prefer one clear path per task, keep common actions within reach of the camera or list, and put imports and advanced controls behind Inventory Settings.

| Goal | Current route and effect |
| --- | --- |
| First scan | Choose **Use Standalone**, pick a game and tap **Continue → Go to Scan**. Start on Wi-Fi to download the game. **Settings → Review Scanner Setup** reopens setup. |
| Make a list | **Scan → Scan into List**. Set condition and destination for upcoming copies. Confirm each match or use Search. The first confirmation saves the list. **Finish List** opens that list in one tap. **Scan** inside the list appends to it. |
| Review a page | **Photo Scan → Scan Binder Page**. Tap an outline or number, verify the edition, then add or skip that copy. **Search Manually** corrects one result. **Add Missed Card** inserts at a chosen position and returns to the current result. **Binder Pages** reopens the numbered grid from lists and finished scans. Checkmarks are private to the seller on this device. **Scan Order** follows the numbered positions. |
| Print without adding stock | **Show → Price Tags → Lists** or **Cards → Print Price Tags** on a personal list. Search and use **Select Only Results**. Hidden selected copies block sending and saving. |
| Print stock or count labels | Choose a location, source and game or start with a specific list or finished count. Review **Missing Tags** or **Changed Prices Only**, adjust copies and check the preview. **Save Batch** keeps a resumable queue. **Print** opens [Print Order](docs/LabelPrintOrder.md) after confirmation. |
| Add owned cards | **Add to Inventory** honors each saved destination. **Add & Prepare Price Tags** commits stock first and prepares only newly added copies. Cancelling labels leaves stock intact. |
| Scan straight into stock | **Scan → Destination → Scan into Inventory** works after any setup path. New profiles start in Unassigned. Tap **Add 1 Card** or the displayed copy count to commit only pending additions locally. |
| Resume a scan | **Scan → Resume Scanning** opens the active list or a paused inventory addition or post-show count. Expand the section for more locations. The app checks the saved draft ID, mode and location on open. A changed stock baseline sends a count to inspection and export. |
| Sell across locations | **Show → Record Transaction → Sale → Select Inventory Cards**, or **Inventory → Select → Transaction**. Filter by location, then **Review Cart**. Verify quantities and cash before **Record Sale**. |
| Trade or buy | Choose **Trade** or **Purchase**, select the incoming scanned list and check destinations. Saved scan destinations take priority over the fallback location. **Review & Offer** can start a deal from the list. Only recording changes local stock and funds. |
| Review or reverse a deal | The [checkout](docs/ShowInventoryTransactions.md) returns to its starting screen with the saved receipt and **Undo**. For older deals use **Show → Transaction History**. Confirm the stock and cash reversal. The original receipt stays in history. |
| Count remaining stock | **Show → Post-Show Count** stages one location. Tap **Review Count** before choosing how to update it. Inspect [differences and stickers](docs/InventoryCheck.md). With 100 in stock and five scanned, **Add** gives 105 and **Replace** gives five plus unscanned copies explicitly marked **Still Owned**. Neither records a sale. Changed stock blocks resume with a recovery export. The manual checklist is in count options. |

## Where data lives

- [AppNavigation](CardShowScanner/AppNavigation.swift) owns the tab stacks. Scan remembers the game, condition and camera mode on the device. It saves the destination per seller profile. Research has its own game preference. [InventoryProfiles](CardShowScanner/InventoryProfiles.swift) separates sellers on one phone. Each installation has independent stock. Profiles share hardware, scanner databases and some device preferences. Anyone with an unlocked phone can switch profiles.
- [Domain](CardShowScanner/Domain.swift) defines card identity by game, product, optional SKU, printing, language and condition. [Persistence](CardShowScanner/Persistence.swift) stores SwiftData lists, sessions and card rows. Rows have UUIDs, timestamps and quantities. SwiftData V6 stores optional page UUID, pocket and inferred column count on each physical row. Scanning A, B, A preserves three positions, even for identical copies. Grouping by confirmed SKU for browsing must preserve the original lots, costs and destinations.
- [SessionService](CardShowScanner/SessionService.swift) and [ScannerViewModel](CardShowScanner/ScannerViewModel.swift) handle confirmation and undo. A page reserves successive timestamps for its positions. Confirmation order controls Undo. Scan order controls the saved rows and default labels. Normal condition overrides affect one copy. During a recount, saved matching conditions depend on copies still uncounted. Ambiguity prompts the seller.
- [ShowBudgetStore](CardShowScanner/ShowBudgetStore.swift) owns the local show book, stock, transactions and costs. [Owned list transfers](CardShowScanner/ShowTransactionListService.swift) track source rows to prevent double additions. Editing an already transferred list quantity leaves stock unchanged. Unknown cost stays unknown. [ShowInventoryScanDraft](CardShowScanner/ShowInventoryScanDraft.swift) stages scans separately and checks the count baseline on resume and before applying changes. Replacement decisions persist by lot in the scan snapshot. Saving those decisions upgrades the local show book to version 12. Older apps cannot open that book.
- [Website locations](CardShowScanner/ShowWebsiteLocations.swift) use stable IDs and the website’s spelling. Toploaders, Binder and Unassigned are local defaults. Additional locations can be local or linked. Hiding a location preserves its stock. [LabelPrintQueue](CardShowScanner/LabelPrintQueue.swift) tracks physical output separately from [tag approvals](CardShowScanner/TagApprovalStore.swift).

## Working in this repository

Check `git status -sb` and `git log -1 --oneline` before relying on a build reference. The [README](README.md) and [docs](docs/) include historical behavior. Compare older guidance with the current source. Revisit the changelog and open findings when behavior changes. Use the [focused test guide](docs/TestWorkflow.md) and [TestFlight checklist](docs/TestFlight.md) to separate simulator coverage from hands-on phone and printer checks.
