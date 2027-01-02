import XCTest

/// Exercise the same screens as the seller workflows, using fresh, local fixture stores.
/// Stop before applying stock changes, recording cash, reversing a receipt or sharing a file.
@MainActor final class ReviewShowUITests: XCTestCase {
    func testShowReadiness() {
        let app = launchShow(["-defaultGame", "Pokémon"])
        tap("show.readiness", in: app)
        XCTAssertTrue(app.navigationBars["Ready for Show"].waitForExistence(timeout: 5))
        expectRow("Pokémon", id: "showReady.game", in: app)
        expectRow("3 cards", id: "showReady.inventory", in: app)
        reviewCapture(app, "130-show-ready", "Check game, local inventory and show readiness")

        expectRow("Saved scans", id: "showReady.scans", in: app)
        expectRow("Label printer", id: "showReady.printer", in: app)
        expectRow("Market pricing", id: "showReady.pricing", in: app)
    }

    func testBudgetSetup() {
        let app = reviewLaunch(["--uitest-show-budget", "--budget-test-id", UUID().uuidString])
        tap("budget.setup", in: app)
        XCTAssertTrue(app.navigationBars["New Show Budget"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["budget.starting"].waitForExistence(timeout: 5))
        let create = app.buttons["budget.create"]
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        XCTAssertFalse(create.isEnabled)
        reviewCapture(app, "131-budget-setup", "Set starting cash and dates for a new show")

        enter("300", into: "budget.starting", in: app)
        UITestInteraction.tapToolbar(app.buttons["budget.keyboardDone"], in: app)
        XCTAssertTrue(app.descendants(matching: .any)["budget.startDate"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["budget.endDate"].exists)
        XCTAssertTrue(create.isEnabled)
    }

    func testBudgetAndCashEntry() {
        let app = reviewLaunch(["--uitest-show-budget", "--budget-test-id", UUID().uuidString,
                                "--budget-history-fixture"])
        XCTAssertTrue(app.navigationBars["Show Budget"].waitForExistence(timeout: 10))
        expect("$320.00", on: app.staticTexts["budget.available"])
        expect("$70.00", on: app.staticTexts["budget.saved"])
        reviewCapture(app, "132-budget-balance", "Compare buying funds, savings and cash on hand")

        expectRow("$390.00", id: "budget.cashOnHand", in: app)
        tap("budget.sell", in: app)
        XCTAssertTrue(app.navigationBars["Record Cash"].waitForExistence(timeout: 5))
        enter("200", into: "budget.amount", in: app)
        enter("10", into: "budget.fees", in: app)
        UITestInteraction.tapToolbar(app.buttons["budget.keyboardDone"], in: app)
        // The fixture reinvests 65% of gross sales, then subtracts the fee.
        expectRow("+$120.00", id: "budget.previewDelta", in: app)
        XCTAssertTrue(app.buttons["budget.record"].isEnabled)
        reviewCapture(app, "133-budget-cash", "Preview the buying funds from a sale with fees")
    }

    func testProfitAndReceipts() {
        let app = launchShow(["--show-cost-profit-ui-fixture", "--show-cost-profit-stage=sold"])
        tap("show.profit", in: app)
        let profit = app.navigationBars["Sales & Profit"]
        XCTAssertTrue(profit.waitForExistence(timeout: 5))
        expectRow("$10.00", id: "profit.sales", in: app)
        expectRow("$0.00", id: "profit.fees", in: app)
        expectRow("$7.00", id: "profit.cost", in: app)
        expectRow("$3.00", id: "profit.knownProfit", in: app)
        reviewCapture(app, "134-show-profit", "Compare sales with known cost and profit")

        UITestInteraction.tapToolbar(profit.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 5))
        tap("show.history", in: app)
        XCTAssertTrue(app.navigationBars["Transaction History"].waitForExistence(timeout: 5))
        let receipt = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "showHistory.receipt.")).firstMatch
        XCTAssertTrue(UITestInteraction.reveal(receipt, in: app))
        reviewCapture(app, "135-show-history", "Browse the purchase and sale in transaction history")

