import XCTest
import UIKit

@MainActor final class ShowTransactionsUITests: XCTestCase {
    func testReadyForShowOpensInventoryAndPreservesStock() {
        continueAfterFailure = false
        let app = launch(arguments: ["-defaultGame", "Pokémon"])
        defer { app.terminate() }
        tap(app.buttons["show.readiness"], app: app)
        XCTAssertTrue(app.navigationBars["Ready for Show"].waitForExistence(timeout: 5))
        assertRevealedContains("Pokémon", identifier: "showReady.game", app: app)
        assertRevealedContains("3 cards", identifier: "showReady.inventory", app: app)
        assertRevealedContains("Saved scans", identifier: "showReady.scans", app: app)
        assertRevealedContains("Label printer", identifier: "showReady.printer", app: app)
        assertRevealedContains("Market pricing", identifier: "showReady.pricing", app: app)
        tap(app.buttons["showReady.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
    }

    func testChooseShowAndReviewDatesFromInventoryPreservesGameFilter() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-recording-setup-fixture", "--inventory-games-fixture"])
        defer { app.terminate() }

        let homeRecord = app.buttons["show.recordTransaction"]
        XCTAssertFalse(homeRecord.isEnabled)
        tap(app.buttons["showRecording.chooseShow"], app: app)
        tap(app.buttons["Upcoming show"], app: app)
        XCTAssertFalse(homeRecord.isEnabled)
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        UITestInteraction.openInventorySettings(in: app)
        tap(app.buttons["showInventory.game"], app: app)
        tap(app.buttons["Yu-Gi-Oh!"], app: app)
        UITestInteraction.closeInventorySettings(in: app)
        let stock = app.staticTexts["showInventory.quantity"]
        assertContains("2 copies available", element: stock)

        tap(app.buttons["showInventory.select"], app: app)
        tap(inventory("YGO Stock", app: app), app: app)
        let record = app.buttons["showInventory.recordTransaction"]
        XCTAssertFalse(record.isEnabled)
        let review = app.buttons["showRecording.reviewDates"]
        tap(app.buttons["showRecording.chooseShow"], app: app)
        tap(app.buttons["showRecording.newShow"], app: app)
        let newShow = app.navigationBars["New Show Budget"]
        XCTAssertTrue(newShow.waitForExistence(timeout: 5))
        tap(newShow.buttons["Cancel"], app: app)
        XCTAssertFalse(record.isEnabled)
        tap(review, app: app)
        XCTAssertTrue(app.datePickers["budget.startDate"].waitForExistence(timeout: 5))
        tap(app.navigationBars["Review Show Dates"].buttons["Cancel"], app: app)
        XCTAssertFalse(record.isEnabled)
        tap(review, app: app)
        tap(app.switches["budget.hasDates"], app: app)
        tap(app.buttons["showRecording.saveDates"], app: app)
        assertContains("2 copies available", element: stock)
        XCTAssertTrue(record.isEnabled)
        tap(app.buttons["showInventory.cancelSelection"], app: app)
        returnToShow(app: app)
        assertBalances(available: "$200.00", saved: "$0.00", app: app)
    }

    func testAddNewCardsMenuOpensTheAdditiveScanner() {
        continueAfterFailure = false
        let app = launch(arguments: ["--scanner-photo-layout-fixture", "-defaultGame", "Pokémon",
                                     "-scannerCaptureMode", "photo"])
        defer { app.terminate() }
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        openInventoryAction("showInventory.scanMore", in: app)
        assertAdditiveScannerOpened(app)
        let add = app.buttons["scanner.addToInventory"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        XCTAssertEqual(add.label, "Add Cards")
        XCTAssertFalse(add.isEnabled, "Only newly confirmed copies can be added")
    }

    func testGroupedSKUExpandsItsLotsAndKeepsSourceAndLocationQuantitiesSeparate() {
        continueAfterFailure = false
        let app = launch(arguments: ["--inventory-label-source-scope-fixture"])
        defer { app.terminate() }
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        let group = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "showInventory.group.801.")).firstMatch
        reveal(group, app: app)
        assertContains("Shared SKU", element: group)
        assertContains("Qty 5", element: group)
        assertContains("2 acquisition lots", element: group)
        assertContains("SKU 801", element: group)
        tap(group, app: app)
        let lots = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                                                  "showInventory.item.", "Shared SKU"))
        let two = lots.matching(NSPredicate(format: "label CONTAINS %@", "Qty 2")).firstMatch
        let three = lots.matching(NSPredicate(format: "label CONTAINS %@", "Qty 3")).firstMatch
        reveal(two, app: app)
        let twoID = two.identifier
        reveal(three, app: app)
        XCTAssertNotEqual(three.identifier, twoID)

        let source = app.buttons["showInventory.sourceFilter"]
        UITestInteraction.openInventorySettings(in: app)
        tap(source, app: app)
        tap(app.buttons["Label List A"], app: app)
        UITestInteraction.closeInventorySettings(in: app)
        XCTAssertFalse(group.exists)
        reveal(app.buttons[twoID], app: app)
        assertContains("Qty 2", element: app.buttons[twoID])
        openInventoryAction("showInventory.moveCards", in: app)
        tap(app.buttons[twoID], app: app)
        tap(app.buttons["showInventory.move.confirm"], app: app)
        selectInventoryScope("binder", in: app)
        assertContains("Qty 1", element: app.buttons[twoID])
        assertContains("1 copy available", element: app.staticTexts["showInventory.quantity"])
        selectInventoryScope("topLoaders", in: app)
        assertContains("Qty 1", element: app.buttons[twoID])

        // The other source owns three identical copies. A location change
        // inside checkout must keep those copies out of this transaction.
        tap(app.buttons["showInventory.select"], app: app)
        tap(app.buttons[twoID], app: app)
        let checkout = app.buttons["showInventory.recordTransaction"]
        tap(checkout, app: app)
        tap(app.buttons["showTransaction.selectInventory"], app: app)
        assertRevealedContains("Label List A", identifier: "showInventorySelection.source", app: app)
        let shared = stock("Shared SKU", app: app)
        assertContains("1 available", element: shared)
        XCTAssertTrue(shared.isSelected)
        XCTAssertFalse(stock("Only in List B", app: app).exists)
        chooseCheckoutLocation("Binder", app: app)
        assertRevealedContains("1 hidden", identifier: "showInventorySelection.hiddenCount", app: app)
        XCTAssertFalse(shared.isSelected)
        tap(shared, app: app)
        tap(app.buttons["showInventorySelection.done"], app: app)
        assertRevealedContains("$16.00", identifier: "showTransaction.preview.outgoingMarket", app: app)
        tap(app.buttons["showTransaction.cancel"], app: app)
        XCTAssertTrue(app.navigationBars["Show Inventory"].waitForExistence(timeout: 5))
        assertContains("All Inventory", element: app.buttons["showInventory.chooseLocation"])
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        assertContains("2 copies selected", element: app.staticTexts["showInventory.selectedQuantity"])
        XCTAssertTrue(checkout.isEnabled, "Both picks must still be actionable after cancellation")
        tap(app.buttons["showInventory.cancelSelection"], app: app)
        selectInventoryScope("topLoaders", in: app)

        UITestInteraction.openInventorySettings(in: app)
        tap(source, app: app)
        tap(app.buttons["All Sources"], app: app)
        UITestInteraction.closeInventorySettings(in: app)
        reveal(group, app: app)
        assertContains("Qty 4", element: group)
    }

    func testMovingOneCopyFromTopLoadersToBinderPersistsWithoutChangingShowStock() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        assertContains("3 copies in local stock", element: app.buttons["show.inventory"])
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        let firstLot = inventory("Stock A", app: app)
        reveal(firstLot, app: app)
        let firstID = firstLot.identifier
        XCTAssertTrue(firstID.hasPrefix("showInventory.item."))
        openInventoryAction("showInventory.moveCards", in: app)
        tap(app.buttons[firstID], app: app)
        let quantity = app.textFields["showInventory.move.quantity"]
        XCTAssertTrue(quantity.waitForExistence(timeout: 5))
        XCTAssertEqual(quantity.value as? String, "1")
        tap(app.buttons["showInventory.move.confirm"], app: app)
        selectInventoryScope("binder", in: app)
        assertContains("1 copy available", element: app.staticTexts["showInventory.quantity"])
        XCTAssertTrue(app.buttons[firstID].waitForExistence(timeout: 5))
        XCTAssertFalse(inventory("Stock B", app: app).exists)

        let lotID = String(firstID.dropFirst("showInventory.item.".count))
        selectInventoryScope("all", in: app)
        let splitLot = app.buttons["showInventory.combined.lot." + lotID]
        reveal(splitLot, app: app)
        assertContains("Qty 2", element: splitLot)
        assertContains("Binder × 1", element: splitLot)
        assertContains("Toploaders × 1", element: splitLot)
        tap(splitLot, app: app)
        tap(app.buttons["showInventory.combined.open." + lotID + ".binder"], app: app)
        XCTAssertTrue(app.navigationBars["Inventory Lot"].waitForExistence(timeout: 5))
        assertRevealedContains("Binder", identifier: "showInventory.combined.detailLocation", app: app)
        tap(app.buttons["showInventory.combined.browseLocation"], app: app)
        assertContains("1 copy available", element: app.staticTexts["showInventory.quantity"])

        app.terminate()
        app.launch()
        assertContains("3 copies in local stock", element: app.buttons["show.inventory"])
        assertBalances(available: "$300.00", saved: "$0.00", app: app)
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("binder", in: app)
        assertContains("1 copy available", element: app.staticTexts["showInventory.quantity"])
        XCTAssertTrue(app.buttons[firstID].waitForExistence(timeout: 5))
        selectInventoryScope("topLoaders", in: app)
        assertContains("2 copies available", element: app.staticTexts["showInventory.quantity"])
        XCTAssertTrue(app.buttons[firstID].waitForExistence(timeout: 5))
        XCTAssertTrue(inventory("Stock B", app: app).waitForExistence(timeout: 5))
    }

    func testMixedInventorySelectionReviewsExactCopiesForTransactionsTagsAndDeletion() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }

        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        let lot = inventory("Stock A", app: app)
        reveal(lot, app: app)
        let lotID = String(lot.identifier.dropFirst("showInventory.item.".count))
        XCTAssertNotNil(UUID(uuidString: lotID))
        openInventoryAction("showInventory.moveCards", in: app)
        tap(lot, app: app)
        tap(app.buttons["showInventory.move.confirm"], app: app)
        selectInventoryScope("all", in: app)

        let quantity = app.staticTexts["showInventory.quantity"]
        let transaction = app.buttons["showInventory.recordTransaction"]
        let tags = app.buttons["showInventory.printSelected"]
        let delete = app.buttons["showInventory.deleteSelected"]
        assertContains("3 copies available", element: quantity)
        for hiddenID in ["recordTransaction", "printSelected", "deleteSelected", "clearInventory", "importSnapshot",
                         "fromWebsite", "fromList", "moveCards", "scanMore", "addCards", "exportLocation"] {
            XCTAssertFalse(app.buttons["showInventory." + hiddenID].exists, hiddenID)
        }
        tap(app.buttons["showInventory.select"], app: app)
        tap(app.buttons["showInventory.group." + lotID], app: app)
        let top = app.buttons["showInventory.item." + lotID + ".topLoaders"]
        let binder = app.buttons["showInventory.item." + lotID + ".binder"]
        tap(top, app: app)
        tap(binder, app: app)
        let selected = app.staticTexts["showInventory.selectedQuantity"]
        assertContains("2 copies selected", element: selected)
        tap(transaction, app: app)
        XCTAssertTrue(app.navigationBars["Confirm Transaction"].waitForExistence(timeout: 5))
        for location in ["topLoaders", "binder"] {
            assertRevealedContains("1", identifier: "showTransaction.from." + location, app: app)
        }
        XCTAssertFalse(app.buttons["showTransaction.kind.purchase"].exists)
        XCTAssertTrue(UITestInteraction.tapToolbar(app.buttons["showTransaction.cancel"], in: app))
        assertContains("2 copies selected", element: selected)

        tap(tags, app: app)
        XCTAssertTrue(app.collectionViews["labels.configuration"].waitForExistence(timeout: 5))
        assertContains("2 labels", element: app.staticTexts["labels.totalCount"])
        tap(app.buttons["labels.continueReview"], app: app)
        XCTAssertTrue(app.navigationBars["Review Labels"].waitForExistence(timeout: 5))
        for location in ["topLoaders", "binder"] {
            assertRevealedContains("1 label", identifier: "labels.selectedInventory." + location, app: app)
        }
        assertRevealedContains("2", identifier: "labels.reviewCount", app: app)
        assertRevealedContains("2", identifier: "labels.review.copies." + lotID, app: app)
        XCTAssertTrue(UITestInteraction.tapToolbar(app.buttons["labels.close"], in: app))
        assertContains("2 copies selected", element: selected)

        XCTAssertFalse(delete.exists)
        tap(app.buttons["showInventory.selectionActions"], app: app)
        tap(delete, app: app)
        XCTAssertTrue(app.navigationBars["Delete Copies"].waitForExistence(timeout: 5))
        assertContains("Delete 2 Copies", element: app.buttons["showInventory.confirmDeleteSelected"])
        tap(app.buttons["showInventory.cancelDeleteSelected"], app: app)
        assertContains("3 copies available", element: quantity)
        assertContains("2 copies selected", element: selected)
        tap(app.buttons["showInventory.selectionActions"], app: app)
        tap(delete, app: app)
        tap(app.buttons["showInventory.confirmDeleteSelected"], app: app)
        assertContains("1 copy available", element: quantity)
        selectInventoryScope("topLoaders", in: app)
        XCTAssertTrue(inventory("Stock B", app: app).waitForExistence(timeout: 5))
        XCTAssertFalse(lot.exists)
        selectInventoryScope("binder", in: app)
        assertContains("0 copies available", element: quantity)
        returnToShow(app: app)
        assertBalances(available: "$300.00", saved: "$0.00", app: app)
    }

    func testAllInventoryShowsCombinedCopiesRoutesActionsAndRemembersChosenLocation() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-working-inventory-export-fixture"])
        defer { app.terminate() }

        tap(app.buttons["show.inventory"], app: app)
        let scope = app.buttons["showInventory.chooseLocation"]
        let quantity = app.staticTexts["showInventory.quantity"]
        assertContains("All Inventory", element: scope)
        assertContains("13 copies available", element: quantity)
        XCTAssertFalse(app.buttons["showInventory.recordTransaction"].exists)

        let shared = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@",
                                                      "showInventory.combined.group.104.")).firstMatch
        reveal(shared, app: app)
        assertContains("Qty 8", element: shared)
        assertContains("Display case × 3", element: shared)
        assertContains("Trade box × 5", element: shared)

        XCTAssertFalse(app.buttons["showInventory.scanMore"].exists)
        XCTAssertFalse(app.buttons["showInventory.exportLocation"].exists)
        openInventoryAction("showInventory.clearInventory", in: app)
        let clearPicker = app.navigationBars["Inventory to Clear"]
        XCTAssertTrue(clearPicker.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["showInventory.location.all"].exists)
        XCTAssertTrue(UITestInteraction.tapToolbar(clearPicker.buttons["Cancel"], in: app))
        UITestInteraction.closeInventorySettings(in: app)
        openInventoryAction("showInventory.exportLocation", in: app)
        let destination = app.navigationBars["Inventory to Export"]
        XCTAssertTrue(destination.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["showInventory.location.all"].exists)
        XCTAssertTrue(UITestInteraction.tapToolbar(destination.buttons["Cancel"], in: app))
        UITestInteraction.closeInventorySettings(in: app)
        assertContains("All Inventory", element: scope)
        assertContains("13 copies available", element: quantity)

        openInventoryAction("showInventory.exportLocation", in: app)
        tap(app.buttons["showInventory.location.website:9002"], app: app)
        let export = app.navigationBars["Export Trade box"]
        XCTAssertTrue(export.waitForExistence(timeout: 5))
        assertRevealedContains("Trade box", identifier: "showExport.physicalInventory", app: app)
        assertRevealedContains("6", identifier: "showExport.copies", app: app)
        XCTAssertTrue(UITestInteraction.tapToolbar(export.buttons.element(boundBy: 0), in: app))
        UITestInteraction.closeInventorySettings(in: app)
        assertContains("All Inventory", element: scope)

        chooseWebsiteLocation(9001, in: app)
        assertContains("7 copies available", element: quantity)
        returnToShow(app: app)
        tap(app.buttons["show.inventory"], app: app)
        assertContains("Display case", element: scope)
        assertContains("7 copies available", element: quantity)
        selectInventoryScope("all", in: app)
        assertContains("13 copies available", element: quantity)
    }

    func testInventorySearchCountsCopiesByLocationAndRetainsHiddenSelections() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-working-inventory-export-fixture"])
        defer { app.terminate() }
        tap(app.buttons["show.inventory"], app: app)
        let search = app.textFields["showInventory.search"]
        let count = app.staticTexts["showInventory.quantity"]
        let scope = app.buttons["showInventory.chooseLocation"]

        assertContains("All Inventory", element: scope)
        assertContains("13 copies available", element: count)
        tap(search, app: app)
        search.typeText("104")
        assertContains("8 of 13 copies", element: count)
        XCTAssertTrue(UITestInteraction.submitSearch(in: app, doneIdentifier: "showInventory.keyboardDone"))
        let shared = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@",
                                                       "showInventory.combined.group.104.")).firstMatch
        assertContains("Local Show Addition", element: shared)
        assertContains("Display case × 3", element: shared)
        assertContains("Trade box × 5", element: shared)

        chooseWebsiteLocation(9002, in: app)
        assertContains("Trade box", element: scope)
        XCTAssertEqual(search.value as? String, "104")
        assertContains("5 of 6 copies", element: count)
        chooseWebsiteLocation(9001, in: app)
        assertContains("Display case", element: scope)
        assertContains("3 of 7 copies", element: count)
        let displayLot = inventory("Local Show Addition", app: app)
        XCTAssertTrue(displayLot.waitForExistence(timeout: 5))
        let lotID = displayLot.identifier
        tap(app.buttons["showInventory.select"], app: app)
        let choice = app.buttons[lotID]
        tap(choice, app: app)
        XCTAssertTrue(choice.isSelected)
        let selected = app.staticTexts["showInventory.selectedQuantity"]
        assertContains("1 copy selected", element: selected)

        tap(app.buttons["showInventory.clearSearch"], app: app)
        search.typeText("Binder Only")
        assertContains("0 of 7 copies", element: count)
        XCTAssertTrue(UITestInteraction.submitSearch(in: app, doneIdentifier: "showInventory.keyboardDone"))
        XCTAssertFalse(choice.exists)
        assertContains("1 copy selected", element: selected)
        tap(app.buttons["showInventory.clearSearch"], app: app)
        assertContains("7 copies available", element: count)
        search.typeText("104")
        XCTAssertTrue(UITestInteraction.submitSearch(in: app, doneIdentifier: "showInventory.keyboardDone"))
        assertContains("3 of 7 copies", element: count)
        XCTAssertTrue(choice.waitForExistence(timeout: 5))
        XCTAssertTrue(choice.isSelected)
    }

    func testAccessibilitySizeSelectionMenuClearsTheChosenLotWithoutChangingStock() {
        continueAfterFailure = false
        let app = launch(arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        defer { app.terminate() }
        tap(app.buttons["show.inventory"], app: app)
        tap(app.buttons["showInventory.select"], app: app)
        let lot = inventory("Stock A", app: app)
        reveal(lot, app: app)
        XCTAssertTrue(lot.identifier.hasSuffix(".topLoaders"))
        assertContains("Qty 2", element: lot)
        tap(lot, app: app)
        XCTAssertTrue(lot.isSelected)
        let selected = app.staticTexts["showInventory.selectedQuantity"]
        assertContains("1 copy selected", element: selected)

        let menu = app.buttons["showInventory.selectionActions"]
        assertContains("Selection actions", element: menu)
        tap(menu, app: app)
        for action in ["recordTransaction", "printSelected", "deleteSelected", "clearSelection"] {
            let option = app.buttons["showInventory." + action]
            XCTAssertTrue(option.waitForExistence(timeout: 5), action)
            XCTAssertTrue(option.isEnabled, action)
        }
        app.buttons["showInventory.clearSelection"].tap()
        assertContains("0 copies selected", element: selected)
        XCTAssertFalse(lot.isSelected)
        assertContains("Qty 2", element: lot)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
    }

    func testWorkingInventoryExportUsesAllGamesAndSeparatesImportModes() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-working-inventory-export-fixture"])
        defer { app.terminate() }

        tap(app.buttons["show.inventory"], app: app)
        chooseWebsiteLocation(9001, in: app)
        UITestInteraction.openInventorySettings(in: app)
        tap(app.buttons["showInventory.game"], app: app)
        tap(app.buttons["Yu-Gi-Oh!"], app: app)
        UITestInteraction.closeInventorySettings(in: app)
        let stock = app.staticTexts["showInventory.quantity"]
        assertContains("2 copies available", element: stock)

        openInventoryAction("showInventory.exportLocation", in: app)
        let physicalExport = app.navigationBars["Export Display case"]
        XCTAssertTrue(physicalExport.waitForExistence(timeout: 5))
        assertRevealedContains("Display case", identifier: "showExport.physicalInventory", app: app)
        assertRevealedContains("7", identifier: "showExport.copies", app: app)
        XCTAssertFalse(app.buttons["showExport.additionsOnly"].exists)
        XCTAssertTrue(UITestInteraction.tapToolbar(physicalExport.buttons.element(boundBy: 0), in: app))
        UITestInteraction.closeInventorySettings(in: app)
        assertContains("2 copies available", element: stock)

        openInventoryAction("showInventory.exportTCGTracking", in: app)
        let export = app.navigationBars["Export for TCGTracking"]
        XCTAssertTrue(export.waitForExistence(timeout: 5))
        let additions = app.buttons["showExport.additionsOnly"]
        let allStock = app.buttons["showExport.allStock"]
        let save = app.buttons["showExport.save"]
        let share = app.buttons["showExport.share"]
        let guidance = app.staticTexts["showExport.importGuidance"]
        XCTAssertTrue(additions.waitForExistence(timeout: 5))
        XCTAssertTrue(additions.isSelected)
        assertRevealedContains("Display case", identifier: "showExport.websiteDestination", app: app)
        assertExportTotals(available: 7, copies: 3, skus: 1, app: app)
        XCTAssertTrue(UITestInteraction.reveal(guidance, in: app, towardTopWhenMissing: true))
        assertContains("Refresh Website Counts", element: guidance)
        assertContains("Display case", element: guidance)
        assertRevealedContains("6", identifier: "showExport.websiteCopies", app: app)
        XCTAssertTrue(save.isEnabled); XCTAssertTrue(share.isEnabled)

        let refresh = app.buttons["showExport.refreshWebsite"]
        tap(refresh, app: app)
        let fetched = app.descendants(matching: .any).matching(identifier: "showExport.fetchedAt").firstMatch
        // The fresh timestamp is above the button. The list may return to the
        // top while recomputing the comparison, so recover the section first.
        if !fetched.waitForExistence(timeout: 3) {
            XCTAssertTrue(UITestInteraction.reveal(refresh, in: app))
        }
        XCTAssertTrue(UITestInteraction.reveal(fetched, in: app, towardTopWhenMissing: true))
        XCTAssertFalse(app.staticTexts["showExport.refreshFailure"].exists)
        assertExportTotals(available: 7, copies: 1, skus: 1, app: app, towardTopWhenMissing: true)
        assertRevealedContains("10", identifier: "showExport.websiteCopies", app: app)
        XCTAssertTrue(save.isEnabled); XCTAssertTrue(share.isEnabled)

        XCTAssertTrue(UITestInteraction.reveal(allStock, in: app, towardTopWhenMissing: true))
        tap(allStock, app: app)
        XCTAssertTrue(allStock.isSelected)
        assertExportTotals(available: 7, copies: 7, skus: 3, app: app)
        XCTAssertTrue(UITestInteraction.reveal(guidance, in: app, towardTopWhenMissing: true))
        assertContains("Display case is new or empty", element: guidance)
        XCTAssertTrue(save.isEnabled); XCTAssertTrue(share.isEnabled)

        XCTAssertTrue(UITestInteraction.reveal(additions, in: app, towardTopWhenMissing: true))
        tap(additions, app: app)
        assertExportTotals(available: 7, copies: 1, skus: 1, app: app)
        tap(save, app: app)
        // Cancel before writing a file. This validates the native Files handoff
        // while leaving the fixture and the simulator’s Files contents intact.
        let filesSave = app.buttons.matching(NSPredicate(format: "label == %@", "Save")).firstMatch
        XCTAssertTrue(filesSave.waitForExistence(timeout: 8))
        let cancelFiles = app.buttons.matching(NSPredicate(format: "label == %@", "Cancel")).firstMatch
        XCTAssertTrue(cancelFiles.waitForExistence(timeout: 5))
        cancelFiles.tap()
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: filesSave)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
        XCTAssertTrue(export.waitForExistence(timeout: 5))
        assertExportTotals(available: 7, copies: 1, skus: 1, app: app)

        XCTAssertTrue(UITestInteraction.tapToolbar(export.buttons.element(boundBy: 0), in: app))
        UITestInteraction.closeInventorySettings(in: app)
        assertContains("2 copies available", element: stock)
        UITestInteraction.openInventorySettings(in: app)
        tap(app.buttons["showInventory.game"], app: app)
        tap(app.buttons["All Games"], app: app)
        UITestInteraction.closeInventorySettings(in: app)
        assertContains("7 copies available", element: stock)
        openInventoryAction("showInventory.exportTCGTracking", in: app)
        XCTAssertTrue(export.waitForExistence(timeout: 5))
        assertExportTotals(available: 7, copies: 3, skus: 1, app: app)
    }

    func testNamedWebsiteExportsKeepSelectedWebsiteIDsAndCountsSeparate() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-working-inventory-export-fixture"])
        defer { app.terminate() }

        tap(app.buttons["show.inventory"], app: app)
        chooseWebsiteLocation(9002, in: app, search: "Trade box")
        assertContains("6 copies available", element: app.staticTexts["showInventory.quantity"])
        openInventoryAction("showInventory.exportTCGTracking", in: app)
        let export = app.navigationBars["Export for TCGTracking"]
        XCTAssertTrue(export.waitForExistence(timeout: 5))
        assertRevealedContains("Trade box", identifier: "showExport.websiteDestination", app: app)
        XCTAssertTrue(app.buttons["showExport.additionsOnly"].isSelected)
        assertExportTotals(available: 6, copies: 3, skus: 1, app: app)
        assertRevealedContains("3", identifier: "showExport.websiteCopies", app: app)

        tap(app.buttons["showExport.refreshWebsite"], app: app)
        let fetched = app.descendants(matching: .any).matching(identifier: "showExport.fetchedAt").firstMatch
        if !fetched.waitForExistence(timeout: 3) {
            XCTAssertTrue(UITestInteraction.reveal(app.buttons["showExport.refreshWebsite"], in: app))
        }
        XCTAssertTrue(UITestInteraction.reveal(fetched, in: app, towardTopWhenMissing: true))
        XCTAssertFalse(app.staticTexts["showExport.refreshFailure"].exists)
        assertExportTotals(available: 6, copies: 2, skus: 1, app: app, towardTopWhenMissing: true)
        assertRevealedContains("7", identifier: "showExport.websiteCopies", app: app)

        let allStock = app.buttons["showExport.allStock"]
        XCTAssertTrue(UITestInteraction.reveal(allStock, in: app, towardTopWhenMissing: true))
        tap(allStock, app: app)
        assertExportTotals(available: 6, copies: 6, skus: 2, app: app)
        XCTAssertTrue(UITestInteraction.reveal(app.staticTexts["Binder Only"], in: app))
        XCTAssertFalse(app.staticTexts["Export Yu-Gi-Oh!"].exists)

        XCTAssertTrue(UITestInteraction.tapToolbar(export.buttons.element(boundBy: 0), in: app))
        UITestInteraction.closeInventorySettings(in: app)
        chooseWebsiteLocation(9001, in: app)
        openInventoryAction("showInventory.exportTCGTracking", in: app)
        XCTAssertTrue(export.waitForExistence(timeout: 5))
        assertRevealedContains("Display case", identifier: "showExport.websiteDestination", app: app)
        assertExportTotals(available: 7, copies: 3, skus: 1, app: app)
        assertRevealedContains("6", identifier: "showExport.websiteCopies", app: app)
        XCTAssertFalse(fetched.exists)
    }

    func testSelectedInventoryWithoutAWebsiteBaselineRequiresSignInForAdditions() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-working-inventory-export-fixture", "--show-export-binder-sign-in-fixture"])
        defer { app.terminate() }

        tap(app.buttons["show.inventory"], app: app)
        chooseWebsiteLocation(9002, in: app)
        openInventoryAction("showInventory.exportTCGTracking", in: app)
        XCTAssertTrue(app.navigationBars["Export for TCGTracking"].waitForExistence(timeout: 5))
        assertRevealedContains("Trade box", identifier: "showExport.websiteDestination", app: app)
        let additions = app.buttons["showExport.additionsOnly"]
        XCTAssertTrue(additions.waitForExistence(timeout: 5))
        XCTAssertFalse(additions.isEnabled, "Toploaders' saved counts cannot enable Binder additions")
        XCTAssertTrue(app.buttons["showExport.allStock"].isSelected)
        assertExportTotals(available: 4, copies: 4, skus: 2, app: app)
        XCTAssertFalse(app.descendants(matching: .any)["showExport.websiteCopies"].firstMatch.exists)
        XCTAssertTrue(app.buttons["showExport.save"].isEnabled)
        let guidance = app.staticTexts["showExport.importGuidance"]
        XCTAssertTrue(UITestInteraction.reveal(guidance, in: app, towardTopWhenMissing: true))
        assertContains("Trade box is new or empty", element: guidance)

        tap(app.buttons["showExport.refreshWebsite"], app: app)
        let failure = app.staticTexts["showExport.refreshFailure"]
        XCTAssertTrue(UITestInteraction.reveal(failure, in: app))
        assertContains("Sign in to TCGTracking", element: failure)
        assertContains("Additions are unavailable", element: failure)
        XCTAssertTrue(UITestInteraction.reveal(app.buttons["showExport.signIn"], in: app))
        XCTAssertFalse(app.descendants(matching: .any)["showExport.fetchedAt"].firstMatch.exists)
    }

    func testWebsiteSourceFolderSwitchImportsIntoPairedInventoryAndReturnsToIt() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-working-inventory-export-fixture", "--show-website-source-folders-fixture"])
        defer { app.terminate() }

        tap(app.buttons["show.inventory"], app: app)
        chooseWebsiteLocation(9001, in: app, search: "East Display")
        let stock = app.staticTexts["showInventory.quantity"]
        assertContains("7 copies available", element: stock)
        openInventoryAction("showInventory.fromWebsite", in: app)
        let source = app.navigationBars["Source from TCGTracking"]
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["showInventory.clearAndRescan"].exists)
        XCTAssertFalse(app.switches["cardShowInventory.checkPriceTags"].exists)
        let location = app.buttons["cardShowInventory.browseLocations"]
        assertContains("Show_East_Display case (#9001)", element: location)

        tap(location, app: app)
        XCTAssertTrue(app.navigationBars["Website Locations"].waitForExistence(timeout: 5))
        let tradeBox = app.buttons["showInventory.location.website:9002"]
        XCTAssertFalse(tradeBox.exists)
        tap(app.buttons["websiteLocations.folder.Show"], app: app)
        tap(app.buttons["websiteLocations.folder.Show_West"], app: app)
        tap(tradeBox, app: app)
        assertContains("Show_West_Trade box (#9002)", element: location)

        tap(app.buttons["cardShowInventory.refresh"], app: app)
        XCTAssertTrue(app.navigationBars["Review Inventory Import"].waitForExistence(timeout: 5))
        assertRevealedContains("Show_West_Trade box (#9002)", identifier: "cardShowInventory.preview.destination", app: app)
        assertRevealedContains("6", identifier: "cardShowInventory.preview.website", app: app)
        assertRevealedContains("6", identifier: "cardShowInventory.preview.before", app: app)
        assertRevealedContains("9", identifier: "cardShowInventory.preview.after", app: app)
        tap(app.buttons["cardShowInventory.preview.apply"], app: app)
        assertRevealedContains("Updated", identifier: "cardShowInventory.updated", app: app)
        assertRevealedContains("9", identifier: "cardShowInventory.workingQuantity", app: app)

        XCTAssertTrue(UITestInteraction.tapToolbar(source.buttons.element(boundBy: 0), in: app))
        UITestInteraction.closeInventorySettings(in: app)
        assertContains("Show_West_Trade box", element: app.buttons["showInventory.chooseLocation"])
        assertContains("9 copies available", element: stock)
        chooseWebsiteLocation(9001, in: app, search: "East Display")
        assertContains("7 copies available", element: stock)
    }

    func testSourceFromSavedListAndClearAThirdWebsiteInventoryKeepsOtherLocations() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-working-inventory-export-fixture"])
        defer { app.terminate() }
        tap(app.buttons["show.inventory"], app: app)
        chooseWebsiteLocation(9003, in: app)
        let stock = app.staticTexts["showInventory.quantity"]
        func expectStock(_ count: Int, file: StaticString = #filePath, line: UInt = #line) {
            let matches = NSPredicate(format: "exists == true AND label MATCHES %@", String(count) + " cop(y|ies) available")
            let updated = XCTNSPredicateExpectation(predicate: matches, object: stock)
            XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 5), .completed, file: file, line: line)
        }
        expectStock(0)
        openInventoryAction("showInventory.fromList", in: app)
        XCTAssertTrue(app.navigationBars["Source from List"].waitForExistence(timeout: 5))
        let trade = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
            "showInventory.listAddSource.", "Trade 5")).firstMatch
        tap(trade, app: app)
        XCTAssertTrue(app.navigationBars["Add Saved List"].waitForExistence(timeout: 5))
        assertRevealedContains("Vintage", identifier: "showInventory.listAddReviewDestination", app: app)
        tap(app.buttons["showInventory.confirmListAdd"], app: app)
        UITestInteraction.closeInventorySettings(in: app)
        expectStock(1)
        openInventoryAction("showInventory.clearInventory", in: app)
        let confirmation = app.buttons["showInventory.confirmClearInventory"].firstMatch
        let confirm = confirmation.waitForExistence(timeout: 1) ? confirmation : app.sheets.buttons["Clear Inventory"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        UITestInteraction.closeInventorySettings(in: app)
        expectStock(0)
        chooseWebsiteLocation(9001, in: app)
        expectStock(7)
        chooseWebsiteLocation(9002, in: app)
        expectStock(6)
        app.terminate()
        app.launch()
        tap(app.buttons["show.inventory"], app: app)
        chooseWebsiteLocation(9003, in: app)
        expectStock(0)

        returnToShow(app: app)
        tap(app.buttons["show.priceTags"], app: app)
        let picker = app.buttons["priceTags.inventoryPicker"]
        tap(picker, app: app)
        app.buttons["Vintage"].tap()
        assertContains("Vintage", element: picker)
        let missing = app.buttons["priceTags.unprinted"]
        XCTAssertTrue(missing.waitForExistence(timeout: 5))
        XCTAssertFalse(missing.isEnabled)
        tap(picker, app: app)
        app.buttons["Trade box"].tap()
        assertContains("Trade box", element: picker)
        XCTAssertTrue(app.staticTexts["6 cards"].exists)
        XCTAssertTrue(missing.isEnabled)
    }

    private func chooseWebsiteLocation(_ id: Int, in app: XCUIApplication, search: String? = nil,
                                       file: StaticString = #filePath, line: UInt = #line) {
        UITestInteraction.selectInventoryScope("website:" + String(id), in: app, search: search, file: file, line: line)
    }

    private func selectInventoryScope(_ rawValue: String, in app: XCUIApplication,
                                      file: StaticString = #filePath, line: UInt = #line) {
        UITestInteraction.selectInventoryScope(rawValue, in: app, file: file, line: line)
    }

    private func openInventoryAction(_ identifier: String, in app: XCUIApplication,
                                     file: StaticString = #filePath, line: UInt = #line) {
        UITestInteraction.openInventoryAction(identifier, in: app, file: file, line: line)
    }

    private func assertExportTotals(available: Int, copies: Int, skus: Int, app: XCUIApplication,
                                    towardTopWhenMissing: Bool = false,
                                    file: StaticString = #filePath, line: UInt = #line) {
        for (identifier, expected) in [("showExport.available", available), ("showExport.copies", copies), ("showExport.skus", skus)] {
            let row = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
            XCTAssertTrue(UITestInteraction.reveal(row, in: app, towardTopWhenMissing: towardTopWhenMissing && identifier == "showExport.available",
                                                  file: file, line: line), file: file, line: line)
            let labels = [row.label, row.value as? String ?? ""] + row.staticTexts.allElementsBoundByIndex.map(\.label)
            let numbers = labels.joined(separator: " ").split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            XCTAssertTrue(numbers.contains(expected), "Expected \(expected) for \(identifier), received \(labels)", file: file, line: line)
        }
    }

    func testShowInventoryContinuesStagedScanAfterRelaunch() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-unfinished-inventory-scan"])
        defer { app.terminate() }
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        UITestInteraction.openInventorySettings(in: app)
        let scan = app.buttons["showInventory.resumeScan"]
        assertContains("Continue Scanning", element: scan)
        tap(scan, app: app)
        assertAdditiveScannerOpened(app)
        app.terminate()

        app.launch()
        tap(app.buttons["show.inventory"], app: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        UITestInteraction.openInventorySettings(in: app)
        assertContains("Continue Scanning", element: scan)
        tap(scan, app: app)
        assertAdditiveScannerOpened(app)
    }

    func testShowSourceRestoresPrintedPriceAndAppendsCardsToTheSameList() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-inventory-source-price-fixture",
                                     "-defaultGame", "Pokémon", "-scannerDetailsCollapsed", "NO"])
        defer { app.terminate() }

        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        openInventoryAction("showInventory.pendingList", in: app)
        let first = scanSourceRow("Staged Show Card", app: app)
        assertContains("Tag read $2", element: first)
        assertContains("Quantity 1", element: first)
        let firstID = first.identifier
        tap(app.buttons["scanSource.close"], app: app)

        openInventorySource(app)
        tap(app.buttons["cardShowInventory.pendingList"], app: app)
        XCTAssertTrue(app.descendants(matching: .any)["scanSource.detail"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(first.identifier, firstID)
        tap(app.buttons["scanSource.continue"], app: app)
        confirmFixtureScan("Appended Show Card", expectedTotal: "2 cards counted", app: app)
        XCTAssertEqual(app.buttons["scanner.addToInventory"].label, "Add 2 Cards")
        XCTAssertEqual(app.buttons["scanner.close"].label, "Save and Close")
        let restored = app.buttons["scanner.recentCard." + String(firstID.dropFirst("scanSource.row.".count))]
        assertContains("$5.00", element: restored)
        assertContains("Tag reads $2", element: restored)
        tap(app.buttons["scanner.close"], app: app)
        XCTAssertTrue(app.buttons["cardShowInventory.pendingList"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["Finished Scan"].exists)

        app.terminate()
        app.launch()
        tap(app.buttons["show.inventory"], app: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        openInventorySource(app)
        tap(app.buttons["cardShowInventory.pendingList"], app: app)
        assertContains("Tag read $2", element: first)
        assertContains("Quantity 1", element: scanSourceRow("Appended Show Card", app: app))
        tap(app.buttons["scanSource.finish"], app: app)
        closeFinishedScanSummary(copies: 2, app: app)

        let saved = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "cardShowInventory.scanSource.")).firstMatch
        assertContains("Fixture Show Scan", element: saved)
        let sourceID = saved.identifier
        tap(saved, app: app)
        assertContains("Tag read $2", element: first)
        XCTAssertEqual(first.identifier, firstID)
        assertContains("Quantity 1", element: scanSourceRow("Appended Show Card", app: app))
        XCTAssertFalse(app.buttons["scanSource.finish"].exists)

        tap(app.buttons["scanSource.continue"], app: app)
        confirmFixtureScan("Continued Show Card", expectedTotal: "3 cards in this source · 1 waiting to add", app: app)
        XCTAssertEqual(app.buttons["scanner.addToInventory"].label, "Add 1 Card",
                       "Copies already committed to this source must be excluded")
        let pending = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
            "scanner.recentCard.", "Continued Show Card")).firstMatch
        XCTAssertTrue(pending.waitForExistence(timeout: 5))
        let originalID = String(firstID.dropFirst("scanSource.row.".count))
        let drawer = app.descendants(matching: .any)["scanner.recentCards"].firstMatch
        let historical = app.descendants(matching: .any)["scanner.previousSourceRow." + originalID].firstMatch
        for _ in 0..<3 where !historical.isHittable { drawer.swipeUp() }
        XCTAssertTrue(historical.isHittable)
        assertContains("Staged Show Card", element: historical)
        assertContains("Tag read $2", element: historical)
        historical.swipeLeft()
        XCTAssertFalse(app.buttons["scanner.deleteRecentCard." + originalID].exists)
        XCTAssertFalse(app.buttons["scanner.recentCard." + originalID].exists)
        tap(app.buttons["scanner.addToInventory"], app: app)
        closeFinishedScanSummary(copies: 1, app: app)
        tap(app.buttons[sourceID], app: app)
        assertContains("Tag read $2", element: first)
        assertContains("Quantity 1", element: scanSourceRow("Appended Show Card", app: app))
        assertContains("Quantity 1", element: scanSourceRow("Continued Show Card", app: app))
        tap(app.buttons["scanSource.close"], app: app)
        XCTAssertTrue(UITestInteraction.tapToolbar(app.navigationBars["Scan Lists"].buttons.element(boundBy: 0),
                                                    in: app, identifier: "navigation.back"))
        UITestInteraction.closeInventorySettings(in: app)
        assertContains("6 copies available", element: app.staticTexts["showInventory.quantity"])
    }

    func testClearAndRescanUsesTheOnlySavedCondition() {
        assertRescanKeepsPlayedCopy(mixed: false)
    }

    func testClearAndRescanRequiresChoiceWhenConditionsDiffer() {
        assertRescanKeepsPlayedCopy(mixed: true)
    }

    private func assertRescanKeepsPlayedCopy(mixed: Bool) {
        continueAfterFailure = false
        var arguments = ["--show-rescan-condition-fixture", "-defaultGame", "Pokémon",
                         "-scannerDefaultCondition", "Near Mint", "-scannerDetailsCollapsed", "NO"]
        if mixed { arguments.append("--show-rescan-mixed-conditions") }
        let app = launch(arguments: arguments)
        defer { app.terminate() }

        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        let played = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
            "showInventory.item.", "Lightly Played")).firstMatch
        assertContains("Returned Show Card", element: played)
        let originalLot = played.identifier
        openPostShowCount(in: app)
        tap(app.buttons["postShow.start"], app: app)
        XCTAssertTrue(app.navigationBars["Choose the Card"].waitForExistence(timeout: 10))
        if !mixed {
            assertContains("Lightly Played", element: app.staticTexts["scanReview.inheritedCondition"])
            XCTAssertEqual(app.buttons["scanReview.condition"].value as? String, "Lightly Played")
        }

        tap(app.buttons["scanReview.add.p:2841"], app: app)
        if mixed {
            let choosePlayed = app.buttons["scanReview.conditionChoice.Lightly Played"]
            XCTAssertTrue(choosePlayed.waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["scanReview.conditionChoice.Near Mint"].exists)
            tap(choosePlayed, app: app)
        }
        let added = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "scanner.recentCard.")).firstMatch
        assertContains("Lightly Played", element: added)
        XCTAssertEqual(app.buttons["scanner.preferredCondition"].value as? String, "Near Mint")
        tap(app.buttons["scanner.finishRescan"], app: app)
        assertCountReview(missing: mixed ? 1 : 0, added: 0, app: app)
        applyCount(in: app)
        closeFinishedScanSummary(copies: 1, app: app)
        leavePostShowCount(in: app)
        assertContains("1 copy available", element: app.staticTexts["showInventory.quantity"])
        assertContains("Lightly Played", element: app.buttons[originalLot])
    }

    func testFinishingReplacementScanShowsSummaryBeforeReturningToShowInventory() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-inventory-source-price-fixture", "--show-inventory-replacement-summary-fixture",
                                     "-defaultGame", "Pokémon", "-scannerDetailsCollapsed", "NO"])
        defer { app.terminate() }
        assertContains("3 copies in local stock", element: app.buttons["show.inventory"])
        XCTAssertFalse(app.buttons["show.leftoverStock"].exists)
        openPostShowCount(fromShow: true, in: app)
        tap(app.buttons["postShow.resume"], app: app)
        confirmFixtureScan("Appended Show Card", expectedTotal: "2 cards counted", app: app)
        tap(app.buttons["scanner.close"], app: app)
        XCTAssertTrue(app.buttons["postShow.resume"].waitForExistence(timeout: 5))

        app.terminate()
        app.launch()
        assertContains("3 copies in local stock", element: app.buttons["show.inventory"])
        openPostShowCount(fromShow: true, in: app)
        tap(app.buttons["postShow.reviewSaved"], app: app)
        assertCountReview(missing: 3, added: 2, app: app)
        applyCount(cancel: true, in: app)
        assertCountReview(missing: 3, added: 2, app: app)
        tap(app.buttons["postShow.save"], app: app)
        XCTAssertTrue(app.buttons["postShow.resume"].waitForExistence(timeout: 5))
        tap(app.buttons["postShow.reviewSaved"], app: app)
        assertCountReview(missing: 3, added: 2, app: app)
        applyCount(in: app)
        closeFinishedScanSummary(copies: 2, app: app)
        XCTAssertTrue(app.buttons["postShow.start"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["postShow.resume"].exists)
        leavePostShowCount(in: app)
        assertContains("2 copies in local stock", element: app.buttons["show.inventory"])
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        assertContains("2 copies available", element: app.staticTexts["showInventory.quantity"])
        XCTAssertTrue(inventory("Staged Show Card", app: app).waitForExistence(timeout: 5))
        XCTAssertTrue(inventory("Appended Show Card", app: app).waitForExistence(timeout: 5))
        UITestInteraction.openInventorySettings(in: app)
        XCTAssertFalse(app.buttons["showInventory.pendingList"].exists)

        // A finished count should not force another full recount when we find an extra copy.
        app.terminate()
        app.launch()
        openPostShowCount(fromShow: true, in: app)
        tap(app.buttons["postShow.start"], app: app)
        confirmFixtureScan("Appended Show Card", expectedTotal: "1 card counted", app: app)
        tap(app.buttons["scanner.finishRescan"], app: app)
        assertCountReview(missing: 1, added: 0, app: app)
        assertContains("3 total", element: app.buttons["postShow.add"])
        assertContains("1 total", element: app.buttons["postShow.apply"])
        applyCount(.add, in: app)
        closeFinishedScanSummary(copies: 1, app: app)
        leavePostShowCount(in: app)
        assertContains("3 copies in local stock", element: app.buttons["show.inventory"])
    }

    func testPostShowMissingChoiceSurvivesReviewAndReplacement() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-inventory-source-price-fixture", "--show-inventory-replacement-summary-fixture",
                                     "-defaultGame", "Pokémon"])
        defer { app.terminate() }
        openPostShowCount(fromShow: true, in: app)
        tap(app.buttons["cardShowInventory.discardScan"], app: app)
        let keepSaved = app.buttons["postShow.keepSaved"]
        tap(keepSaved.waitForExistence(timeout: 1) ? keepSaved : app.buttons["Keep Saved Scan"], app: app)
        XCTAssertTrue(app.buttons["postShow.resume"].waitForExistence(timeout: 5))
        tap(app.buttons["postShow.reviewSaved"], app: app)
        assertCountReview(missing: 3, added: 1, app: app)
        tap(app.buttons["postShow.differences"], app: app)
        let resolve = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "postShow.resolve.")).firstMatch
        tap(resolve, app: app)
        let keep = app.buttons["postShow.stillOwned"]
        tap(keep.waitForExistence(timeout: 1) ? keep : app.buttons["Still Owned"], app: app)
        UITestInteraction.tapToolbar(app.navigationBars["Review Differences"].buttons.element(boundBy: 0),
                                     in: app, identifier: "navigation.back")
        let status = app.staticTexts["postShow.decisions"]
        assertContains("still owned", element: status)
        let kept = status.label.contains("2 still owned") ? 2 : 1
        assertContains("\(1 + kept) total", element: app.buttons["postShow.apply"])
        assertContains("4 total", element: app.buttons["postShow.add"])
        tap(app.buttons["postShow.save"], app: app)
        XCTAssertTrue(app.buttons["postShow.reviewSaved"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        assertContains("3 copies in local stock", element: app.buttons["show.inventory"])
        openPostShowCount(fromShow: true, in: app)
        tap(app.buttons["postShow.reviewSaved"], app: app)
        assertContains("\(kept) still owned", element: status)
        applyCount(in: app)
        assertContains(String(1 + kept), element: app.descendants(matching: .any)["priceTags.finishedScanSummary.total"].firstMatch)
        XCTAssertTrue(app.buttons["scanSource.decisions"].waitForExistence(timeout: 5))
        closeFinishedScanSummary(copies: 1, app: app)
    }

    func testPostShowCountCanAddMoreCardsWithoutReplacingEarlierStock() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-inventory-source-price-fixture", "--show-inventory-replacement-summary-fixture",
                                     "-defaultGame", "Pokémon", "-scannerDetailsCollapsed", "NO"])
        defer { app.terminate() }
        assertContains("3 copies in local stock", element: app.buttons["show.inventory"])
        openPostShowCount(fromShow: true, in: app)
        tap(app.buttons["postShow.resume"], app: app)
        confirmFixtureScan("Appended Show Card", expectedTotal: "2 cards counted", app: app)
        tap(app.buttons["scanner.finishRescan"], app: app)
        assertCountReview(missing: 3, added: 2, app: app)
        applyCount(.add, cancel: true, in: app)
        assertCountReview(missing: 3, added: 2, app: app)
        tap(app.buttons["postShow.save"], app: app)
        XCTAssertTrue(app.buttons["postShow.resume"].waitForExistence(timeout: 5))

        app.terminate()
        app.launch()
        assertContains("3 copies in local stock", element: app.buttons["show.inventory"])
        openPostShowCount(fromShow: true, in: app)
        tap(app.buttons["postShow.reviewSaved"], app: app)
        assertCountReview(missing: 3, added: 2, app: app)
        applyCount(.add, in: app)
        let total = app.descendants(matching: .any)["priceTags.finishedScanSummary.total"].firstMatch
        assertContains("5", element: total)
        closeFinishedScanSummary(copies: 2, app: app)
        XCTAssertTrue(app.buttons["postShow.start"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["postShow.reviewSaved"].exists)
        XCTAssertFalse(app.buttons["postShow.resume"].exists)

        app.terminate()
        app.launch()
        assertContains("5 copies in local stock", element: app.buttons["show.inventory"])
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        assertContains("5 copies available", element: app.staticTexts["showInventory.quantity"])
        assertContains("Qty 2", element: inventory("Stock A", app: app))
        for name in ["Stock B", "Staged Show Card", "Appended Show Card"] {
            assertContains("Qty 1", element: inventory(name, app: app))
        }
        UITestInteraction.openInventorySettings(in: app)
        XCTAssertFalse(app.buttons["showInventory.pendingList"].exists)
    }

    /// Accessibility labels still pass when a button draws white on white.
    /// Sample only the center, excluding rounded corners and the camera behind them.
    private func assertScannerLabelVisible(_ button: XCUIElement, file: StaticString = #filePath, line: UInt = #line) throws {
        let image = try XCTUnwrap(button.screenshot().image.cgImage, file: file, line: line)
        var pixels = [UInt8](repeating: 0, count: 128 * 32)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 128, height: 32,
                bitsPerComponent: 8, bytesPerRow: 128, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue), file: file, line: line)
            context.draw(image, in: CGRect(x: -64, y: -16, width: 256, height: 64))
        }
        pixels.sort()
        let margin = pixels.count / 100 // Ignore the lightest and darkest 1% of pixels.
        let contrast = Int(pixels[pixels.count - 1 - margin]) - Int(pixels[margin])
        XCTAssertGreaterThan(contrast, 100,
                             "\(button.identifier) needs visible text against its fill", file: file, line: line)
    }

    func testBinderLocationCanScanAPageWithTagChecksEnabled() throws {
        continueAfterFailure = false
        let app = launch(arguments: ["--scanner-photo-layout-fixture", "-defaultGame", "Pokémon",
                                     "-scannerCaptureMode", "live", "-scannerDetailsCollapsed", "YES",
                                     "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryM",
                                     "-scannerTextRecognitionEnabled", "NO", "-showRescanCheckPriceTags", "YES"])
        defer { app.terminate() }
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("binder", in: app)
        let stock = app.staticTexts["showInventory.quantity"]
        assertContains("0 copies available", element: stock)
        tap(app.buttons["showInventory.check"], app: app)
        assertContains("Binder", element: app.buttons["postShow.location"])
        let checkTags = app.switches["cardShowInventory.checkPriceTags"].firstMatch
        XCTAssertTrue(UITestInteraction.reveal(checkTags, in: app))
        XCTAssertEqual(checkTags.value as? String, "1")
        tap(app.buttons["postShow.start"], app: app)

        tap(app.buttons["scanner.binderPhotoMode"], app: app)
        let shutter = app.buttons["photoScan.captureBinderPage"]
        let enabled = NSPredicate(format: "exists == true AND enabled == true")
        let ready = XCTNSPredicateExpectation(predicate: enabled, object: shutter)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        let location = app.buttons["scanner.inventoryLocation"]
        let condition = app.buttons["scanner.preferredCondition"]
        XCTAssertEqual(location.value as? String, "Binder")
        XCTAssertTrue(condition.exists)
        XCTAssertFalse(condition.frame.intersects(location.frame))
        let single = app.buttons["photoScan.capture"]
        XCTAssertEqual(single.label, "Take Photo")
        XCTAssertFalse(single.frame.intersects(shutter.frame))
        try assertScannerLabelVisible(single)
        try assertScannerLabelVisible(shutter)
        let finish = app.buttons["scanner.finishRescan"]
        XCTAssertTrue(finish.exists)
        XCTAssertEqual(finish.label, "Review Count")
        XCTAssertEqual(app.buttons["scanner.close"].label, "Cancel rescan")
        XCTAssertFalse(finish.isEnabled, "An empty count cannot be finished")
        // Native controls over the WebKit camera surface can fail accessibility hit testing.
        shutter.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()

        let progress = app.staticTexts["scanReview.binderProgress"]
        assertContains("Card 1 of 2", element: progress)
        XCTAssertTrue(app.buttons["binder.insert"].exists)
        tap(app.buttons["scanReview.add.p:88001"], app: app)
        let next = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == %@", "Card 2 of 2"),
                                             object: progress)
        XCTAssertEqual(XCTWaiter.wait(for: [next], timeout: 5), .completed)
        let skip = app.buttons["scanReview.binderSkip"]
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: enabled, object: skip)], timeout: 5), .completed)
        tap(skip, app: app)
        let feedback = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", "scanner.priceTagFeedback.")).firstMatch
        assertContains("Price tag skipped", element: feedback)
        let search = app.buttons["scanner.manualSearch"]
        XCTAssertTrue(search.exists)
        XCTAssertTrue(finish.isEnabled)
        XCTAssertEqual(finish.label, "Review Count")
        XCTAssertEqual(app.buttons["scanner.close"].label, "Save and Close")
        try assertScannerLabelVisible(finish)
        let window = app.windows.firstMatch.frame
        for button in [finish, search] {
            XCTAssertTrue(window.contains(button.frame), "\(button.identifier) should stay inside the camera window")
            XCTAssertGreaterThanOrEqual(button.frame.height, 44)
            XCTAssertGreaterThanOrEqual(button.frame.width, 44)
        }
        XCTAssertLessThanOrEqual(finish.frame.maxY, search.frame.minY, "Review Count stays above the capture row")
        XCTAssertLessThanOrEqual(single.frame.maxX, search.frame.minX, "Search stays on the right of the shutter")
        tap(app.buttons["scanner.binderPages"], app: app)
        let pocket = app.buttons["binder.slot.1"]
        XCTAssertTrue(pocket.waitForExistence(timeout: 5))
        XCTAssertEqual(pocket.value as? String, "Unchecked")
        tap(pocket, app: app)
        XCTAssertEqual(pocket.value as? String, "Checked")
        tap(app.navigationBars["Binder Pages"].buttons["Done"], app: app)
        tap(finish, app: app)
        assertCountReview(missing: 0, added: 1, app: app)
        tap(app.buttons["binder.pages"], app: app)
        XCTAssertTrue(pocket.waitForExistence(timeout: 5))
        XCTAssertEqual(pocket.value as? String, "Checked")
        UITestInteraction.tapToolbar(app.navigationBars["Binder Pages"].buttons.element(boundBy: 0),
                                     in: app, identifier: "navigation.back")
        applyCount(.add, in: app)
        closeFinishedScanSummary(copies: 1, app: app)
        XCTAssertTrue(UITestInteraction.reveal(checkTags, in: app))
        XCTAssertEqual(checkTags.value as? String, "1")
        leavePostShowCount(in: app)
        assertContains("1 copy available", element: stock)
        assertContains("Qty 1", element: inventory("Binder card 1", app: app))
        XCTAssertFalse(inventory("Binder card 2", app: app).exists)
        selectInventoryScope("topLoaders", in: app)
        assertContains("3 copies available", element: stock)
        XCTAssertFalse(inventory("Binder card 1", app: app).exists)
    }

    func testPendingReplacementListReviewsBeforeApplyingAndCanContinueScanning() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-inventory-source-price-fixture", "--show-inventory-replacement-summary-fixture",
                                     "-defaultGame", "Pokémon", "-scannerDetailsCollapsed", "NO"])
        defer { app.terminate() }
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        openInventoryAction("showInventory.pendingList", in: app)
        tap(app.buttons["scanSource.finish"], app: app)
        assertCountReview(missing: 3, added: 1, app: app)
        tap(app.buttons["postShow.continue"], app: app)
        confirmFixtureScan("Appended Show Card", expectedTotal: "2 cards counted", app: app)
        tap(app.buttons["scanner.finishRescan"], app: app)
        assertCountReview(missing: 3, added: 2, app: app)
    }

    func testChangingShowAddScanLocationKeepsPreviousDraftAndAddsOnlyToBinder() {
        assertShowScanLocationSwitch(replacing: false)
    }

    func testChangingRescanLocationKeepsPreviousCountAndReplacesOnlyBinder() {
        assertShowScanLocationSwitch(replacing: true)
    }

    private func assertShowScanLocationSwitch(replacing: Bool) {
        continueAfterFailure = false
        var arguments = ["--show-inventory-source-price-fixture", "-defaultGame", "Pokémon", "-scannerDetailsCollapsed", "NO"]
        if replacing { arguments.append("--show-inventory-replacement-summary-fixture") }
        let app = launch(arguments: arguments)
        defer { app.terminate() }

        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        if replacing {
            openPostShowCount(in: app)
            tap(app.buttons["postShow.resume"], app: app)
        } else {
            openInventoryAction("showInventory.resumeScan", in: app)
        }
        confirmFixtureScan("Appended Show Card", expectedTotal: "2 cards counted", app: app)

        let finish = app.buttons[replacing ? "scanner.finishRescan" : "scanner.addToInventory"]
        XCTAssertEqual(finish.label, replacing ? "Review Count" : "Add 2 Cards")
        let destination = app.buttons["scanner.inventoryLocation"]
        XCTAssertEqual(destination.value as? String, "Toploaders")
        tap(destination, app: app)
        tap(app.buttons["Binder"], app: app)
        if replacing { tap(app.buttons["Switch to Binder"], app: app) }
        confirmFixtureScan("Appended Show Card", expectedTotal: "1 card counted", app: app)
        XCTAssertEqual(finish.label, replacing ? "Review Count" : "Add 1 Card")
        XCTAssertEqual(destination.value as? String, "Binder")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
            "scanner.recentCard.", "Staged Show Card")).firstMatch.exists)

        tap(finish, app: app)
        if replacing {
            assertCountReview(missing: 0, added: 1, app: app)
            applyCount(in: app)
        }
        closeFinishedScanSummary(copies: 1, app: app)
        if replacing {
            XCTAssertTrue(app.buttons["postShow.resume"].waitForExistence(timeout: 5))
            leavePostShowCount(in: app)
            UITestInteraction.openInventorySettings(in: app)
        }
        assertContains("2 pending", element: app.buttons["showInventory.pendingList"])
        UITestInteraction.closeInventorySettings(in: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        selectInventoryScope("binder", in: app)
        XCTAssertTrue(inventory("Appended Show Card", app: app).waitForExistence(timeout: 5))
        UITestInteraction.openInventorySettings(in: app)
        XCTAssertFalse(app.buttons["showInventory.pendingList"].exists)
    }

    private func closeFinishedScanSummary(copies: Int, app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.navigationBars["Finished Scan"].waitForExistence(timeout: 8), file: file, line: line)
        let total = app.descendants(matching: .any)["priceTags.finishedScanSummary.copies"].firstMatch
        XCTAssertTrue(total.waitForExistence(timeout: 5), file: file, line: line)
        let labels = [total.label, total.value as? String ?? ""] + total.staticTexts.allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(labels.joined(separator: " ").split(whereSeparator: { !$0.isNumber }).contains(Substring(String(copies))),
                      "Expected \(copies) cards in this finished operation, received \(labels)", file: file, line: line)
        tap(app.buttons["priceTags.finishedScanSummary.close"], app: app, file: file, line: line)
    }

    private func openInventorySource(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        openInventoryAction("showInventory.importSnapshot", in: app, file: file, line: line)
        XCTAssertTrue(app.navigationBars["Scan Lists"].waitForExistence(timeout: 5), file: file, line: line)
        XCTAssertFalse(app.buttons["showInventory.clearAndRescan"].exists, file: file, line: line)
        XCTAssertFalse(app.buttons["postShow.start"].exists, file: file, line: line)
    }

    private func openPostShowCount(fromShow: Bool = false, in app: XCUIApplication,
                                   file: StaticString = #filePath, line: UInt = #line) {
        tap(app.buttons[fromShow ? "show.postShowCount" : "showInventory.check"], app: app, file: file, line: line)
        XCTAssertTrue(app.navigationBars["Post-Show Count"].waitForExistence(timeout: 5), file: file, line: line)
        assertContains("Toploaders", element: app.buttons["postShow.location"], file: file, line: line)
    }

    private func leavePostShowCount(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let bar = app.navigationBars["Post-Show Count"]
        XCTAssertTrue(bar.waitForExistence(timeout: 5), file: file, line: line)
        UITestInteraction.tapToolbar(bar.buttons.element(boundBy: 0), in: app, identifier: "navigation.back", file: file, line: line)
    }

    private func assertCountReview(missing: Int, added: Int, app: XCUIApplication,
                                   file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.descendants(matching: .any)["postShow.review"].firstMatch.waitForExistence(timeout: 5),
                      file: file, line: line)
        XCTAssertFalse(app.navigationBars["Finished Scan"].exists, file: file, line: line)
        assertContains(String(missing), element: app.descendants(matching: .any)["postShow.missing"].firstMatch,
                       file: file, line: line)
        assertContains(String(added), element: app.descendants(matching: .any)["postShow.added"].firstMatch,
                       file: file, line: line)
    }

    private enum CountAction { case replace, add }

    private func applyCount(_ action: CountAction = .replace, cancel: Bool = false, in app: XCUIApplication,
                            file: StaticString = #filePath, line: UInt = #line) {
        tap(app.buttons[action == .add ? "postShow.add" : "postShow.apply"], app: app, file: file, line: line)
        let title = action == .add ? "Add to Inventory" : "Replace Inventory"
        let confirm = app.buttons[action == .add ? "postShow.confirmAdd" : "postShow.confirmApply"].firstMatch
        if !cancel, confirm.waitForExistence(timeout: 1) {
            XCTAssertEqual(confirm.label, title, file: file, line: line)
            confirm.tap()
            return
        }
        // SwiftUI can expose confirmation actions by title only.
        let response = cancel ? "Cancel" : title
        let alert = app.alerts.buttons[response].firstMatch
        let button = alert.waitForExistence(timeout: 1) ? alert : app.sheets.buttons[response].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5), file: file, line: line)
        button.tap()
    }

    private func scanSourceRow(_ name: String, app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "scanSource.row.", name)).firstMatch
    }

    private func confirmFixtureScan(_ name: String, expectedTotal: String, app: XCUIApplication,
                                     file: StaticString = #filePath, line: UInt = #line) {
        // A download preview cannot satisfy this assertion. Continue must reach
        // the actual scanner and confirm its deterministic mock recognition.
        XCTAssertTrue(app.navigationBars["Choose the Card"].waitForExistence(timeout: 10), file: file, line: line)
        XCTAssertFalse(app.buttons["downloadPreview.cancel"].exists, file: file, line: line)
        tap(app.buttons["scanReview.add.mock:" + name], app: app, file: file, line: line)
        let total = app.staticTexts["scanner.totals"]
        let updated = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label CONTAINS %@", expectedTotal),
                                                object: total)
        XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 8), .completed, file: file, line: line)
    }

    private func assertAdditiveScannerOpened(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        // A fresh simulator may show the scanner's database-download prompt.
        let cameraOrSetup = app.buttons.matching(NSPredicate(format: "identifier IN %@",
            ["scanner.addToInventory", "downloadPreview.cancel"])).firstMatch
        XCTAssertTrue(cameraOrSetup.waitForExistence(timeout: 10), file: file, line: line)
        XCTAssertFalse(app.buttons["scanner.finishRescan"].exists, file: file, line: line)
        XCTAssertFalse(app.buttons["Start Rescan"].exists, file: file, line: line)
    }

    func testSourceRescanCanDisableTagChecksAndCancelWithoutChangingStock() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        let stock = app.staticTexts["showInventory.quantity"]
        assertContains("3 copies available", element: stock)
        openInventorySource(app)
        UITestInteraction.tapToolbar(app.navigationBars["Scan Lists"].buttons.element(boundBy: 0), in: app)
        UITestInteraction.closeInventorySettings(in: app)
        openPostShowCount(in: app)
        tap(app.buttons["postShow.location"], app: app)
        let topLoaders = app.buttons["showInventory.location.topLoaders"]
        XCTAssertTrue(topLoaders.waitForExistence(timeout: 5))
        XCTAssertTrue(topLoaders.isSelected)
        XCTAssertFalse(app.buttons["showInventory.location.all"].exists)
        tap(topLoaders, app: app)

        let checkTags = app.switches["cardShowInventory.checkPriceTags"].firstMatch
        XCTAssertTrue(UITestInteraction.reveal(checkTags, in: app))
        XCTAssertEqual(checkTags.value as? String, "1", "Tag checking starts enabled")
        tap(checkTags, app: app)
        let optedOut = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "0"), object: checkTags)
        XCTAssertEqual(XCTWaiter.wait(for: [optedOut], timeout: 5), .completed)

        tap(app.buttons["postShow.start"], app: app)

        // The download-size gate can cover the scanner on a fresh install.
        // Cancel it without starting a database download or accessing a camera.
        let downloadCancel = app.buttons["downloadPreview.cancel"]
        if downloadCancel.waitForExistence(timeout: 3) {
            tap(downloadCancel, app: app)
        } else {
            let close = app.buttons["scanner.close"]
            XCTAssertTrue(close.waitForExistence(timeout: 5))
            if downloadCancel.isHittable {
                tap(downloadCancel, app: app)
            } else {
                XCTAssertEqual(close.label, "Cancel rescan")
                XCTAssertFalse(app.buttons["scanner.finishRescan"].isEnabled, "An empty count can only be cancelled")
                tap(close, app: app)
            }
        }

        XCTAssertTrue(app.navigationBars["Post-Show Count"].waitForExistence(timeout: 5))
        XCTAssertTrue(UITestInteraction.reveal(checkTags, in: app))
        XCTAssertEqual(checkTags.value as? String, "0", "Cancelling the rescan keeps the chosen preference")
        tap(checkTags, app: app)
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "1"), object: checkTags)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 5), .completed)
        leavePostShowCount(in: app)
        assertContains("3 copies available", element: stock)
    }

    func testOwnedScannedListEntersInventoryOnceWithoutChangingShowCash() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-offer-checkout-fixture", "--inventory-games-fixture"])
        defer { app.terminate() }
        assertStock("6", app: app)
        assertBalances(available: "$300.00", saved: "$0.00", app: app)
        tap(app.buttons["show.inventory"], app: app)
        UITestInteraction.openInventorySettings(in: app)
        tap(app.buttons["showInventory.game"], app: app)
        tap(app.buttons["Yu-Gi-Oh!"], app: app)
        UITestInteraction.closeInventorySettings(in: app)
        returnToShow(app: app)
        tap(app.buttons["showFixture.reviewOffer"], app: app)
        tap(app.buttons["list.addOwnedInventory"], app: app)
        tap(app.buttons["list.confirmAddOwnedInventory"], app: app)
        assertContains("1 card added to Unassigned", element: app.staticTexts["list.inventoryAdded"])
        assertContains("1 card", element: app.staticTexts["list.quantity"])
        assertContains("Added to Inventory", element: app.staticTexts["list.outcomeValue"])
        XCTAssertFalse(app.buttons["list.addOwnedInventory"].exists)
        assertContains("View Inventory", element: app.buttons["list.recordTransaction"])
        tap(app.buttons["list.recordTransaction"], app: app)
        assertContains("1 copy available", element: app.staticTexts["showInventory.quantity"])
        XCTAssertEqual(app.buttons["showInventory.chooseLocation"].value as? String, "Unassigned")
        UITestInteraction.openInventorySettings(in: app)
        XCTAssertTrue(app.buttons["showInventory.game"].label.contains("All Games") ||
                      (app.buttons["showInventory.game"].value as? String)?.contains("All Games") == true)
        UITestInteraction.closeInventorySettings(in: app)
        tap(inventory("Trade 5", app: app), app: app)
        openInventoryDetails(app: app)
        assertRevealedContains("Cost unknown", identifier: "inventory.cost", app: app)
        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        assertContains("7 copies in local stock", element: app.buttons["show.inventory"])
        assertBalances(available: "$300.00", saved: "$0.00", app: app)
        tap(app.buttons["show.inventory"], app: app)
        assertContains("2 copies available", element: app.staticTexts["showInventory.quantity"])
        UITestInteraction.openInventorySettings(in: app)
        XCTAssertTrue(app.buttons["showInventory.game"].label.contains("Yu-Gi-Oh!") ||
                      (app.buttons["showInventory.game"].value as? String)?.contains("Yu-Gi-Oh!") == true,
                      "Viewing newly added cards must not overwrite the remembered inventory game")
        returnToShow(app: app)
        tap(app.buttons["showFixture.reviewOffer"], app: app)
        XCTAssertFalse(app.buttons["list.addOwnedInventory"].exists)
        assertContains("View Inventory", element: app.buttons["list.recordTransaction"])
        assertContains("1 card", element: app.staticTexts["list.quantity"])
    }

    func testPurchasedCostAcquisitionReceiptPersistsAcrossRelaunch() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-cost-profit-ui-fixture"])
        defer { app.terminate() }
        tap(app.buttons["show.recordTransaction"], app: app)
        tap(app.buttons["showTransaction.kind.purchase"], app: app)
        tap(app.buttons["showTransaction.incomingList"], app: app)
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Profit Example")).firstMatch, app: app)
        let paid = app.buttons["showTransaction.editIncomingAmount"]
        reveal(paid, app: app)
        XCTAssertEqual(paid.value as? String, "Not entered")
        XCTAssertFalse(app.buttons["showTransaction.record"].isEnabled)
        tap(app.buttons["showTransaction.useCalculatedOffer"], app: app)
        XCTAssertEqual(paid.value as? String, "7", "The calculated offer is used only after an explicit choice")
        tap(app.buttons["showTransaction.record"], app: app)
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 5))
        assertBalances(available: "$293.00", saved: "$0.00", app: app)
        assertStock("4", app: app)

        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        let acquired = inventory("Profit Example", app: app)
        reveal(acquired, app: app)
        let inventoryID = String(acquired.identifier.dropFirst("showInventory.item.".count))
        XCTAssertNotNil(UUID(uuidString: inventoryID))
        tap(acquired, app: app)
        openInventoryDetails(app: app)
        assertRevealedContains("$7.00", identifier: "inventory.cost", app: app)
        let source = app.buttons["inventory.acquisitionReceipt"]
        reveal(source, app: app)
        assertContains("Purchase Receipt", element: source)
        tap(source, app: app)
        assertRevealedContains("$7.00", identifier: "showTransaction.receipt.paid", app: app)
        _ = UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        returnToResearch(app: app)

        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        assertBalances(available: "$293.00", saved: "$0.00", app: app)
        assertStock("4", app: app)
        tap(app.buttons["show.inventory"], app: app)
        tap(app.buttons["showInventory.item." + inventoryID], app: app)
        openInventoryDetails(app: app)
        assertRevealedContains("$7.00", identifier: "inventory.cost", app: app)
        tap(app.buttons["inventory.acquisitionReceipt"], app: app)
        assertRevealedContains("$7.00", identifier: "showTransaction.receipt.paid", app: app)
    }

    func testPurchasedCostQuickSaleProfitAndReceiptPersistAcrossRelaunch() {
        continueAfterFailure = false
        // The separate acquisition test exercises the purchase controls. This
        // fixture records that prerequisite through the real durable ledger.
        let app = launch(arguments: ["--show-cost-profit-ui-fixture", "--show-cost-profit-stage=purchased"])
        defer { app.terminate() }
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        let acquired = inventory("Profit Example", app: app)
        reveal(acquired, app: app)
        let inventoryID = String(acquired.identifier.dropFirst("showInventory.item.".count))
        XCTAssertNotNil(UUID(uuidString: inventoryID))
        tap(acquired, app: app)
        assertMarketResearch(app: app)
        tap(app.buttons["quickSell.sell"], app: app)
        assertCheckoutQuantity(1, app: app)
        reveal(app.buttons["showTransaction.editSaleAmount"], app: app)
        assertSaleAmount("Not entered", app: app)
        XCTAssertFalse(app.buttons["showTransaction.editSaleFee"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["showTransaction.preview.cost"].exists)
        tap(app.buttons["showTransaction.editSaleAmount"], app: app)
        enterSaleAmount("10", app: app); closeCashEditor(.done, app: app)
        assertSaleAmount("10", app: app)
        assertRevealedContains("+$6.50", identifier: "showTransaction.preview.buyingFundsChange", app: app)
        tap(app.buttons["showTransaction.record"], app: app)
        assertMarketResearch(app: app)
        XCTAssertFalse(app.buttons["quickSell.sell"].isEnabled)
        returnToShow(app: app)
        assertBalances(available: "$299.50", saved: "$3.50", app: app)
        assertStock("3", app: app)
        assertProfit(sales: "$10.00", fees: "$0.00", cost: "$7.00", knownProfit: "$3.00", app: app)

        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        assertBalances(available: "$299.50", saved: "$3.50", app: app)
        assertStock("3", app: app)
        assertProfit(sales: "$10.00", fees: "$0.00", cost: "$7.00", knownProfit: "$3.00", app: app)
        tap(app.buttons["show.history"], app: app)
        tap(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "showHistory.receipt.")).firstMatch, app: app)
        assertRevealedContains("$10.00", identifier: "showTransaction.receipt.received", app: app)
        assertRevealedContains("$7.00", identifier: "showTransaction.receipt.cost", app: app)
        assertRevealedContains("$0.00", identifier: "showTransaction.receipt.fees", app: app)
        assertRevealedContains("$3.00", identifier: "showTransaction.receipt.profit", app: app)
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Cards released")).firstMatch, app: app)
        tap(app.buttons["showTransaction.receipt.source." + inventoryID], app: app)
        assertRevealedContains("$7.00", identifier: "showTransaction.receipt.paid", app: app)
        _ = UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
    }

    func testPurchasedCostSaleAndPurchaseUndoRestoreBudgetInventoryAndProfit() {
        continueAfterFailure = false
        // Purchase and sale UI have their own scenarios. Seed their real receipts
        // once so this scenario can exercise both undo controls within its budget.
        let app = launch(arguments: ["--show-cost-profit-ui-fixture", "--show-cost-profit-stage=sold"])
        defer { app.terminate() }
        tap(app.buttons["show.history"], app: app)
        tap(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "showHistory.receipt.")).firstMatch, app: app)
        assertRevealedContains("$10.00", identifier: "showTransaction.receipt.received", app: app)
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Cards released")).firstMatch, app: app)
        let source = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "showTransaction.receipt.source.")).firstMatch
        reveal(source, app: app)
        let inventoryID = String(source.identifier.dropFirst("showTransaction.receipt.source.".count))
        XCTAssertNotNil(UUID(uuidString: inventoryID))
        undoTransaction(app: app)
        returnToShow(app: app)
        assertBalances(available: "$293.00", saved: "$0.00", app: app)
        assertStock("4", app: app)
        assertProfit(sales: "$0.00", fees: "$0.00", cost: "$0.00", knownProfit: "$0.00", app: app)

        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        tap(app.buttons["showInventory.item." + inventoryID], app: app)
        openInventoryDetails(app: app)
        assertRevealedContains("$7.00", identifier: "inventory.cost", app: app)
        tap(app.buttons["inventory.acquisitionReceipt"], app: app)
        undoTransaction(app: app)
        returnToShow(app: app)
        assertBalances(available: "$300.00", saved: "$0.00", app: app)
        assertStock("3", app: app)
        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        assertBalances(available: "$300.00", saved: "$0.00", app: app)
        assertStock("3", app: app)
    }

    func testLegacyCostZeroAndUnknownStayDistinctAndQuickSaleHasNoFee() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-cost-profit-ui-fixture"])
        defer { app.terminate() }
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        let row = inventory("Stock A", app: app)
        reveal(row, app: app)
        let inventoryID = String(row.identifier.dropFirst("showInventory.item.".count))
        tap(row, app: app)
        assertMarketResearch(app: app)
        tap(app.buttons["quickSell.sell"], app: app)
        assertCheckoutQuantity(1, app: app)
        XCTAssertFalse(app.buttons["showTransaction.editSaleFee"].exists)
        _ = UITestInteraction.tapToolbar(app.buttons["showTransaction.cancel"], in: app)
        assertMarketResearch(app: app)
        openInventoryDetails(app: app)
        assertRevealedContains("Cost unknown", identifier: "inventory.cost", app: app)
        tap(app.buttons["inventory.editCost"], app: app)
        enter("0", field: app.textFields["inventory.costAmount"], app: app)
        tap(app.buttons["inventory.saveCost"], app: app)
        assertRevealedContains("$0.00", identifier: "inventory.cost", app: app)
        returnToShow(app: app)
        assertBalances(available: "$300.00", saved: "$0.00", app: app)

        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        tap(app.buttons["show.inventory"], app: app)
        tap(app.buttons["showInventory.item." + inventoryID], app: app)
        openInventoryDetails(app: app)
        assertRevealedContains("$0.00", identifier: "inventory.cost", app: app)
        tap(app.buttons["inventory.editCost"], app: app)
        tap(app.buttons["inventory.clearCost"], app: app)
        assertRevealedContains("Cost unknown", identifier: "inventory.cost", app: app)
        returnToResearch(app: app)
        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        tap(app.buttons["show.inventory"], app: app)
        tap(app.buttons["showInventory.item." + inventoryID], app: app)
        openInventoryDetails(app: app)
        assertRevealedContains("Cost unknown", identifier: "inventory.cost", app: app)
    }

    func testUnknownCostQuickSaleProfitAndUndoPersistAcrossRelaunch() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-cost-profit-ui-fixture"])
        defer { app.terminate() }
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        let row = inventory("Stock A", app: app)
        reveal(row, app: app)
        let inventoryID = String(row.identifier.dropFirst("showInventory.item.".count))
        tap(row, app: app)
        openInventoryDetails(app: app)
        assertRevealedContains("Cost unknown", identifier: "inventory.cost", app: app)
        returnToResearch(app: app)
        tap(app.buttons["quickSell.sell"], app: app)
        assertCheckoutQuantity(1, app: app)
        reveal(app.buttons["showTransaction.editSaleAmount"], app: app)
        assertSaleAmount("Not entered", app: app)
        XCTAssertFalse(app.buttons["showTransaction.editSaleFee"].exists)
        tap(app.buttons["showTransaction.editSaleAmount"], app: app)
        enterSaleAmount("35", app: app); closeCashEditor(.done, app: app)
        assertSaleAmount("35", app: app)
        tap(app.buttons["showTransaction.record"], app: app)
        assertMarketResearch(app: app)
        XCTAssertTrue(app.buttons["quickSell.sell"].isEnabled, "One of the two legacy copies remains available")
        openInventoryDetails(app: app)
        assertRevealedContains("Cost unknown", identifier: "inventory.cost", app: app)
        returnToShow(app: app)
        assertBalances(available: "$322.75", saved: "$12.25", app: app)
        assertStock("2", app: app)
        assertProfit(sales: "$35.00", fees: "$0.00", cost: "$0.00", knownProfit: "$0.00", unknown: "1", app: app)

        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        assertBalances(available: "$322.75", saved: "$12.25", app: app)
        assertStock("2", app: app)
        assertProfit(sales: "$35.00", fees: "$0.00", cost: "$0.00", knownProfit: "$0.00", unknown: "1", app: app)
        tap(app.buttons["show.history"], app: app)
        tap(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "showHistory.receipt.")).firstMatch, app: app)
        assertRevealedContains("$35.00", identifier: "showTransaction.receipt.received", app: app)
        assertRevealedContains("Unknown", identifier: "showTransaction.receipt.cost", app: app)
        assertRevealedContains("$0.00", identifier: "showTransaction.receipt.fees", app: app)
        assertRevealedContains("Unknown", identifier: "showTransaction.receipt.profit", app: app)
        undoTransaction(app: app)
        returnToShow(app: app)
        assertBalances(available: "$300.00", saved: "$0.00", app: app)
        assertStock("3", app: app)
        tap(app.buttons["show.inventory"], app: app)
        tap(app.buttons["showInventory.item." + inventoryID], app: app)
        openInventoryDetails(app: app)
        assertRevealedContains("Cost unknown", identifier: "inventory.cost", app: app)
    }

    func testMixedLocationCheckoutPreservesCashAndImmediateUndoRestoresBothCopies() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-split-checkout-fixture"])
        defer { app.terminate() }

        tap(app.buttons["show.recordTransaction"], app: app)
        tap(app.buttons["showTransaction.selectInventory"], app: app)
        assertContains("All Inventory", element: app.buttons["showInventorySelection.location"])
        chooseCheckoutLocation("Binder", app: app)
        let first = stock("Stock A", app: app)
        reveal(first, app: app)
        let id = String(first.identifier.dropFirst("showTransaction.stock.".count))
        XCTAssertNotNil(UUID(uuidString: id))
        tap(first, app: app)
        tap(app.buttons["showInventorySelection.done"], app: app)
        assertRevealedContains("$35.00", identifier: "showTransaction.preview.outgoingMarket", app: app)
        tap(app.buttons["showTransaction.editSaleAmount"], app: app)
        enterSaleAmount("60", app: app)
        closeCashEditor(.done, app: app)

        // Editing the cart or changing the filter must preserve the agreed cash
        // and each physical copy, even though both have the same lot UUID.
        tap(app.buttons["showTransaction.selectInventory"], app: app)
        chooseCheckoutLocation("Toploaders", app: app)
        let other = app.buttons["showTransaction.stock." + id]
        XCTAssertTrue(other.waitForExistence(timeout: 5))
        XCTAssertFalse(other.isSelected)
        assertRevealedContains("1 hidden", identifier: "showInventorySelection.hiddenCount", app: app)
        tap(other, app: app)
        assertRevealedContains("2 selected", identifier: "showInventorySelection.selectedCount", app: app)
        tap(app.buttons["showInventorySelection.clear"], app: app)
        tap(app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@",
                                             "showInventorySelection.cancelClear", "Keep Cards")).firstMatch, app: app)
        assertRevealedContains("2 selected", identifier: "showInventorySelection.selectedCount", app: app)
        tap(app.buttons["showInventorySelection.done"], app: app)
        assertSaleAmount("60", app: app)
        assertRevealedContains("Cart changed", identifier: "showTransaction.cartChanged", app: app)
        assertRevealedContains("$70.00", identifier: "showTransaction.preview.outgoingMarket", app: app)
        assertRevealedContains("You receive", identifier: "showTransaction.preview.cash", app: app)
        assertRevealedContains("$60", identifier: "showTransaction.preview.cash", app: app)
        assertRevealedContains("+$39", identifier: "showTransaction.preview.buyingFundsChange", app: app)
        for location in ["topLoaders", "binder"] {
            assertRevealedContains("1", identifier: "showTransaction.from." + location, app: app)
        }
        tap(app.buttons["showTransaction.record"], app: app)
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 5))
        tap(app.buttons["showTransaction.recentReceipt"], app: app)
        assertRevealedContains("$60.00", identifier: "showTransaction.receipt.received", app: app)
        tap(app.buttons["showTransaction.done"], app: app)
        tap(app.buttons["showTransaction.recentUndo"], app: app)
        tap(app.navigationBars["Undo Transaction?"].buttons["Cancel"], app: app)
        assertBalances(available: "$339.00", saved: "$21.00", app: app)
        assertStock("1", app: app)
        undoRecentTransaction(returningTo: "Show", app: app)
        assertBalances(available: "$300.00", saved: "$0.00", app: app)

        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        tap(app.buttons["show.inventory"], app: app)
        for (location, total) in [("binder", "1 copy available"), ("topLoaders", "2 copies available")] {
            selectInventoryScope(location, in: app)
            assertContains(total, element: app.staticTexts["showInventory.quantity"])
            assertContains("Qty 1", element: app.buttons["showInventory.item." + id])
        }
    }

    func testInventoryCheckoutCanAddAnotherLocationAndUndoInPlace() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-split-checkout-fixture"])
        defer { app.terminate() }
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        tap(app.buttons["showInventory.select"], app: app)
        tap(inventory("Stock B", app: app), app: app)
        tap(app.buttons["showInventory.recordTransaction"], app: app)
        tap(app.buttons["showTransaction.selectInventory"], app: app)
        assertContains("Toploaders", element: app.buttons["showInventorySelection.location"])
        chooseCheckoutLocation("Binder", app: app)
        tap(stock("Stock A", app: app), app: app)
        tap(app.buttons["showInventorySelection.done"], app: app)
        assertRevealedContains("$40.00", identifier: "showTransaction.preview.outgoingMarket", app: app)
        tap(app.buttons["showTransaction.editSaleAmount"], app: app)
        enterSaleAmount("40", app: app)
        closeCashEditor(.done, app: app)
        tap(app.buttons["showTransaction.record"], app: app)
        XCTAssertTrue(app.navigationBars["Show Inventory"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["showInventory.recordTransaction"].exists)
        XCTAssertFalse(inventory("Stock B", app: app).exists)
        undoRecentTransaction(returningTo: "Show Inventory", app: app)
        selectInventoryScope("topLoaders", in: app)
        assertContains("2 copies available", element: app.staticTexts["showInventory.quantity"])
        XCTAssertTrue(inventory("Stock B", app: app).waitForExistence(timeout: 5))
        selectInventoryScope("binder", in: app)
        assertContains("1 copy available", element: app.staticTexts["showInventory.quantity"])
        XCTAssertTrue(inventory("Stock A", app: app).waitForExistence(timeout: 5))
        returnToShow(app: app)
        assertBalances(available: "$300.00", saved: "$0.00", app: app)
    }

    func testPurchaseMovesOnlyIncomingStockAndImmediateUndoReleasesTheList() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        tap(app.buttons["show.recordTransaction"], app: app)
        // Switching from a sale must never spend the outgoing cart or
        // silently use the sale agreement for a different transaction.
        tap(app.buttons["showTransaction.selectInventory"], app: app)
        tap(stock("Stock B", app: app), app: app)
        tap(app.buttons["showInventorySelection.done"], app: app)
        tap(app.buttons["showTransaction.editSaleAmount"], app: app)
        enterSaleAmount("5", app: app)
        closeCashEditor(.done, app: app)
        XCTAssertTrue(app.buttons["showTransaction.record"].isEnabled)
        tap(app.buttons["showTransaction.kind.purchase"], app: app)
        chooseIncomingList("Buy 14", app: app)
        tap(app.buttons["showTransaction.inventoryLocation"], app: app)
        tap(app.buttons["Binder"], app: app)
        XCTAssertFalse(app.buttons["showTransaction.selectInventory"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["showTransaction.preview.outgoingMarket"].exists)
        XCTAssertFalse(app.buttons["showTransaction.record"].isEnabled)
        tap(app.buttons["showTransaction.useCalculatedOffer"], app: app)
        assertRevealedContains("$20.00", identifier: "showTransaction.preview.incomingMarket", app: app)
        assertRevealedContains("You pay", identifier: "showTransaction.preview.cash", app: app)
        assertRevealedContains("$14", identifier: "showTransaction.preview.cash", app: app)
        tap(app.buttons["showTransaction.record"], app: app)
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 5))
        assertBalances(available: "$286.00", saved: "$0.00", app: app)
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("binder", in: app)
        assertContains("1 copy available", element: app.staticTexts["showInventory.quantity"])
        XCTAssertTrue(inventory("Buy 14", app: app).waitForExistence(timeout: 5))
        selectInventoryScope("topLoaders", in: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        returnToShow(app: app)
        undoRecentTransaction(returningTo: "Show", app: app)
        assertBalances(available: "$300.00", saved: "$0.00", app: app)
        assertContains("3 copies in local stock", element: app.buttons["show.inventory"])
        tap(app.buttons["show.recordTransaction"], app: app)
        tap(app.buttons["showTransaction.kind.purchase"], app: app)
        chooseIncomingList("Buy 14", app: app)
        tap(app.buttons["showTransaction.useCalculatedOffer"], app: app)
        XCTAssertTrue(app.buttons["showTransaction.record"].isEnabled, "An undone purchase releases its list")
        tap(app.buttons["showTransaction.cancel"], app: app)
        assertBalances(available: "$300.00", saved: "$0.00", app: app)
    }

    func testTradeCashDirectionsMatchAgreedTotalsAndUndoRestoresFunds() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        // Trade 32 has a $40 market reference and an agreed trade value of $32.
        // Trade receipts put all received cash in buying funds.
        for receive in [true, false] {
            tap(app.buttons["show.recordTransaction"], app: app)
            tap(app.buttons["showTransaction.kind.trade"], app: app)
            tap(app.buttons[receive ? "showTransaction.kind.tradeReceiveCash" : "showTransaction.kind.tradePayCustomer"], app: app)
            chooseIncomingList("Trade 32", app: app)
            tap(app.buttons["showTransaction.selectInventory"], app: app)
            tap(stock(receive ? "Stock A" : "Stock B", app: app), app: app)
            tap(app.buttons["showInventorySelection.done"], app: app)
            assertRevealedContains("$40.00", identifier: "showTransaction.preview.incomingMarket", app: app)
            assertRevealedContains(receive ? "$35.00" : "$5.00", identifier: "showTransaction.preview.outgoingMarket", app: app)
            assertRevealedContains("$32 in", identifier: "showTransaction.preview.agreed", app: app)
            assertRevealedContains(receive ? "$35 out" : "$5 out", identifier: "showTransaction.preview.agreed", app: app)
            assertRevealedContains(receive ? "You receive" : "You pay", identifier: "showTransaction.preview.cash", app: app)
            assertRevealedContains(receive ? "$3" : "$27", identifier: "showTransaction.preview.cash", app: app)
            tap(app.buttons["showTransaction.record"], app: app)
            XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 5))
            assertBalances(available: receive ? "$303.00" : "$273.00", saved: "$0.00", app: app)
            assertStock("3", app: app)
            undoRecentTransaction(returningTo: "Show", app: app)
            assertBalances(available: "$300.00", saved: "$0.00", app: app)
            assertStock("3", app: app)
        }
    }

    func testMultiCardSaleAndUndoPersistInventoryAndBudgetAcrossRelaunch() throws {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        assertStock("3", app: app)
        tap(app.buttons["show.recordTransaction"], app: app)
        tap(app.buttons["showTransaction.selectInventory"], app: app)
        let stock = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "showTransaction.stock."))
        XCTAssertEqual(stock.count, 2)
        let selected = stock.allElementsBoundByIndex
        for row in selected { tap(row, app: app) }
        tap(app.buttons["showInventorySelection.done"], app: app)
        assertSaleAmount("Not entered", app: app)
        tap(app.buttons["showTransaction.editSaleAmount"], app: app)
        enterSaleAmount("100", app: app)
        closeCashEditor(.done, app: app)
        assertSaleAmount("100", app: app)
        tap(app.buttons["showTransaction.record"], app: app)
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 5))
        assertBalances(available: "$365.00", saved: "$35.00", app: app)
        assertStock("1", app: app)
        app.terminate(); app.launch()
        assertBalances(available: "$365.00", saved: "$35.00", app: app)
        assertStock("1", app: app)
        tap(app.buttons["show.history"], app: app)
        let receipt = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "showHistory.receipt.")).firstMatch
        tap(receipt, app: app)
        tap(app.buttons["showTransaction.undo"], app: app)
        tap(app.buttons["showTransaction.confirmUndo"], app: app)
        XCTAssertTrue(app.descendants(matching: .any)["showTransaction.undone"].waitForExistence(timeout: 5))
        app.terminate(); app.launch()
        assertBalances(available: "$300.00", saved: "$0.00", app: app)
        assertStock("3", app: app)
    }

    func testEvenTradeRequiresExplicitConcessionAndKeepsCashAtZero() throws {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        tap(app.buttons["show.recordTransaction"], app: app)
        tap(app.buttons["showTransaction.kind.trade"], app: app)
        tap(app.buttons["showTransaction.incomingList"], app: app)
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Trade 32")).firstMatch, app: app)
        tap(app.buttons["showTransaction.selectInventory"], app: app)
        let stockA = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@", "showTransaction.stock.", "Stock A")).firstMatch
        tap(stockA, app: app)
        tap(app.buttons["showInventorySelection.done"], app: app)
        let makeEven = app.buttons["showTransaction.makeEven"]
        guard UITestInteraction.reveal(makeEven, in: app) else { return }
        tap(makeEven, app: app)
        XCTAssertTrue(app.buttons["showTransaction.record"].isEnabled)
        XCTAssertFalse(app.descendants(matching: .any)["showTransaction.preview.paid"].exists)
        tap(app.buttons["showTransaction.record"], app: app)
        assertBalances(available: "$300.00", saved: "$0.00", app: app)
        tap(app.buttons["show.history"], app: app)
        tap(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "showHistory.receipt.")).firstMatch, app: app)
        assertRevealedContains("$0.00", identifier: "showTransaction.receipt.paid", app: app)
        assertRevealedContains("$0.00", identifier: "showTransaction.receipt.received", app: app)
        let concession = app.descendants(matching: .any)["showTransaction.receipt.concession"]
        for _ in 0..<6 {
            if concession.exists && concession.isHittable { break }
            _ = UITestInteraction.scrollContent(in: app, towardTop: false)
        }
        assertContains("$3.00", element: concession)
    }

    func testInventorySearchSubmissionDismissesKeyboardAndReturnsToPinnedCheckout() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        tap(app.buttons["show.recordTransaction"], app: app)
        tap(app.buttons["showTransaction.selectInventory"], app: app)
        let search = app.searchFields.firstMatch
        tap(search, app: app); search.typeText("Stock A")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "Inventory search opens the keyboard before submission")
        guard UITestInteraction.submitSearch(in: app, doneIdentifier: "showInventorySelection.keyboardDone") else { return }
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.keyboards.firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
        XCTAssertEqual(search.value as? String, "Stock A")
        let stockA = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@", "showTransaction.stock.", "Stock A")).firstMatch
        tap(stockA, app: app)
        XCTAssertTrue(stockA.isSelected)
        // Review Cart stays reachable while the search filter is active.
        XCTAssertTrue(app.buttons["showInventorySelection.done"].isHittable)
        tap(app.buttons["showInventorySelection.done"], app: app)
        let record = app.buttons["showTransaction.record"]
        XCTAssertTrue(record.waitForExistence(timeout: 5)); XCTAssertTrue(record.isHittable); XCTAssertFalse(record.isEnabled)
        assertSaleAmount("Not entered", app: app)
        tap(app.buttons["showTransaction.editSaleAmount"], app: app)
        enterSaleAmount("35", app: app); closeCashEditor(.done, app: app)
        assertSaleAmount("35", app: app)
        XCTAssertTrue(record.isEnabled)
        // Checkout is pinned even when the form is scrolled to its final note.
        _ = UITestInteraction.scrollContent(in: app, towardTop: false); _ = UITestInteraction.scrollContent(in: app, towardTop: false)
        XCTAssertTrue(record.isHittable)
        _ = UITestInteraction.tapToolbar(app.buttons["showTransaction.cancel"], in: app)
        assertBalances(available: "$300.00", saved: "$0.00", app: app)
        assertStock("3", app: app)
    }

    func testInlineSaleCashStartsBlankAndRejectsChangeWithoutOpeningAnotherScreen() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        tap(app.buttons["show.recordTransaction"], app: app)
        tap(app.buttons["showTransaction.selectInventory"], app: app)
        tap(stock("Stock A", app: app), app: app)
        tap(app.buttons["showInventorySelection.done"], app: app)
        assertSaleAmount("Not entered", app: app)
        XCTAssertFalse(app.buttons["showTransaction.record"].isEnabled)

        tap(app.buttons["showTransaction.editSaleAmount"], app: app)
        XCTAssertTrue(app.navigationBars["Record Sale"].exists, "Cash edits stay in the transaction screen")
        XCTAssertFalse(app.navigationBars["Sale Amount"].exists)
        assertBlankCashField("sale", app: app)
        let done = app.buttons["showTransaction.cashEditor.done"]
        XCTAssertFalse(done.isEnabled)
        enterSaleAmount("34.50", app: app)
        XCTAssertFalse(done.isEnabled, "Actual show cash accepts whole dollars only")
        enterSaleAmount("1.234", app: app)
        XCTAssertFalse(done.isEnabled)
        closeCashEditor(.cancel, app: app)
        assertSaleAmount("Not entered", app: app)
        XCTAssertFalse(app.buttons["showTransaction.record"].isEnabled)

        tap(app.buttons["showTransaction.editSaleAmount"], app: app)
        assertBlankCashField("sale", app: app)
        enterSaleAmount("35", app: app); closeCashEditor(.done, app: app)
        assertSaleAmount("35", app: app)
        XCTAssertTrue(app.buttons["showTransaction.record"].isEnabled)
        tap(app.buttons["showTransaction.editSaleAmount"], app: app)
        assertBlankCashField("sale", app: app)
        enterSaleAmount("32", app: app); closeCashEditor(.cancel, app: app)
        assertSaleAmount("35", app: app)
        _ = UITestInteraction.tapToolbar(app.buttons["showTransaction.cancel"], in: app)
        assertBalances(available: "$300.00", saved: "$0.00", app: app)
        assertStock("3", app: app)
    }

    func testRepeatedInlineSaleCashReplacesTheAmountAndKeepsItWhenCardsChange() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        tap(app.buttons["show.recordTransaction"], app: app)
        tap(app.buttons["showTransaction.selectInventory"], app: app)
        tap(stock("Stock A", app: app), app: app)
        tap(stock("Stock B", app: app), app: app)
        tap(app.buttons["showInventorySelection.done"], app: app)
        assertSaleAmount("Not entered", app: app)

        for input in ["36", "32"] {
            tap(app.buttons["showTransaction.editSaleAmount"], app: app)
            assertBlankCashField("sale", app: app)
            enterSaleAmount(input, app: app); closeCashEditor(.done, app: app)
            assertSaleAmount(input, app: app)
            XCTAssertTrue(app.buttons["showTransaction.record"].isHittable)
        }
        XCTAssertFalse(app.descendants(matching: .any)["showTransaction.preview.received"].exists)
        XCTAssertFalse(app.buttons["showTransaction.resetSaleTotal"].exists,
                       "Rounded market estimates do not become an assumed cash amount")
        tap(app.buttons["showTransaction.selectInventory"], app: app)
        tap(stock("Stock B", app: app), app: app)
        tap(app.buttons["showInventorySelection.done"], app: app)
        assertSaleAmount("32", app: app)
        XCTAssertTrue(app.buttons["showTransaction.record"].isEnabled)
        assertRevealedContains("+$20.80", identifier: "showTransaction.preview.buyingFundsChange", app: app)
        _ = UITestInteraction.tapToolbar(app.buttons["showTransaction.cancel"], in: app)
        assertBalances(available: "$300.00", saved: "$0.00", app: app)
        assertStock("3", app: app)
    }

    func testEditingIncomingListReturnsToSameDealWithoutRecordingAndKeepsNegotiatedAmount() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        tap(app.buttons["show.recordTransaction"], app: app)
        tap(app.buttons["showTransaction.kind.purchase"], app: app)
        tap(app.buttons["showTransaction.incomingList"], app: app)
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Buy 14")).firstMatch, app: app)
        tap(app.buttons["showTransaction.editIncomingAmount"], app: app)
        assertBlankCashField("incoming", app: app)
        enter("12", field: app.textFields["showTransaction.amount.incoming"], app: app)
        tap(app.buttons["showTransaction.incomingCashEditor.done"], app: app)
        tap(app.buttons["showTransaction.editIncomingList"], app: app)
        XCTAssertFalse(app.buttons["list.recordTransaction"].exists)
        let options = app.navigationBars.buttons["list.options"]
        XCTAssertTrue(options.waitForExistence(timeout: 5))
        _ = UITestInteraction.tapToolbar(options, in: app)
        tap(app.buttons["Rename"], app: app)
        let rename = app.alerts["Rename List"]
        XCTAssertTrue(rename.waitForExistence(timeout: 5))
        enter("Edited purchase", field: rename.textFields.firstMatch, app: app)
        tap(rename.buttons["Save"], app: app)
        tap(app.buttons["showTransaction.returnFromEdit"], app: app)
        assertRevealedContains("Your agreed total was kept", identifier: "showTransaction.incomingEditStatus", app: app)
        guard UITestInteraction.reveal(app.buttons["showTransaction.editIncomingAmount"], in: app,
                                       towardTopWhenMissing: true) else { return }
        XCTAssertEqual(app.buttons["showTransaction.editIncomingAmount"].value as? String, "12")
        XCTAssertTrue(app.buttons["showTransaction.record"].isHittable)
        _ = UITestInteraction.tapToolbar(app.buttons["showTransaction.cancel"], in: app)
        assertBalances(available: "$300.00", saved: "$0.00", app: app)
        assertStock("3", app: app)
    }

    func testSaleUsesEnteredCashRatherThanSelectedMarketTotal() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        tap(app.buttons["showInventory.select"], app: app)
        tap(inventory("Stock A", app: app), app: app)
        tap(inventory("Stock B", app: app), app: app)
        assertContains("$40.00", element: app.staticTexts["showInventory.selectedMarket"])
        tap(app.buttons["showInventory.recordTransaction"], app: app)
        assertSaleAmount("Not entered", app: app)
        let record = app.buttons["showTransaction.record"]
        XCTAssertFalse(record.isEnabled)
        tap(app.buttons["showTransaction.editSaleAmount"], app: app)
        enterSaleAmount("35", app: app)
        closeCashEditor(.done, app: app)
        assertRevealedContains("$40.00", identifier: "showTransaction.preview.outgoingMarket", app: app)
        assertRevealedContains("$35", identifier: "showTransaction.preview.cash", app: app)
        tap(record, app: app)
        assertContains("1 copy available", element: app.staticTexts["showInventory.quantity"])
        assertContains("Qty 1", element: inventory("Stock A", app: app))
        XCTAssertFalse(inventory("Stock B", app: app).exists)
        returnToShow(app: app)
        assertBalances(available: "$322.75", saved: "$12.25", app: app)
    }

    func testInventorySelectionAndConfirmationCartKeepStockUntilTheSaleIsRecorded() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        let action = app.buttons["showInventory.recordTransaction"]
        XCTAssertFalse(action.exists)
        tap(app.buttons["showInventory.select"], app: app)
        XCTAssertTrue(app.navigationBars["Show Inventory"].exists)
        XCTAssertFalse(action.isEnabled)
        let first = inventory("Stock A", app: app), second = inventory("Stock B", app: app)
        let firstID = String(first.identifier.dropFirst("showInventory.item.".count))
        let secondID = String(second.identifier.dropFirst("showInventory.item.".count))
        XCTAssertNotNil(UUID(uuidString: firstID)); XCTAssertNotNil(UUID(uuidString: secondID))
        tap(first, app: app); tap(second, app: app)
        XCTAssertTrue(first.isSelected); XCTAssertTrue(second.isSelected)
        let quantityID = "showInventory.selectionQuantity." + firstID
        let quantity = app.steppers[quantityID]
        let increment = quantity.buttons[quantityID + "-Increment"]
        guard UITestInteraction.reveal(increment, in: app,
            identifier: quantityID + "-Increment", towardTopWhenMissing: true) else { return }
        XCTAssertEqual(quantity.value as? String, "1 of 2 selected")
        tap(increment, app: app)
        XCTAssertEqual(quantity.value as? String, "2 of 2 selected")
        assertContains("$75.00", element: app.staticTexts["showInventory.selectedMarket"])
        assertContains("3 copies selected", element: app.staticTexts["showInventory.selectedQuantity"])
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        tap(action, app: app)
        XCTAssertTrue(app.navigationBars["Confirm Transaction"].waitForExistence(timeout: 5))
        for kind in ["sale", "trade"] {
            XCTAssertTrue(app.buttons["showTransaction.kind." + kind].isHittable)
        }
        XCTAssertFalse(app.buttons["showTransaction.kind.purchase"].exists)
        assertCheckoutQuantity(3, app: app)
        removeSelectedCard(firstID, app: app)
        assertCheckoutQuantity(1, app: app)
        _ = UITestInteraction.tapToolbar(app.buttons["showTransaction.cancel"], in: app)
        XCTAssertTrue(app.navigationBars["Show Inventory"].waitForExistence(timeout: 5))
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        assertContains("1 copy selected", element: app.staticTexts["showInventory.selectedQuantity"])
        XCTAssertFalse(first.isSelected); XCTAssertTrue(second.isSelected)
        XCTAssertTrue(action.isEnabled)

        tap(first, app: app)
        guard UITestInteraction.reveal(increment, in: app,
            identifier: quantityID + "-Increment", towardTopWhenMissing: true) else { return }
        XCTAssertEqual(quantity.value as? String, "1 of 2 selected")
        tap(increment, app: app)
        XCTAssertEqual(quantity.value as? String, "2 of 2 selected")
        assertContains("$75.00", element: app.staticTexts["showInventory.selectedMarket"])
        assertContains("3 copies selected", element: app.staticTexts["showInventory.selectedQuantity"])
        tap(action, app: app)
        assertCheckoutQuantity(3, app: app)
        tap(app.buttons["showTransaction.editSaleAmount"], app: app)
        enterSaleAmount("100", app: app); closeCashEditor(.done, app: app)
        let copiesID = "showTransaction.copies." + firstID
        tap(app.steppers[copiesID].buttons[copiesID + "-Decrement"], app: app)
        assertCheckoutQuantity(2, app: app)
        assertRevealedContains("$40.00", identifier: "showTransaction.preview.outgoingMarket", app: app)
        assertRevealedContains("$100", identifier: "showTransaction.preview.cash", app: app)
        removeSelectedCard(firstID, app: app)
        reveal(app.buttons["showTransaction.editSaleAmount"], app: app)
        assertSaleAmount("100", app: app)
        tap(app.buttons["showTransaction.selectInventory"], app: app)
        let availableFirst = app.buttons["showTransaction.stock." + firstID]
        assertContains("2 available", element: availableFirst)
        XCTAssertTrue(app.buttons["showTransaction.stock." + secondID].isSelected)
        tap(availableFirst, app: app)
        tap(app.buttons["showInventorySelection.done"], app: app)
        assertCheckoutQuantity(2, app: app)
        reveal(app.buttons["showTransaction.editSaleAmount"], app: app)
        assertSaleAmount("100", app: app)
        for inventoryID in [firstID, secondID] {
            let selected = app.descendants(matching: .any).matching(identifier: "showTransaction.selectedCard." + inventoryID).firstMatch
            reveal(selected, app: app)
            XCTAssertTrue(selected.exists)
        }
        tap(app.buttons["showTransaction.record"], app: app)
        XCTAssertTrue(app.navigationBars["Show Inventory"].waitForExistence(timeout: 5))
        assertContains("1 copy available", element: app.staticTexts["showInventory.quantity"])
        XCTAssertFalse(action.exists)
        XCTAssertFalse(app.staticTexts["showInventory.selectedQuantity"].exists)
        XCTAssertFalse(app.buttons["showInventory.item." + secondID].exists)

        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        assertStock("1", app: app)
        assertBalances(available: "$365.00", saved: "$35.00", app: app)
        tap(app.buttons["show.inventory"], app: app)
        assertContains("Qty 1", element: app.buttons["showInventory.item." + firstID])
        XCTAssertFalse(app.buttons["showInventory.item." + secondID].exists)
    }

    func testOfferCheckoutUsesTheSelectedListAndExplicitWholeDollarCashWithoutChangingReferences() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-offer-checkout-fixture"])
        defer { app.terminate() }
        tap(app.buttons["showFixture.reviewOffer"], app: app)
        XCTAssertTrue(app.navigationBars["Review & Offer"].waitForExistence(timeout: 5))
        assertContains("1 card", element: app.staticTexts["list.quantity"])
        XCTAssertTrue(app.staticTexts["$6.25 market"].exists)
        tap(app.segmentedControls["list.section"].buttons["Offer"], app: app)
        tap(app.buttons["list.recordTransaction"], app: app)
        XCTAssertTrue(app.navigationBars["Confirm Transaction"].waitForExistence(timeout: 5))
        for identifier in ["kind.purchase", "kind.trade", "incomingList", "editIncomingList", "reloadIncoming"] {
            XCTAssertFalse(app.buttons["showTransaction." + identifier].exists)
        }
        XCTAssertFalse(app.staticTexts["Transaction preview"].exists)
        let amount = app.buttons["showTransaction.editOfferCashAmount"]
        guard amount.waitForExistence(timeout: 5) else {
            XCTFail("Offer checkout must present its selected-list cash controls on the first opening")
            return
        }
        XCTAssertFalse(app.buttons["showTransaction.editIncomingAmount"].exists,
                       "The offered list must not fall back to the general purchase form")
        XCTAssertEqual(amount.value as? String, "Not entered")
        XCTAssertFalse(app.buttons["showTransaction.record"].isEnabled)
        let calculated = app.buttons["showTransaction.useCalculatedOffer"]
        assertContains("Use rounded offer", element: calculated)
        assertContains("$4", element: calculated)
        XCTAssertFalse(calculated.label.contains(".00"), "The suggested cash offer displays whole dollars")
        let card = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "showTransaction.incomingCard.")).firstMatch
        reveal(card, app: app)
        assertContains("Market reference", element: card)
        assertContains("$6.25", element: card)

        tap(calculated, app: app)
        XCTAssertEqual(amount.value as? String, "4", "The $4.375 offer rounds to the nearest whole dollar only when selected")
        assertRevealedContains("-$4", identifier: "showTransaction.preview.buyingFundsChange", app: app)
        tap(amount, app: app)
        assertBlankCashField("offerCash", app: app)
        enter("5", field: app.textFields["showTransaction.amount.offerCash"], app: app)
        tap(app.buttons["showTransaction.offerCashEditor.done"], app: app)
        XCTAssertEqual(amount.value as? String, "5")
        assertContains("$5.00", element: app.buttons["showTransaction.record"])
        assertRevealedContains("$6.25", identifier: "showTransaction.preview.incomingMarket", app: app)
        reveal(card, app: app)
        assertContains("Acquisition cost", element: card)
        assertContains("$5.00", element: card)
        assertContains("$6.25", element: card)
        assertRevealedContains("-$5", identifier: "showTransaction.preview.buyingFundsChange", app: app)
        tap(app.buttons["showTransaction.record"], app: app)
        XCTAssertTrue(app.navigationBars["Review & Offer"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["list.recordTransaction"].label, "View Transaction")
        assertContains("1 card", element: app.staticTexts["list.quantity"])
        XCTAssertTrue(app.staticTexts["$6.25 market"].exists, "Recording keeps the original list quantities and market reference")
        tap(app.buttons["list.recordTransaction"], app: app)
        assertRevealedContains("$5.00", identifier: "showTransaction.receipt.paid", app: app)
        assertRevealedContains("Toploaders", identifier: "showTransaction.receipt.inventoryLocation", app: app)
        tap(app.buttons["showTransaction.undo"], app: app)
        tap(app.navigationBars["Undo Transaction?"].buttons["Cancel"], app: app)
        assertRevealedContains("$5.00", identifier: "showTransaction.receipt.paid", app: app)
        tap(app.buttons["showTransaction.done"], app: app)
        returnToShow(app: app)
        assertStock("4", app: app)
        assertBalances(available: "$295.00", saved: "$0.00", app: app)

        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        assertStock("4", app: app)
        assertBalances(available: "$295.00", saved: "$0.00", app: app)
        tap(app.buttons["show.inventory"], app: app)
        selectInventoryScope("topLoaders", in: app)
        tap(inventory("Trade 5", app: app), app: app)
        openInventoryDetails(app: app)
        assertRevealedContains("$5.00", identifier: "inventory.cost", app: app)
        assertRevealedContains("Acquired locally", identifier: "inventory.origin", app: app)
    }

    func testLongOfferCheckoutKeepsCashEntryImmediatelyReachableAndRecordFixedWhileCardsScroll() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-offer-checkout-fixture", "--show-transactions-large-incoming"])
        defer { app.terminate() }
        tap(app.buttons["showFixture.reviewOffer"], app: app)
        XCTAssertTrue(app.navigationBars["Review & Offer"].waitForExistence(timeout: 5))
        assertContains("80 cards", element: app.staticTexts["list.quantity"])
        tap(app.buttons["list.recordTransaction"], app: app)
        XCTAssertTrue(app.navigationBars["Confirm Transaction"].waitForExistence(timeout: 5))
        let cash = app.buttons["showTransaction.editOfferCashAmount"]
        let calculated = app.buttons["showTransaction.useCalculatedOffer"]
        guard cash.waitForExistence(timeout: 5) else {
            XCTFail("Long-list checkout must retain the calculated offer context on the first opening")
            return
        }
        XCTAssertTrue(cash.isHittable, "Actual cash entry precedes the long selected-card list")
        XCTAssertTrue(calculated.isHittable, "The calculated offer is usable immediately without scrolling")
        XCTAssertEqual(cash.value as? String, "Not entered")
        let record = app.buttons["showTransaction.record"]
        XCTAssertTrue(record.isHittable); XCTAssertFalse(record.isEnabled)
        tap(calculated, app: app)
        XCTAssertEqual(cash.value as? String, "4")
        XCTAssertTrue(record.isEnabled)
        assertContains("$4.00", element: record)
        assertRevealedContains("$6.25", identifier: "showTransaction.preview.incomingMarket", app: app)
        let disclosure = app.descendants(matching: .any)["showTransaction.reviewIncoming"].firstMatch
        tap(disclosure, app: app)
        let firstCard = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "showTransaction.incomingCard.")).firstMatch
        reveal(firstCard, app: app)
        let recordY = record.frame.midY
        for _ in 0..<5 {
            _ = UITestInteraction.scrollContent(in: app, towardTop: false)
            XCTAssertTrue(record.isHittable)
            XCTAssertTrue(record.isEnabled)
            XCTAssertEqual(record.frame.midY, recordY, accuracy: 1)
        }
        _ = UITestInteraction.tapToolbar(app.buttons["showTransaction.cancel"], in: app)
        XCTAssertTrue(app.navigationBars["Review & Offer"].waitForExistence(timeout: 5))
        assertContains("80 cards", element: app.staticTexts["list.quantity"])
        XCTAssertEqual(app.buttons["list.recordTransaction"].label, "Record Transaction")
        returnToShow(app: app)
        assertStock("3", app: app)
        assertBalances(available: "$300.00", saved: "$0.00", app: app)
    }

    func testLargeIncomingListKeepsInventoryCheckoutAndReceiptActionsReachable() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-transactions-large-incoming"])
        defer { app.terminate() }
        tap(app.buttons["show.recordTransaction"], app: app)
        for kind in ["sale", "trade", "purchase"] {
            XCTAssertTrue(app.buttons["showTransaction.kind." + kind].isHittable)
        }
        tap(app.buttons["showTransaction.kind.trade"], app: app)
        for kind in ["tradeEven", "tradePayCustomer", "tradeReceiveCash"] {
            XCTAssertTrue(app.buttons["showTransaction.kind." + kind].isHittable)
        }
        tap(app.buttons["showTransaction.kind.purchase"], app: app)
        tap(app.buttons["showTransaction.incomingList"], app: app)
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Buy 14")).firstMatch, app: app)
        tap(app.buttons["showTransaction.useCalculatedOffer"], app: app)
        XCTAssertEqual(app.buttons["showTransaction.editIncomingAmount"].value as? String, "14")
        assertRevealedContains("80 cards · 80 rows", identifier: "showTransaction.incomingSummary", app: app)

        let incoming = app.descendants(matching: .any)["showTransaction.incomingCards"]
        reveal(incoming, app: app)
        XCTAssertTrue(incoming.exists)
        XCTAssertFalse(app.staticTexts["Market reference: $20.00 each"].exists,
                       "Incoming rows start collapsed so the agreed amount stays close to the list picker")
        tap(incoming, app: app)
        let firstIncomingPrice = app.staticTexts["Market reference: $20.00 each"]
        for _ in 0..<3 {
            if firstIncomingPrice.exists && firstIncomingPrice.isHittable { break }
            _ = UITestInteraction.scrollContent(in: app, towardTop: false)
        }
        XCTAssertTrue(firstIncomingPrice.isHittable)
        let record = app.buttons["showTransaction.record"]
        for _ in 0..<3 {
            _ = UITestInteraction.scrollContent(in: app, towardTop: false)
            XCTAssertTrue(record.isHittable)
            XCTAssertTrue(record.isEnabled)
        }
        tap(record, app: app)
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 5))
        tap(app.buttons["show.inventory"], app: app)
        let quantity = app.staticTexts["showInventory.quantity"]
        assertContains("83 copies available", element: quantity)
        let settings = app.buttons["showInventory.settings"]
        let select = app.buttons["showInventory.select"]
        for _ in 0..<3 {
            _ = UITestInteraction.scrollContent(in: app, towardTop: false)
            XCTAssertTrue(settings.isHittable)
            XCTAssertTrue(select.isHittable)
        }
        UITestInteraction.openInventorySettings(in: app)
        UITestInteraction.closeInventorySettings(in: app)
        returnToShow(app: app)
        tap(app.buttons["show.history"], app: app)
        tap(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "showHistory.receipt.")).firstMatch, app: app)
        let paid = app.descendants(matching: .any)["showTransaction.receipt.paid"]
        assertContains("$14.00", element: paid)
        XCTAssertTrue(paid.isHittable, "Receipt money is shown before the collapsed acquired cards")
        XCTAssertFalse(app.staticTexts["Market reference: $20.00 each"].exists)
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Cards acquired")).firstMatch, app: app)
        let undo = app.buttons["showTransaction.undo"]
        for _ in 0..<3 {
            _ = UITestInteraction.scrollContent(in: app, towardTop: false)
            XCTAssertTrue(undo.isHittable)
        }
        tap(undo, app: app)
        let confirm = app.buttons["showTransaction.confirmUndo"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        _ = UITestInteraction.scrollContent(in: app, towardTop: false)
        XCTAssertTrue(confirm.isHittable)
        tap(confirm, app: app)
        let undone = app.descendants(matching: .any)["showTransaction.undone"]
        for _ in 0..<6 {
            if undone.exists && undone.isHittable { break }
            _ = UITestInteraction.scrollContent(in: app, towardTop: true)
        }
        XCTAssertTrue(undone.waitForExistence(timeout: 5))
        _ = UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        _ = UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        assertStock("3", app: app)
    }

    private func assertCheckoutQuantity(_ count: Int, app: XCUIApplication,
                                        file: StaticString = #filePath, line: UInt = #line) {
        let edit = app.buttons["showTransaction.selectInventory"]
        guard UITestInteraction.reveal(edit, in: app, towardTopWhenMissing: true, file: file, line: line) else { return }
        XCTAssertEqual(edit.value as? String, String(count) + " selected", file: file, line: line)
    }
    private func chooseCheckoutLocation(_ title: String, app: XCUIApplication,
                                        file: StaticString = #filePath, line: UInt = #line) {
        let picker = app.buttons["showInventorySelection.location"]
        tap(picker, app: app, file: file, line: line)
        tap(app.buttons[title], app: app, file: file, line: line)
        assertContains(title, element: picker, file: file, line: line)
    }
    private func chooseIncomingList(_ name: String, app: XCUIApplication,
                                    file: StaticString = #filePath, line: UInt = #line) {
        tap(app.buttons["showTransaction.incomingList"], app: app, file: file, line: line)
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch,
            app: app, file: file, line: line)
    }
    private func undoRecentTransaction(returningTo title: String, app: XCUIApplication,
                                       file: StaticString = #filePath, line: UInt = #line) {
        let undo = app.buttons["showTransaction.recentUndo"]
        tap(undo, app: app, file: file, line: line)
        tap(app.buttons["showTransaction.confirmUndo"], app: app, file: file, line: line)
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 5), file: file, line: line)
        let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: undo)
        XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: 5), .completed, file: file, line: line)
    }
    private func removeSelectedCard(_ inventoryID: String, app: XCUIApplication,
                                    file: StaticString = #filePath, line: UInt = #line) {
        let row = app.descendants(matching: .any).matching(identifier: "showTransaction.selectedCard." + inventoryID).firstMatch
        reveal(row, app: app, file: file, line: line)
        row.swipeLeft()
        let remove = app.buttons["showTransaction.remove." + inventoryID]
        if remove.waitForExistence(timeout: 1) {
            tap(remove, app: app, file: file, line: line)
        }
        let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: row)
        XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: 5), .completed, file: file, line: line)
    }

    private func launch(arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] { app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path }
        app.launchArguments = ["-autoDatabaseUpdates", "NO", "-betaAutomaticIPAllowlist", "NO", "--show-transactions-ui-fixture", "--show-transactions-fixture-id=" + UUID().uuidString] + arguments
        app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        return app
    }
    private func assertBalances(available: String, saved: String, app: XCUIApplication) {
        tap(app.buttons["budget.summary"], app: app)
        assertContains(available, element: app.staticTexts["budget.available"])
        assertContains(saved, element: app.staticTexts["budget.saved"])
        _ = UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
    }
    private func assertStock(_ count: String, app: XCUIApplication) {
        tap(app.buttons["show.inventory"], app: app)
        assertContains(count + (count == "1" ? " copy" : " copies") + " available", element: app.staticTexts["showInventory.quantity"])
        _ = UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
    }
    private func assertSaleAmount(_ value: String, app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let row = app.buttons["showTransaction.editSaleAmount"]
        XCTAssertTrue(row.waitForExistence(timeout: 5), file: file, line: line)
        XCTAssertEqual(row.value as? String, value, file: file, line: line)
    }
    private func enterSaleAmount(_ value: String, app: XCUIApplication) {
        let field = app.textFields["showTransaction.amount.sale"]
        tap(field, app: app)
        if let existing = field.value as? String, existing != field.placeholderValue, !existing.isEmpty {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count))
        }
        if !value.isEmpty { field.typeText(value) }
    }
    private func assertBlankCashField(_ identifier: String, app: XCUIApplication,
                                      file: StaticString = #filePath, line: UInt = #line) {
        let field = app.textFields["showTransaction.amount." + identifier]
        XCTAssertTrue(field.waitForExistence(timeout: 5), file: file, line: line)
        let value = field.value as? String
        XCTAssertTrue(value == nil || value == "" || value == field.placeholderValue,
                      "Every edit starts with blank input; received \(value ?? "nil")", file: file, line: line)
    }
    private enum CashEditorAction: String { case done, cancel }
    private func closeCashEditor(_ action: CashEditorAction, app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        tap(app.buttons["showTransaction.cashEditor." + action.rawValue], app: app)
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                                object: app.buttons["showTransaction.cashEditor.done"])
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed, file: file, line: line)
    }
    private func stock(_ name: String, app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@", "showTransaction.stock.", name)).firstMatch
    }
    private func inventory(_ name: String, app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@", "showInventory.item.", name)).firstMatch
    }
    private func assertMarketResearch(app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.navigationBars["Card Research"].waitForExistence(timeout: 5), file: file, line: line)
        let market = app.segmentedControls["cardResearch.section"].buttons["Market"]
        XCTAssertTrue(market.waitForExistence(timeout: 5), file: file, line: line)
        XCTAssertTrue(market.isSelected, "Card taps open Market research directly", file: file, line: line)
        XCTAssertFalse(app.buttons["scanner.close"].exists, file: file, line: line)
    }
    private func openInventoryDetails(app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        assertMarketResearch(app: app, file: file, line: line)
        _ = UITestInteraction.tapToolbar(app.descendants(matching: .any).matching(identifier: "cardResearch.options").firstMatch,
                                         in: app, identifier: "cardResearch.options", file: file, line: line)
        tap(app.buttons["cardResearch.inventoryDetails"], app: app, file: file, line: line)
        XCTAssertTrue(app.navigationBars["Card Details"].waitForExistence(timeout: 5), file: file, line: line)
    }
    private func returnToResearch(app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.navigationBars["Card Details"].waitForExistence(timeout: 5), file: file, line: line)
        _ = UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app,
                                         identifier: "navigation.back", file: file, line: line)
        assertMarketResearch(app: app, file: file, line: line)
    }
    private func reveal(_ element: XCUIElement, app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        _ = UITestInteraction.reveal(element, in: app, file: file, line: line)
    }
    private func assertRevealedContains(_ value: String, identifier: String, app: XCUIApplication,
                                        file: StaticString = #filePath, line: UInt = #line) {
        let element = app.descendants(matching: .any)[identifier]
        _ = UITestInteraction.reveal(element, in: app, identifier: identifier, file: file, line: line)
        assertContains(value, element: element, file: file, line: line)
    }
    private func returnToShow(app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<4 {
            if app.navigationBars["Show"].exists { return }
            _ = UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        }
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 5), file: file, line: line)
    }
    private func undoTransaction(app: XCUIApplication) {
        tap(app.buttons["showTransaction.undo"], app: app)
        tap(app.buttons["showTransaction.confirmUndo"], app: app)
        for _ in 0..<6 {
            let undone = app.descendants(matching: .any)["showTransaction.undone"]
            if undone.exists && undone.isHittable { break }
            _ = UITestInteraction.scrollContent(in: app, towardTop: true)
        }
        assertRevealedContains("Undone", identifier: "showTransaction.undone", app: app)
    }
    private func assertProfit(sales: String, fees: String, cost: String, knownProfit: String,
                              unknown: String? = nil, app: XCUIApplication) {
        tap(app.buttons["show.profit"], app: app)
        assertRevealedContains(sales, identifier: "profit.sales", app: app)
        assertRevealedContains(fees, identifier: "profit.fees", app: app)
        assertRevealedContains(cost, identifier: "profit.cost", app: app)
        assertRevealedContains(knownProfit, identifier: "profit.knownProfit", app: app)
        if let unknown { assertRevealedContains(unknown, identifier: "profit.unknown", app: app) }
        _ = UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
    }
    private func assertContains(_ value: String, element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 5), file: file, line: line)
        let text = ([element.label, element.value as? String ?? ""] + element.staticTexts.allElementsBoundByIndex.map(\.label))
            .joined(separator: " ")
        XCTAssertTrue(text.contains(value), "Expected \(value), received \(text)", file: file, line: line)
    }
    private func enter(_ value: String, field: XCUIElement, app: XCUIApplication) {
        tap(field, app: app)
        if let existing = field.value as? String, existing != field.placeholderValue, !existing.isEmpty {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count))
        }
        field.typeText(value)
    }
    private func tap(_ element: XCUIElement, app: XCUIApplication,
                     file: StaticString = #filePath, line: UInt = #line) {
        _ = UITestInteraction.tap(element, in: app, file: file, line: line)
    }
}