        UITestInteraction.tap(receipt, in: app)
        XCTAssertTrue(app.navigationBars["Transaction Receipt"].waitForExistence(timeout: 5))
        expectRow("$10.00", id: "showTransaction.receipt.received", in: app)
        expectRow("$7.00", id: "showTransaction.receipt.cost", in: app)
        expectRow("$3.00", id: "showTransaction.receipt.profit", in: app)
        XCTAssertTrue(app.buttons["showTransaction.undo"].isEnabled)
        reviewCapture(app, "136-sale-receipt", "Review the completed sale and its profit")

        tap("showTransaction.undo", in: app)
        let undo = app.navigationBars["Undo Transaction?"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["showTransaction.confirmUndo"].waitForExistence(timeout: 5))
        XCTAssertTrue(undo.buttons["Cancel"].exists)
        reviewCapture(app, "137-undo-preview", "Review the stock and cash reversal before confirming")
        UITestInteraction.tapToolbar(undo.buttons["Cancel"], in: app)
        expectClosed(undo)
        XCTAssertTrue(app.buttons["showTransaction.undo"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["showTransaction.undone"].exists)
    }

    func testTradeAndStockPicker() {
        let app = launchShow()
        tap("show.recordTransaction", in: app)
        tap("showTransaction.kind.trade", in: app)
        tap("showTransaction.kind.tradeReceiveCash", in: app)
        tap("showTransaction.incomingList", in: app)
        let incoming = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Trade 32")).firstMatch
        UITestInteraction.tap(incoming, in: app)
        tap("showTransaction.selectInventory", in: app)
        XCTAssertTrue(app.navigationBars["Select Inventory Cards"].waitForExistence(timeout: 5))
        let stock = stockRow("Stock A", prefix: "showTransaction.stock.", in: app)
        UITestInteraction.tap(stock, in: app)
        expectLabel("Review Cart", on: app.buttons["showInventorySelection.done"])
        XCTAssertTrue(stock.isSelected)
        reviewCapture(app, "138-trade-picker", "Select outgoing copies for a trade")

        tap("showInventorySelection.done", in: app)
        expectRow("$32 in", id: "showTransaction.preview.agreed", in: app)
        expectRow("$35 out", id: "showTransaction.preview.agreed", in: app)
        expectRow("You receive", id: "showTransaction.preview.cash", in: app)
        expectRow("$3", id: "showTransaction.preview.cash", in: app)
        XCTAssertTrue(app.buttons["showTransaction.record"].isEnabled)
        reviewCapture(app, "139-trade-review", "Check agreed values and cash due on a trade")
    }

    func testCombinedInventoryAndExport() {
        let app = launchShow(["--show-working-inventory-export-fixture"])
        tap("show.inventory", in: app)
        expectLabel("13 copies available", on: app.staticTexts["showInventory.quantity"])
        let shared = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "showInventory.combined.group.104.")).firstMatch
        XCTAssertTrue(UITestInteraction.reveal(shared, in: app))
        expect("Qty 8", on: shared)
        expect("Display case × 3", on: shared)
        expect("Trade box × 5", on: shared)
        reviewCapture(app, "140-inventory-combined", "Check how a card is split across locations")

        UITestInteraction.openInventorySettings(in: app)
        let game = app.descendants(matching: .any).matching(identifier: "showInventory.game").firstMatch
        XCTAssertTrue(UITestInteraction.reveal(game, in: app))
        reviewCapture(app, "141-inventory-settings", "Review inventory display and import options")

        tap("showInventory.exportLocation", in: app)
        XCTAssertTrue(app.navigationBars["Inventory to Export"].waitForExistence(timeout: 5))
        let tradeBox = app.buttons["showInventory.location.website:9002"]
        XCTAssertTrue(tradeBox.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["showInventory.location.all"].exists)
        reviewCapture(app, "142-export-location", "Choose a physical inventory for CSV export")

        UITestInteraction.tap(tradeBox, in: app)
        XCTAssertTrue(app.navigationBars["Export Trade box"].waitForExistence(timeout: 5))
        expectRow("Trade box", id: "showExport.physicalInventory", in: app)
        expectRow("6", id: "showExport.copies", in: app)
        reviewCapture(app, "143-export-preview", "Verify the six copies in the Trade box export")
    }

    func testSavedListIntake() {
        let app = launchShow(["--show-working-inventory-export-fixture"])
        tap("show.inventory", in: app)
        chooseInventory("website:9003", named: "Vintage", in: app)
        expectLabel("0 copies available", on: app.staticTexts["showInventory.quantity"])
        UITestInteraction.openInventoryAction("showInventory.fromList", in: app)
        XCTAssertTrue(app.navigationBars["Source from List"].waitForExistence(timeout: 5))
        let trade = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                                                     "showInventory.listAddSource.", "Trade 5")).firstMatch
        XCTAssertTrue(UITestInteraction.reveal(trade, in: app))
        reviewCapture(app, "144-intake-lists", "Choose a saved list to add to inventory")

        UITestInteraction.tap(trade, in: app)
        XCTAssertTrue(app.navigationBars["Add Saved List"].waitForExistence(timeout: 5))
        expectRow("Vintage", id: "showInventory.listAddReviewDestination", in: app)
        expectRow("1", id: "showInventory.listAddQuantity", in: app)
        XCTAssertTrue(app.buttons["showInventory.confirmListAdd"].isEnabled)
        reviewCapture(app, "145-intake-review", "Check the saved list, destination and copies to add")
    }

    func testManualInventoryCheck() {
        let app = launchShow()
        tap("show.inventory", in: app)
        chooseInventory("topLoaders", named: "Toploaders", in: app)
        tap("showInventory.check", in: app)
        XCTAssertTrue(app.navigationBars["Post-Show Count"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["postShow.start"].waitForExistence(timeout: 5))
        tap("postShow.options", in: app)
        tap("postShow.manual", in: app)
        tap("inventoryCheck.start", in: app)
        let current = app.staticTexts["inventoryCheck.current"]
        expectLabel("Stock A", on: current)
        XCTAssertTrue(app.buttons["inventoryCheck.setCount"].waitForExistence(timeout: 5))
        reviewCapture(app, "146-count-swipe", "Check a card with multiple copies in swipe mode")

        tap("inventoryCheck.setCount", in: app)
        XCTAssertTrue(app.navigationBars["Remaining Copies"].waitForExistence(timeout: 5))
        let quantity = app.textFields["inventoryCheck.quantity"]
        XCTAssertTrue(quantity.waitForExistence(timeout: 5))
        XCTAssertEqual(quantity.value as? String, "2")
        reviewCapture(app, "158-count-remaining", "Set the remaining quantity for a multi-copy card")
        tap("inventoryCheck.saveCount", in: app)
        expectLabel("Stock B", on: current)
        tap("inventoryCheck.missing", in: app)
        expectLabel("3 of 3 checked", on: app.staticTexts["inventoryCheck.progress"])
        UITestInteraction.tap(app.segmentedControls["inventoryCheck.mode"].buttons["Checklist"], in: app)
        expect("2 of 2 on hand", on: stockRow("Stock A", prefix: "inventoryCheck.row.", in: app))
        expect("0 of 1 on hand", on: stockRow("Stock B", prefix: "inventoryCheck.row.", in: app))
        reviewCapture(app, "147-count-checklist", "Compare counted and expected copies in the checklist")

        tap("inventoryCheck.review", in: app)
        expectLabel("2 kept · 1 missing", on: app.staticTexts["inventoryCheck.summary"])
        let unresolved = stockRow("Stock B", prefix: "inventoryCheck.decision.", in: app)
        XCTAssertTrue(UITestInteraction.reveal(unresolved, in: app))
        expect("1 of 1 missing", on: unresolved)
        XCTAssertFalse(app.buttons["inventoryCheck.apply"].exists)
        reviewCapture(app, "148-count-resolution", "Review the missing copy before changing stock")
    }

    func testWebsiteImportPreview() {
        // This fixture supplies its own Trade Case snapshot without a website session.
        let app = reviewLaunch(["--uitest-card-show-inventory"])
        let mode = app.segmentedControls["cardShowInventory.importMode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 10))
        XCTAssertTrue(mode.buttons["Merge"].isSelected)
        let refresh = app.buttons["cardShowInventory.refresh"]
        XCTAssertTrue(refresh.isHittable)
        reviewCapture(app, "149-import-mode", "Choose whether to merge or replace local stock")

        UITestInteraction.tap(mode.buttons["Replace"], in: app)
        UITestInteraction.tap(refresh, in: app)
        let preview = app.navigationBars["Review Inventory Import"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        expectRow("Trade Case (#9001)", id: "cardShowInventory.preview.destination", in: app)
        expectRow("Replace", id: "cardShowInventory.preview.mode", in: app)
        expectRow("0", id: "cardShowInventory.preview.before", in: app)
        expectRow("2", id: "cardShowInventory.preview.added", in: app)
        expectRow("2", id: "cardShowInventory.preview.after", in: app)
        reviewCapture(app, "150-import-preview", "Check the proposed changes from a website import")

        tap("cardShowInventory.preview.cancel", in: app)
        expectClosed(preview)
        XCTAssertFalse(app.buttons["cardShowInventory.open"].exists)
        XCTAssertFalse(app.staticTexts["cardShowInventory.quantity"].exists)
    }

    func testSavedPickListProgress() {
        let app = launchShow(["--show-pick-list-fixture", "--show-pick-list-guided-fixture"])
        createThreeLocationPlan(in: app)
        XCTAssertTrue(app.buttons["showPickList.start"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["6 planned copies across 3 locations"].exists)
        XCTAssertTrue(app.buttons["showPickList.editPlan"].isEnabled)
        reviewCapture(app, "151-pick-plan", "Review a saved plan before starting to pick")

        tap("showPickList.start", in: app)
        let location = app.staticTexts["showPickList.run.location"]
        expectLabel("Cabinet A", on: location)
        tap("showPickList.run.partial", in: app)
        XCTAssertTrue(app.navigationBars["Picked Quantity"].waitForExistence(timeout: 5))
        enter("2", into: "showPickList.quantityField", in: app)
        let save = app.buttons["showPickList.saveQuantity"]
        XCTAssertTrue(save.isEnabled)
        reviewCapture(app, "152-picked-quantity", "Enter a partial quantity for a three-copy pick")

        UITestInteraction.tapToolbar(save, in: app)
        expectLabel("2 picked · 1 to find", on: app.staticTexts["showPickList.run.targetCounts"])
        tap("showPickList.run.skip", in: app)
        expectLabel("Reserve B", on: location)
        tap("showPickList.run.chooseLocation", in: app)
        XCTAssertTrue(app.navigationBars["Pick From Location"].waitForExistence(timeout: 5))
        let shelf = app.buttons["showPickList.run.jump.8403"]
        XCTAssertTrue(shelf.waitForExistence(timeout: 5))
        expect("Shelf C", on: shelf)
        reviewCapture(app, "153-pick-switch", "Choose the next location with pending cards")

        shelf.tap()
        expectLabel("Shelf C", on: location)
        // Keep the same fixture directory but make even the fake provider unavailable.
        app.terminate()
        app.launchArguments.append("--show-pick-list-offline")
        app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        tap("show.pickLists", in: app)
        let saved = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "pickLists.open.")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        expect("2 of 6 copies picked", on: saved)
        reviewCapture(app, "154-saved-picks", "Locate a partially picked list after an offline relaunch")

        UITestInteraction.tap(saved, in: app)
        expectLabel("Shelf C", on: location)
        tap("showPickList.run.pick", in: app)
        expectLabel("Reserve B", on: location)
        tap("showPickList.run.missing", in: app)
        XCTAssertTrue(app.buttons["showPickList.run.finish"].waitForExistence(timeout: 5))
        expectRow("3", id: "showPickList.run.pickedCount", in: app)
        expectRow("1", id: "showPickList.run.skippedCount", in: app)
        expectRow("2", id: "showPickList.run.missingCount", in: app)
        reviewCapture(app, "155-pick-results", "Compare picked, skipped and missing copies before finishing")

        tap("showPickList.run.finish", in: app)
        expectRow("3 picked copies in 2 transfer rows", id: "showPickList.transfer.counts", in: app)
        expectRow(".csv", id: "showPickList.transfer.filename", in: app)
        XCTAssertTrue(UITestInteraction.reveal(app.buttons["showPickList.transfer.share"], in: app))
        XCTAssertTrue(app.buttons["showPickList.transfer.save"].isEnabled)
        reviewCapture(app, "156-pick-transfer", "Check the transfer CSV includes only the picked copies")

        tap("showPickList.run.review", in: app)
        let filters = app.segmentedControls["showPickList.filter"]
        XCTAssertTrue(filters.waitForExistence(timeout: 5))
        XCTAssertTrue(filters.buttons["To revisit"].isSelected)
        XCTAssertTrue(app.staticTexts["1 skipped"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["2 not in location"].waitForExistence(timeout: 5))
        reviewCapture(app, "157-pick-revisit", "Review skipped and missing copies by location")
        tap("showPickList.run.resume", in: app)
        // Both screens expose the progress total. Require the results view itself.
        expectClosed(filters)
        XCTAssertTrue(app.descendants(matching: .any)["showPickList.complete"].waitForExistence(timeout: 5))
        expectLabel("3 of 6 picked", on: app.staticTexts["showPickList.progress"])
    }

    func testShowRecordingDates() {
        let app = launchShow(["--show-recording-setup-fixture", "--inventory-games-fixture"])
        let record = app.buttons["show.recordTransaction"]
        XCTAssertFalse(record.isEnabled)
        tap("showRecording.chooseShow", in: app)
        tap("Upcoming show", in: app)
        let review = app.buttons["showRecording.reviewDates"]
        XCTAssertTrue(UITestInteraction.reveal(review, in: app))
        XCTAssertFalse(record.isEnabled, "The fixture's show starts next week")
        reviewCapture(app, "175-show-choice", "Explain why recording is unavailable for an upcoming show")

        tap("show.inventory", in: app)
        chooseInventory("topLoaders", named: "Toploaders", in: app)
        UITestInteraction.openInventorySettings(in: app)
        tap("showInventory.game", in: app)
        tap("Yu-Gi-Oh!", in: app)
        UITestInteraction.closeInventorySettings(in: app)
        let stock = app.staticTexts["showInventory.quantity"]
        expectLabel("2 copies available", on: stock)
        tap("showInventory.select", in: app)
        let row = stockRow("YGO Stock", prefix: "showInventory.item.", in: app)
        UITestInteraction.tap(row, in: app)
        let checkout = app.buttons["showInventory.recordTransaction"]
        XCTAssertTrue(row.isSelected)
        XCTAssertFalse(checkout.isEnabled)
        tap("showRecording.reviewDates", in: app)
        let dates = app.navigationBars["Review Show Dates"]
        XCTAssertTrue(dates.waitForExistence(timeout: 5))
        XCTAssertTrue(app.datePickers["budget.startDate"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.datePickers["budget.endDate"].exists)
        XCTAssertTrue(app.buttons["showRecording.saveDates"].isEnabled)
        reviewCapture(app, "176-show-dates", "Review show dates without losing the selected inventory")
        UITestInteraction.tapToolbar(dates.buttons["Cancel"], in: app)
        expectClosed(dates)
        expectLabel("2 copies available", on: stock)
        XCTAssertTrue(row.isSelected)
        XCTAssertFalse(checkout.isEnabled)
    }

    func testInventoryLotDetails() {
        let (app, lotID) = openSplitInventory()
        tap("showInventory.combined.lot." + lotID, in: app)
        tap("showInventory.combined.open." + lotID + ".binder", in: app)
        XCTAssertTrue(app.navigationBars["Inventory Lot"].waitForExistence(timeout: 5))
        expectRow("Binder", id: "showInventory.combined.detailLocation", in: app)
        XCTAssertTrue(app.buttons["showInventory.combined.browseLocation"].isEnabled)
        reviewCapture(app, "177-inventory-lot", "Inspect the binder copy of a lot split across locations")
        tap("showInventory.combined.browseLocation", in: app)
        expectLabel("1 copy available", on: app.staticTexts["showInventory.quantity"])
        XCTAssertTrue(app.buttons["showInventory.item." + lotID].waitForExistence(timeout: 5))
    }

    func testInventoryMovePreview() {
        let app = launchShow()
        tap("show.inventory", in: app)
        chooseInventory("topLoaders", named: "Toploaders", in: app)
        let stock = app.staticTexts["showInventory.quantity"]
        expectLabel("3 copies available", on: stock)
        let lot = stockRow("Stock A", prefix: "showInventory.item.", in: app)
        expect("Qty 2", on: lot)
        UITestInteraction.openInventoryAction("showInventory.moveCards", in: app)
        XCTAssertTrue(app.staticTexts["Choose a card to move."].waitForExistence(timeout: 5))
        UITestInteraction.tap(lot, in: app)
        let move = app.navigationBars["Move Cards"]
        XCTAssertTrue(move.waitForExistence(timeout: 5))
        let copies = app.textFields["showInventory.move.quantity"]
        XCTAssertTrue(copies.waitForExistence(timeout: 5))
        XCTAssertEqual(copies.value as? String, "1")
        XCTAssertTrue(app.descendants(matching: .any)["showInventory.move.destination"].exists)
        XCTAssertTrue(app.buttons["showInventory.move.confirm"].isEnabled)
        reviewCapture(app, "178-move-copies", "Choose a destination and quantity for a partial lot move")
        UITestInteraction.tapToolbar(move.buttons["Cancel"], in: app)
        expectClosed(move)
        expectLabel("3 copies available", on: stock)
        expect("Qty 2", on: lot)
    }

    func testInventoryDeletionPreview() {
        let (app, lotID) = openSplitInventory()
        tap("showInventory.select", in: app)
        tap("showInventory.group." + lotID, in: app)
        for location in ["topLoaders", "binder"] {
            let copy = app.buttons["showInventory.item." + lotID + "." + location]
            UITestInteraction.tap(copy, in: app)
            XCTAssertTrue(copy.isSelected)
        }
        let selected = app.staticTexts["showInventory.selectedQuantity"]
        expectLabel("2 copies selected", on: selected)
        XCTAssertFalse(app.buttons["showInventory.deleteSelected"].exists)
        tap("showInventory.selectionActions", in: app)
        tap("showInventory.deleteSelected", in: app)
        let deletion = app.navigationBars["Delete Copies"]
        XCTAssertTrue(deletion.waitForExistence(timeout: 5))
        expect("Delete 2 Copies", on: app.buttons["showInventory.confirmDeleteSelected"])
        let cancel = app.buttons["showInventory.cancelDeleteSelected"]
        XCTAssertTrue(cancel.isEnabled)
        reviewCapture(app, "179-delete-copies", "Check which copies would be removed from each location")
        UITestInteraction.tapToolbar(cancel, in: app)
        expectClosed(deletion)
        expectLabel("3 copies available", on: app.staticTexts["showInventory.quantity"])
        expectLabel("2 copies selected", on: selected)
    }

    // Stock A starts with one copy in Toploaders and one in the Binder.
    private func openSplitInventory() -> (XCUIApplication, String) {
        let app = launchShow(["--show-split-checkout-fixture"])
        tap("show.inventory", in: app)
        expectLabel("3 copies available", on: app.staticTexts["showInventory.quantity"])
        let prefix = "showInventory.combined.lot."
        let lot = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).firstMatch
        XCTAssertTrue(UITestInteraction.reveal(lot, in: app))
        expect("Stock A", on: lot)
        expect("Binder × 1", on: lot)
        expect("Toploaders × 1", on: lot)
        let id = String(lot.identifier.dropFirst(prefix.count))
        XCTAssertNotNil(UUID(uuidString: id))
        return (app, id)
    }

    private func createThreeLocationPlan(in app: XCUIApplication) {
        tap("show.pickLists", in: app)
        tap("pickLists.new", in: app)
        XCTAssertTrue(app.navigationBars["New Pick List"].waitForExistence(timeout: 5))
        tap("showPickList.builder.preview", in: app)
        let selection = app.staticTexts["showPickList.builder.selection"]
        expectLabel("0 copies selected in 0 stock rows", on: selection)
        expectRow("6 copies in 3 stock rows across 3 locations", id: "showPickList.builder.matches", in: app)

        // A SwiftUI list can report a row behind the pinned footer as hittable.
        let selectAll = app.buttons["showPickList.builder.selectAll"]
        XCTAssertTrue(UITestInteraction.reveal(selectAll, in: app))
        if selectAll.frame.midY >= selection.frame.minY - 10 {
            XCTAssertTrue(UITestInteraction.scrollContent(in: app, towardTop: false))
            XCTAssertTrue(UITestInteraction.reveal(selectAll, in: app))
        }
        XCTAssertLessThan(selectAll.frame.midY, selection.frame.minY)
        selectAll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        expectLabel("6 copies selected in 3 stock rows", on: selection)
        let review = app.buttons["showPickList.builder.reviewSelection"]
        XCTAssertTrue(review.isEnabled)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(review.frame))
        review.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        tap("showPickList.builder.destination", in: app)

        // Tap only the presented picker. Scrolling the view below can dismiss the sheet.
        let picker = app.navigationBars["Choose Show Destination"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        let destination = app.buttons["showPickList.builder.chooseDestination.8404"]
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"),
            object: destination)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(destination.frame))
        destination.tap()
        expectClosed(picker)
        expectLabel("6 copies to pick", on: app.staticTexts["showPickList.builder.confirmQuantity"])
        // The group calculation can finish after the confirmation footer appears.
        let create = app.buttons["showPickList.builder.create"]
        let enabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true"), object: create)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 10), .completed)
        UITestInteraction.tap(create, in: app)
    }

    private func launchShow(_ arguments: [String] = []) -> XCUIApplication {
        let app = reviewLaunch(["--show-transactions-ui-fixture",
                                "--show-transactions-fixture-id=" + UUID().uuidString] + arguments)
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        return app
    }

    // SwiftUI menus may expose the exact title instead of the assigned identifier.
    private func chooseInventory(_ id: String, named title: String, in app: XCUIApplication) {
        let picker = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ OR label == %@", "showInventory.chooseLocation", "Choose inventory")).firstMatch
        UITestInteraction.tap(picker, in: app, identifier: "showInventory.chooseLocation")
        let option = app.buttons.matching(NSPredicate(
            format: "identifier == %@ OR label == %@", "showInventory.location." + id, title)).firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        XCTAssertTrue(option.isEnabled)
        option.tap()
        let selected = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND value == %@", title), object: picker)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed)
    }

    private func tap(_ id: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        UITestInteraction.tap(app.buttons[id], in: app, file: file, line: line)
    }

    private func enter(_ value: String, into id: String, in app: XCUIApplication,
                       file: StaticString = #filePath, line: UInt = #line) {
        let field = app.textFields[id]
        guard UITestInteraction.tap(field, in: app, file: file, line: line) else { return }
        if let current = field.value as? String, current != field.placeholderValue, !current.isEmpty {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        field.typeText(value)
    }

    private func stockRow(_ name: String, prefix: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@",
                                         prefix, name)).firstMatch
    }

    private func expectRow(_ text: String, id: String, in app: XCUIApplication,
                           file: StaticString = #filePath, line: UInt = #line) {
        let row = app.descendants(matching: .any).matching(identifier: id).firstMatch
        guard UITestInteraction.reveal(row, in: app, identifier: id, file: file, line: line) else { return }
        expect(text, on: row, file: file, line: line)
    }

    private func expect(_ text: String, on element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        guard element.waitForExistence(timeout: 5) else {
            XCTFail("Missing element for \(text)", file: file, line: line)
            return
        }
        let labels = [element.label, element.value as? String ?? ""] + element.staticTexts.allElementsBoundByIndex.map(\.label)
        let actual = labels.joined(separator: " ")
        XCTAssertTrue(actual.contains(text), "Expected \(text), received \(actual)", file: file, line: line)
    }

    private func expectLabel(_ text: String, on element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let updated = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label CONTAINS %@", text),
                                               object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 6), .completed, "Expected \(text)", file: file, line: line)
    }

    private func expectClosed(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed, file: file, line: line)
    }
}
