import XCTest

/// Automatic printer discovery is disabled for these offline UI fixtures.
/// Queue files use the same isolated token as inventory and financial records.
@MainActor final class InventoryLabelsUITests: XCTestCase {
    private func openDesigner(in app: XCUIApplication) {
        XCTAssertTrue(app.tabBars.buttons["Settings"].waitForExistence(timeout: 10))
        UITestInteraction.tapToolbar(app.tabBars.buttons["Settings"], in: app)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        tap(app.buttons["settings.tagDesigner"], app: app)
        XCTAssertTrue(app.navigationBars["Price Tag Designer"].waitForExistence(timeout: 5))
    }

    private func launchTemplateEditor(starter: String) -> XCUIApplication {
        // Launch the real tab shell in a fresh seller profile. Reuse its UUID
        // across both launches so this checks the on-disk template library.
        let app = reviewLaunch([])
        XCTAssertTrue(app.buttons["betaSetup.skip"].waitForExistence(timeout: 10))
        UITestInteraction.tapToolbar(app.buttons["betaSetup.skip"], in: app)
        openDesigner(in: app)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "tagDesigner.edit.")).firstMatch.exists)
        tap(app.buttons["tagDesigner.new"], app: app)
        tap(app.buttons[starter], app: app)
        XCTAssertTrue(app.navigationBars["New Template"].waitForExistence(timeout: 5))
        return app
    }

    func testPriceTagDesignerSavesTemplate() {
        let app = launchTemplateEditor(starter: "tagDesigner.branded")
        let previewReady = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                                     object: app.buttons["tagDesigner.preview"])
        XCTAssertEqual(XCTWaiter.wait(for: [previewReady], timeout: 10), .completed)
        UITestInteraction.tapToolbar(app.buttons["tagDesigner.save"], in: app)
        let template = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "tagDesigner.edit.")).firstMatch
        assertContains("Logo & price", element: template)
        let savedID = template.identifier

        app.terminate()
        app.launch()
        openDesigner(in: app)
        assertContains("Logo & price", element: app.buttons[savedID])
        assertNoBluetoothPrompt(app: app)
    }

    func testSellerTemplateRequiresAnIdentifierAndRestoresIt() {
        let app = launchTemplateEditor(starter: "tagDesigner.seller")
        let save = app.buttons["tagDesigner.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        XCTAssertFalse(save.isEnabled, "A sample seller code must never print as real data")
        let seller = app.textFields["tagDesigner.text"]
        enter("WG", field: seller, app: app)
        UITestInteraction.tapToolbar(save, in: app)
        let template = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "tagDesigner.edit.")).firstMatch
        assertContains("Seller & condition", element: template)
        tap(template, app: app)
        XCTAssertTrue(app.navigationBars["Edit Template"].waitForExistence(timeout: 5))
        XCTAssertTrue(seller.waitForExistence(timeout: 5))
        XCTAssertEqual(seller.value as? String, "WG")
        assertNoBluetoothPrompt(app: app)
    }

    private func openSourceLabels(in app: XCUIApplication) -> (String, String, String, String) {
        openTopLoaderInventory(app: app)
        XCTAssertTrue(UITestInteraction.openInventorySettings(in: app))
        let inventorySource = app.buttons["showInventory.sourceFilter"]
        tap(inventorySource, app: app)
        tap(app.buttons["Label List B"], app: app)
        UITestInteraction.closeInventorySettings(in: app)
        assertContains("4 copies available", element: app.staticTexts["showInventory.quantity"])
        let onlyB = inventory("Only in List B", app: app)
        reveal(onlyB, app: app)
        let onlyBID = inventoryID(of: onlyB)
        let sharedB = inventory("Shared SKU", app: app)
        reveal(sharedB, app: app)
        assertContains("Qty 3", element: sharedB)
        let sharedBID = inventoryID(of: sharedB)

        XCTAssertTrue(UITestInteraction.openInventorySettings(in: app))
        tap(inventorySource, app: app)
        tap(app.buttons["Label List A"], app: app)
        UITestInteraction.closeInventorySettings(in: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        let changedA = inventory("Changed in List A", app: app)
        XCTAssertTrue(UITestInteraction.reveal(changedA, in: app, towardTopWhenMissing: true))
        let changedAID = inventoryID(of: changedA)
        let sharedA = inventory("Shared SKU", app: app)
        reveal(sharedA, app: app)
        assertContains("Qty 2", element: sharedA)
        let sharedAID = inventoryID(of: sharedA)
        XCTAssertNotEqual(sharedAID, sharedBID)

        XCTAssertTrue(UITestInteraction.openInventoryAction("showInventory.printSourceTags", in: app))
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
        assertContains("Toploaders", element: app.staticTexts["priceTags.inventoryLocation"])
        XCTAssertFalse(app.descendants(matching: .any)["priceTags.inventoryPicker"].firstMatch.exists)
        let selectedList = XCTNSPredicateExpectation(predicate: NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", "Label List A", "Label List A"),
            object: app.buttons["priceTags.source"])
        XCTAssertEqual(XCTWaiter.wait(for: [selectedList], timeout: 5), .completed)
        return (changedAID, sharedAID, sharedBID, onlyBID)
    }

    func testTagPreviewsKeepTheSelectedListAndItsExactCopies() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--inventory-label-source-scope-fixture"])
        defer { app.terminate() }
        let (changedAID, sharedAID, sharedBID, onlyBID) = openSourceLabels(in: app)

        tap(app.buttons["priceTags.unprinted"], app: app)
        assertScopedLabelPreview(total: 2, copies: [(sharedAID, 2)],
            excluded: [changedAID, sharedBID, onlyBID], app: app)
        tapVisibleLabelControl(app.buttons["labels.close"], screen: "Review Labels", app: app)

        tap(app.buttons["priceTags.changedOnly"], app: app)
        assertScopedLabelPreview(total: 1, copies: [(changedAID, 1)],
            excluded: [sharedAID, sharedBID, onlyBID], app: app)
        tapVisibleLabelControl(app.buttons["labels.close"], screen: "Review Labels", app: app)
        assertNoBluetoothPrompt(app: app)
    }

    func testSearchingSourceLabelsProtectsHiddenCopies() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--inventory-label-source-scope-fixture", "--label-print-progress-fixture=success"])
        defer { app.terminate() }
        let (changedAID, sharedAID, sharedBID, onlyBID) = openSourceLabels(in: app)
        tap(app.buttons["priceTags.changed"], app: app)
        assertScopedLabelPreview(total: 3, copies: [(changedAID, 1), (sharedAID, 2)],
            excluded: [sharedBID, onlyBID], app: app)
        backFromFocusedLabelScreen("Review Labels", app: app)
        XCTAssertTrue(app.buttons["labels.print"].isEnabled)
        let search = app.searchFields.firstMatch
        enterLabelValue("Changed in List A", field: search, screen: "Price Tags", app: app)
        guard UITestInteraction.submitSearch(in: app, doneIdentifier: "labels.selection.keyboardDone") else { return }
        let warning = app.descendants(matching: .any)["labels.hiddenSelection"].firstMatch
        assertContains("2 selected copies hidden", element: warning)
        XCTAssertFalse(app.buttons["labels.prepare"].isEnabled, "Hidden stock copies cannot enter the saved batch")
        XCTAssertFalse(app.buttons["labels.print"].isEnabled)
        XCTAssertFalse(app.buttons["labels.continueReview"].isEnabled)
        tap(app.buttons["labels.selectAll"], app: app)
        assertContains("1 label", element: app.staticTexts["labels.totalCount"])
        XCTAssertFalse(warning.exists)
        XCTAssertTrue(app.buttons["labels.print"].isEnabled)
        tap(app.buttons["labels.showAll"], app: app)
        assertScopedLabelPreview(total: 1, copies: [(changedAID, 1)],
            excluded: [sharedAID, sharedBID, onlyBID], app: app)
        assertNoBluetoothPrompt(app: app)
    }

    func testPrintFromListKeepsTheInventorySourceAndLocationFixed() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--inventory-label-source-scope-fixture", "--label-print-progress-fixture=success"])
        defer { app.terminate() }
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.lists"], app: app)
        let picker = app.navigationBars["Print From List"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        let listA = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Label List A")).firstMatch
        tap(listA, app: app)
        assertContains("Toploaders", element: app.staticTexts["priceTags.inventoryLocation"])
        let source = app.buttons["priceTags.source"]
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        XCTAssertTrue((source.label + " " + (source.value as? String ?? "")).contains("Label List A"))
        XCTAssertFalse(source.isEnabled)
        XCTAssertFalse(app.buttons["priceTags.inventoryPicker"].exists)
        XCTAssertFalse(app.buttons["priceTags.lists"].exists)

        // The other list has three copies of this very same SKU.
        tap(app.buttons["priceTags.unprinted"], app: app)
        assertInventoryReadyWithoutInteraction(price: "$8", labels: 2, app: app)
        tap(app.buttons["labels.close"], app: app)
        tap(app.buttons["priceTags.changedOnly"], app: app)
        assertInventoryReadyWithoutInteraction(price: "$7", labels: 1, app: app)
        tap(app.buttons["labels.print"], app: app)
        tap(app.buttons["labelProgress.fixtureConfirm"], app: app)
        tap(app.buttons["labelProgress.fixtureFinish"], app: app)
        assertPrintOrder([("Changed in List A", "$7.00")], app: app)
        tap(app.buttons["labelReceipt.done"], app: app)
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["priceTags.changedOnly"].exists)
        assertNoBluetoothPrompt(app: app)
    }

    func testUnaddedSavedListCanPreviewTagsWithoutEnteringInventory() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--show-offer-checkout-fixture"])
        defer { app.terminate() }

        let stock = app.buttons["show.inventory"]
        assertContains("3 copies in local stock", element: stock)
        tap(app.buttons["showFixture.reviewOffer"], app: app)
        XCTAssertTrue(app.navigationBars["Review & Offer"].waitForExistence(timeout: 5))
        tap(app.buttons["list.printPriceTags"], app: app)
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
        let count = app.staticTexts["savedListTags.count"]
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        XCTAssertEqual(count.label, "1 label")
        tap(app.buttons["savedListTags.connectPrinter"], app: app)
        XCTAssertTrue(app.navigationBars["Connect printer"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["labelPrinter.search"].exists)
        UITestInteraction.tapToolbar(app.buttons["labelPrinter.closeConnection"], in: app)
        XCTAssertTrue(app.buttons["savedListTags.connectPrinter"].waitForExistence(timeout: 5))
        XCTAssertEqual(count.label, "1 label")
        XCTAssertFalse(app.buttons["savedListTags.reviewQueue"].exists)
        let editPreview = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "savedListTags.editor.")).firstMatch
        reveal(editPreview, app: app)
        let cardTitle = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "savedListTags.card.")).firstMatch
        let savedCard = cardTitle.exists ? cardTitle : app.switches.matching(NSPredicate(
            format: "label BEGINSWITH %@", "Trade 5")).firstMatch
        assertContains("Trade 5", element: savedCard)
        tap(editPreview, app: app)
        let preview = app.images["labels.bitmapPreview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        reveal(preview, app: app)
        XCTAssertTrue(app.buttons["savedListTags.prepare"].isEnabled)
        XCTAssertFalse(app.navigationBars["Label Print Queue"].exists)
        tap(app.buttons["savedListTags.continueReview"], app: app)
        XCTAssertTrue(app.navigationBars["Preview"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.images["labels.bitmapPreview"].firstMatch.waitForExistence(timeout: 10))
        tap(app.buttons["savedListTags.backToTags"], app: app)
        XCTAssertTrue(app.buttons["savedListTags.prepare"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["savedListTags.reviewQueue"].exists, "Preview must not create a saved batch")

        backFromPrintScreen("Price Tags", app: app)
        XCTAssertTrue(app.buttons["list.addOwnedInventory"].waitForExistence(timeout: 5))
        backFromPrintScreen("Review & Offer", app: app)
        openTopLoaderInventory(app: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        XCTAssertFalse(inventory("Trade 5", app: app).exists)
        assertNoBluetoothPrompt(app: app)
    }

    func testSavedListSelectOnlyResultsProtectsHiddenCards() {
        continueAfterFailure = false
        // The source contains one priced row and 79 distinct extras.
        let app = launch(extraArguments: ["--show-transactions-large-incoming", "--label-print-progress-fixture=success"])
        defer { app.terminate() }
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.lists"], app: app)
        XCTAssertTrue(app.navigationBars["Print From List"].waitForExistence(timeout: 5))
        let trade = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                                                     "priceTags.list.", "Trade 5")).firstMatch
        tap(trade, app: app)
        let count = app.staticTexts["savedListTags.count"]
        let hidden = app.descendants(matching: .any)["savedListTags.hiddenSelection"].firstMatch
        let select = app.buttons["savedListTags.selectResults"]
        let showAll = app.buttons["savedListTags.showAll"]
        let save = app.buttons["savedListTags.prepare"]
        let printButton = app.buttons["savedListTags.print"]
        assertContains("80 labels", element: count)
        XCTAssertTrue(printButton.isEnabled)

        let search = app.searchFields.firstMatch
        enter("No such card", field: search, app: app)
        guard UITestInteraction.submitSearch(in: app, doneIdentifier: "savedListTags.keyboardDone") else { return }
        reveal(hidden, app: app)
        assertContains("80 selected copies hidden", element: hidden)
        XCTAssertFalse(printButton.isEnabled)
        XCTAssertFalse(save.isEnabled)
        XCTAssertFalse(app.buttons["savedListTags.continueReview"].isEnabled)
        tap(showAll, app: app)
        XCTAssertTrue(printButton.isEnabled, "Show All must restore the selection without needing a second Select All")

        enter("extra 79", field: search, app: app)
        guard UITestInteraction.submitSearch(in: app, doneIdentifier: "savedListTags.keyboardDone") else { return }
        reveal(hidden, app: app)
        assertContains("79 selected copies hidden", element: hidden)
        XCTAssertFalse(printButton.isEnabled)
        XCTAssertFalse(save.isEnabled)
        assertContains("Select Only Results", element: select)
        tap(select, app: app)
        let narrow = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "1 label"), object: count)
        XCTAssertEqual(XCTWaiter.wait(for: [narrow], timeout: 5), .completed)
        XCTAssertFalse(hidden.exists)
        XCTAssertTrue(printButton.isEnabled)
        tap(showAll, app: app)
        XCTAssertEqual(count.label, "1 label", "A cleared search must keep the narrowed batch")
        tap(save, app: app)
        assertContains("0/1 completed", element: app.staticTexts["labelQueue.progress"])
        assertContains("Trade 5 extra 79", element: firstEntryInForegroundQueue(app: app))
        XCTAssertTrue(app.buttons["labelQueue.print"].isEnabled)
        XCTAssertFalse(app.buttons["labelProgress.fixtureConfirm"].exists)
        assertNoBluetoothPrompt(app: app)
    }

    private func assertScopedLabelPreview(total: Int, copies: [(String, Int)], excluded: [String], app: XCUIApplication,
                                          file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.collectionViews["labels.configuration"].waitForExistence(timeout: 5), file: file, line: line)
        let count = app.staticTexts["labels.totalCount"]
        XCTAssertTrue(count.waitForExistence(timeout: 5), file: file, line: line)
        XCTAssertEqual(count.label, total == 1 ? "1 label" : "\(total) labels", file: file, line: line)
        tapVisibleLabelControl(app.buttons["labels.continueReview"], screen: "Price Tags", app: app, file: file, line: line)
        let review = app.collectionViews["labels.review"]
        XCTAssertTrue(review.waitForExistence(timeout: 5), file: file, line: line)
        for (id, quantity) in copies {
            let row = review.staticTexts["labels.review.copies." + id]
            revealInPrintList(row, list: review, file: file, line: line)
            let text = ([row.label, row.value as? String ?? ""] + row.staticTexts.allElementsBoundByIndex.map(\.label))
                .joined(separator: " ")
            let counts = text.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            XCTAssertTrue(counts.contains(quantity), "Expected \(quantity) copies, received \(text)", file: file, line: line)
        }
        for id in excluded {
            XCTAssertFalse(review.descendants(matching: .any)["labels.review.copies." + id].firstMatch.exists,
                           "Copies outside this action and list must stay out of the preview", file: file, line: line)
        }
        XCTAssertFalse(app.navigationBars["Label Print Queue"].exists, file: file, line: line)
    }

    func testReopenedFinishedScanPreviewsOnlyItsReplacementLabels() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--show-market-sticker-fixture", "--show-inventory-source-price-fixture"])
        defer { app.terminate() }

        openTopLoaderInventory(app: app)
        UITestInteraction.openInventoryAction("showInventory.pendingList", in: app)
        tap(app.buttons["scanSource.finish"], app: app)
        XCTAssertTrue(app.navigationBars["Finished Scan"].waitForExistence(timeout: 8))
        tap(app.buttons["priceTags.finishedScanSummary.close"], app: app)
        UITestInteraction.closeInventorySettings(in: app)
        let stagedID = inventoryID(of: inventory("Staged Show Card", app: app))
        let otherID = inventoryID(of: inventory("Stock A", app: app))

        app.terminate()
        app.launch()
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.finishedScans"], app: app)
        XCTAssertTrue(app.navigationBars["Finished Scans"].waitForExistence(timeout: 5))
        let history = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "priceTags.finishedScans."))
        let rescan = history.matching(NSPredicate(format: "label CONTAINS %@", "3 cards counted")).firstMatch
        tap(rescan, app: app)
        assertFinishedScanCount("keep", equals: 2, app: app)
        assertFinishedScanCount("pending", equals: 1, app: app)
        backFromPrintScreen("Finished Scan", app: app)

        tap(history.matching(NSPredicate(format: "label CONTAINS %@", "Fixture Show Scan")).firstMatch, app: app)
        assertFinishedScanCount("copies", equals: 1, app: app)
        assertFinishedScanCount("replace", equals: 1, app: app)
        assertFinishedScanCount("pending", equals: 1, app: app)
        tap(app.buttons["priceTags.previewRescanReplacements"], app: app)
        assertInventoryReadyWithoutInteraction(price: "$5", labels: 1, app: app)
        tapVisibleLabelControl(app.buttons["labels.continueReview"], screen: "Price Tags", app: app)
        assertContains("$5", element: app.descendants(matching: .any)["labels.review.price." + stagedID])
        assertContains("1", element: app.descendants(matching: .any)["labels.review.copies." + stagedID])
        XCTAssertFalse(app.descendants(matching: .any)["labels.review.price." + otherID].exists)
        assertNoBluetoothPrompt(app: app)
    }

    private func assertFinishedScanCount(_ field: String, equals expected: Int, app: XCUIApplication,
                                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.navigationBars["Finished Scan"].waitForExistence(timeout: 5), file: file, line: line)
        let row = app.descendants(matching: .any)["priceTags.finishedScanSummary." + field].firstMatch
        if !row.exists || !row.isHittable { UITestInteraction.reveal(row, in: app, file: file, line: line) }
        XCTAssertTrue(row.waitForExistence(timeout: 5), file: file, line: line)
        let text = ([row.label, row.value as? String ?? ""] + row.staticTexts.allElementsBoundByIndex.map(\.label))
            .joined(separator: " ")
        XCTAssertTrue(text.split(whereSeparator: { !$0.isNumber }).contains(Substring(String(expected))),
                      "Expected \(field) to be \(expected), received \(text)", file: file, line: line)
    }

    func testPriceChangedShowsOnlyMismatchedScannedCopiesAndKeepsPrintedPriceAtBoundary() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--show-market-sticker-fixture"])
        defer { app.terminate() }

        openTopLoaderInventory(app: app)
        let mixed = inventory("Stock A", app: app)
        let kept = inventory("Stock B", app: app)
        let mixedID = inventoryID(of: mixed), keptID = inventoryID(of: kept)
        assertContains("Qty 2", element: mixed)
        assertContains("Last printed: $6", element: kept)
        tap(kept, app: app)
        tapVisibleLabelControl(app.descendants(matching: .any).matching(identifier: "cardResearch.options").firstMatch,
                               screen: "Card Research", app: app)
        tapVisibleLabelControl(app.buttons["cardResearch.inventoryDetails"], screen: "Card Research", app: app)
        XCTAssertTrue(app.navigationBars["Card Details"].waitForExistence(timeout: 5))
        let printed = app.descendants(matching: .any)["inventory.lastPrintedTag"].firstMatch
        XCTAssertTrue(printed.waitForExistence(timeout: 5))
        let displayed = [printed.label, printed.value as? String ?? ""] + printed.staticTexts.allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(displayed.joined(separator: " ").contains("$6"), "Detail must show the scanned sticker over the older $8 record")
        backFromPrintScreen("Card Details", app: app)
        backFromPrintScreen("Card Research", app: app)
        backFromPrintScreen("Show Inventory", app: app)

        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.changed"], app: app)
        assertInventoryReadyWithoutInteraction(price: "$5", labels: 1, app: app)
        tapVisibleLabelControl(app.buttons["labels.continueReview"], screen: "Price Tags", app: app)
        assertContains("$5", element: app.descendants(matching: .any)["labels.review.price." + mixedID])
        assertContains("1", element: app.descendants(matching: .any)["labels.review.copies." + mixedID])
        XCTAssertFalse(app.descendants(matching: .any)["labels.review.price." + keptID].exists)
        assertNoBluetoothPrompt(app: app)
    }

    func testGameFilterCarriesFromInventoryIntoPrintedLabelBatch() {
        continueAfterFailure = false
        let app = launch(mixedGames: true)
        defer { app.terminate() }
        openTopLoaderInventory(app: app)
        let inventoryList = app.collectionViews["showInventory.screen"]
        XCTAssertTrue(inventoryList.waitForExistence(timeout: 5))
        assertContains("6 copies available", element: app.staticTexts["showInventory.quantity"])
        XCTAssertTrue(UITestInteraction.openInventorySettings(in: app))
        assertGameChoice("All Games", picker: app.buttons["showInventory.game"])
        chooseGame("Yu-Gi-Oh!", picker: app.buttons["showInventory.game"], app: app)
        UITestInteraction.closeInventorySettings(in: app)
        assertContains("2 copies available", element: app.staticTexts["showInventory.quantity"])
        let inventoryRows = inventoryList.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "showInventory.item."))
        XCTAssertEqual(inventoryRows.count, 1)
        assertContains("YGO Stock", element: inventoryRows.element(boundBy: 0))
        for name in ["Stock A", "Stock B", "Magic Stock"] {
            XCTAssertFalse(inventoryRows.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch.exists)
        }

        openPriceTags(app: app)
        assertGameChoice("Yu-Gi-Oh!", picker: app.buttons["priceTags.game"])
        tap(app.buttons["priceTags.all"], app: app)
        XCTAssertTrue(app.collectionViews["labels.configuration"].waitForExistence(timeout: 5))
        assertContains("2 labels", element: app.staticTexts["labels.totalCount"])
        XCTAssertTrue(app.buttons["labels.prepare"].isEnabled)
        app.buttons["labels.prepare"].tap()
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        assertContains("0/2 completed", element: app.staticTexts["labelQueue.progress"])
        assertForegroundQueueCardOrder(["YGO Stock", "YGO Stock"], app: app)
        let queueRows = app.collectionViews["labelQueue.screen"].buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "labelQueue.entry."))
        for name in ["Stock A", "Stock B", "Magic Stock"] {
            XCTAssertFalse(queueRows.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch.exists)
        }
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled, "Preparing a filtered batch cannot begin a hardware print")

        dismissInventoryPrintSheet(app: app)
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
        chooseGame("All Games", picker: app.buttons["priceTags.game"], app: app)
        tap(app.buttons["priceTags.all"], app: app)
        XCTAssertTrue(app.collectionViews["labels.configuration"].waitForExistence(timeout: 5))
        assertContains("6 labels", element: app.staticTexts["labels.totalCount"])
        tap(app.buttons["labels.close"], app: app)
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
        backFromPrintScreen("Price Tags", app: app)
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 5))
        openTopLoaderInventory(app: app)
        XCTAssertTrue(inventoryList.waitForExistence(timeout: 5))
        XCTAssertTrue(UITestInteraction.openInventorySettings(in: app))
        assertGameChoice("All Games", picker: app.buttons["showInventory.game"])
        UITestInteraction.closeInventorySettings(in: app)
        assertContains("6 copies available", element: app.staticTexts["showInventory.quantity"])
        assertNoBluetoothPrompt(app: app)
    }

    func testInventoryPrintOrderSortsNumericPricesAndRemembersSelection() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        openTopLoaderInventory(app: app)
        let stockAID = inventoryID(of: inventory("Stock A", app: app))
        let stockBID = inventoryID(of: inventory("Stock B", app: app))
        openBatch(app: app)
        tap(app.buttons["labels.select." + stockAID], app: app)
        tap(app.buttons["labels.select." + stockBID], app: app)

        tap(app.buttons["labels.layout"], app: app)
        let configuration = app.collectionViews["labels.configuration"]
        let order = configuration.buttons["labels.sortOrder"]
        revealInPrintList(order, list: configuration)
        assertPrintOrderChoice("Scan Order", element: order)
        order.tap()
        tap(app.buttons["Price: Low to High"], app: app)
        assertPrintOrderChoice("Price: Low to High", element: order)
        app.buttons["labels.continueReview"].tap()

        XCTAssertTrue(app.navigationBars["Review Labels"].waitForExistence(timeout: 5))
        let review = app.collectionViews["labels.review"]
        let reviewOrder = review.buttons["labels.review.sortOrder"]
        revealInPrintList(reviewOrder, list: review)
        assertPrintOrderChoice("Price: Low to High", element: reviewOrder)
        let lowerPrice = review.staticTexts["labels.review.price." + stockBID]
        let higherPrice = review.staticTexts["labels.review.price." + stockAID]
        revealInPrintList(higherPrice, list: review)
        assertContains("$5", element: lowerPrice)
        assertContains("$35", element: higherPrice)
        XCTAssertLessThan(lowerPrice.frame.minY, higherPrice.frame.minY,
                          "Numeric price order must put $5 before $35, unlike alphabetical currency strings")
        app.buttons["labels.prepare"].tap()
        assertContains("0/2 completed", element: app.staticTexts["labelQueue.progress"])
        assertForegroundQueueCardOrder(["Stock B", "Stock A"], app: app)

        let queue = app.collectionViews["labelQueue.screen"]
        let sortQueue = queue.buttons["labelQueue.sortOrder"]
        revealInForegroundQueue(sortQueue, towardTop: true, app: app)
        tapVisibleLabelControl(sortQueue, screen: "Label Print Queue", app: app)
        attachLabelHierarchyIfMissing(app.buttons["Price: High to Low"],
                                      name: "Queue sort options after visible-center tap", app: app)
        tap(app.buttons["Price: High to Low"], app: app)
        assertForegroundQueueCardOrder(["Stock A", "Stock B"], app: app)
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled, "Sorting cannot begin a hardware print")

        backFromPrintScreen("Label Print Queue", app: app)
        backFromPrintScreen("Review Labels", app: app)
        XCTAssertTrue(configuration.waitForExistence(timeout: 5))
        tap(app.buttons["labels.clearSelection"], app: app)
        tap(app.buttons["labels.select." + stockBID], app: app)
        tap(app.buttons["labels.select." + stockAID], app: app)
        XCTAssertTrue(UITestInteraction.reveal(order, in: app, towardTopWhenMissing: true))
        assertPrintOrderChoice("Price: Low to High", element: order)
        tap(app.buttons["labels.close"], app: app)
        tap(app.buttons["priceTags.all"], app: app)
        tap(app.buttons["labels.layout"], app: app)
        revealInPrintList(order, list: configuration)
        assertPrintOrderChoice("Scan Order", element: order)
        assertNoBluetoothPrompt(app: app)
    }

    func testUnprintedInventoryQueueSurvivesDismissalAndRelaunch() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--label-print-progress-fixture=success"])
        defer { app.terminate() }
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.all"], app: app)
        tap(app.buttons["labels.prepare"], app: app)
        assertContains("0/3 completed", element: app.staticTexts["labelQueue.progress"])
        let draftID = firstEntryInForegroundQueue(app: app).identifier
        dismissInventoryPrintSheet(app: app)
        XCTAssertTrue(app.buttons["priceTags.queue"].waitForExistence(timeout: 5))
        tap(app.buttons["priceTags.queue"], app: app)
        assertContains("0/3 completed", element: app.staticTexts["labelQueue.progress"])
        XCTAssertEqual(firstEntryInForegroundQueue(app: app).identifier, draftID)

        app.terminate()
        app.launch()
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.queue"], app: app)
        XCTAssertEqual(firstEntryInForegroundQueue(app: app).identifier, draftID)
        assertContains("0/3 completed", element: app.staticTexts["labelQueue.progress"])
        XCTAssertFalse(app.buttons["labelProgress.fixtureConfirm"].exists, "Reopening must never print a draft")
        tap(app.buttons["labelQueue.print"], app: app)
        tap(app.buttons["labelProgress.fixtureConfirm"], app: app)
        tap(app.buttons["labelProgress.fixtureFinish"], app: app)
        assertPrintOrder([("Stock A", "$35.00"), ("Stock A", "$35.00"), ("Stock B", "$5.00")], app: app)
        tap(app.buttons["labelReceipt.done"], app: app)
        assertReturnedToPriceTags(app: app)
        assertNoBluetoothPrompt(app: app)
    }

    func testQueuedPreviewAndBackRetainTheSameDraft() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.bulk"], app: app)
        app.buttons["customLabels.prepare"].tap()
        assertContains("0/1 completed", element: app.staticTexts["labelQueue.progress"])
        let queued = firstEntryInForegroundQueue(app: app)
        let entryID = queued.identifier
        queued.tap()
        XCTAssertTrue(app.navigationBars["Queued Label"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.images["labels.bitmapPreview"].waitForExistence(timeout: 10))
        UITestInteraction.tapToolbar(app.navigationBars["Queued Label"].buttons["Done"], in: app)
        assertContains("0/1 completed", element: app.staticTexts["labelQueue.progress"])
        XCTAssertEqual(firstEntryInForegroundQueue(app: app).identifier, entryID,
                       "Closing the internal preview must retain the same prepared label")
        backFromPrintScreen("Label Print Queue", app: app)
        XCTAssertTrue(app.navigationBars["Custom Price Tag"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["customLabels.prepare"].isEnabled)
        XCTAssertTrue(app.buttons["customLabels.clearQueue"].isEnabled)
        tap(app.buttons["customLabels.prepare"], app: app)
        XCTAssertEqual(firstEntryInForegroundQueue(app: app).identifier, entryID,
                       "Opening an unchanged draft must reuse the saved copy")
        assertNoBluetoothPrompt(app: app)
    }

    func testCustomAndBulkDraftsRequireExplicitReplacementAndKeepPreferences() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.custom"], app: app)
        let position = app.segmentedControls["customLabels.pricePosition"]
        tap(position.buttons["Price Left"], app: app)
        enter("5", field: app.textFields["customLabels.price"], app: app)
        tap(app.buttons["customLabels.keyboardDone"], app: app)
        app.buttons["customLabels.prepare"].tap()
        assertContains("0/1 completed", element: app.staticTexts["labelQueue.progress"])
        let original = firstEntryInForegroundQueue(app: app).identifier
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(waitForBackground(app), "Leaving the print screen must keep the app running in the background")
        app.activate()
        assertContains("0/1 completed", element: app.staticTexts["labelQueue.progress"])
        XCTAssertEqual(firstEntryInForegroundQueue(app: app).identifier, original)
        backFromPrintScreen("Label Print Queue", app: app)
        XCTAssertTrue(app.buttons["customLabels.prepare"].isEnabled)
        XCTAssertEqual(app.textFields["customLabels.price"].value as? String, "5")
        XCTAssertEqual(app.textFields["customLabels.copies"].value as? String, "1")
        XCTAssertTrue(position.buttons["Price Left"].isSelected)
        assertContains("30 × 14 mm", element: app.descendants(matching: .any)["customLabels.paper"])
        backFromPrintScreen("Custom Price Tag", app: app)
        tap(app.buttons["priceTags.bulk"], app: app)
        XCTAssertTrue(position.buttons["Price Left"].isSelected)
        tap(app.buttons["customLabels.prepare"], app: app)
        tap(app.buttons["labels.keepDraft"], app: app)
        tap(app.buttons["customLabels.reviewQueue"], app: app)
        XCTAssertEqual(firstEntryInForegroundQueue(app: app).identifier, original)
        backFromPrintScreen("Label Print Queue", app: app)
        tap(app.buttons["customLabels.prepare"], app: app)
        tap(app.buttons["labels.replaceDraft"], app: app)
        assertContains("0/1 completed", element: app.staticTexts["labelQueue.progress"])
        let replacement = firstEntryInForegroundQueue(app: app)
        XCTAssertNotEqual(replacement.identifier, original)
        assertContains("2 for $1", element: replacement)
        backFromPrintScreen("Label Print Queue", app: app)
        XCTAssertTrue(app.buttons["customLabels.prepare"].isEnabled)
        XCTAssertTrue(app.buttons["customLabels.clearQueue"].isEnabled)
        XCTAssertTrue(position.buttons["Price Left"].isSelected)
        assertNoBluetoothPrompt(app: app)
    }

    func testSelectedInventoryIsReadyImmediatelyOnFirstNavigation() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        openTopLoaderInventory(app: app)
        let stockAID = inventoryID(of: inventory("Stock A", app: app))
        openBatch(app: app)
        tap(app.buttons["labels.select." + stockAID], app: app)

        assertInventoryReadyWithoutInteraction(price: "$35", labels: 1, app: app)
        app.buttons["labels.prepare"].tap()
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        assertContains("0/1 completed", element: app.staticTexts["labelQueue.progress"])
        let queue = app.collectionViews["labelQueue.screen"]
        XCTAssertTrue(queue.waitForExistence(timeout: 10))
        let queued = queue.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "labelQueue.entry.")).firstMatch
        for _ in 0..<12 {
            if queued.exists && queued.isHittable { break }
            queue.swipeUp()
        }
        XCTAssertTrue(queued.exists && queued.isHittable, "The prepared label must be available in the foreground queue")
        assertContains("Stock A", element: queued)
        assertContains("$35", element: queued)
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled, "Preparation cannot start a hardware print")
        assertNoBluetoothPrompt(app: app)
    }

    func testReselectedInventoryIsReadyImmediatelyWithoutLayoutChanges() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        openTopLoaderInventory(app: app)
        let stockAID = inventoryID(of: inventory("Stock A", app: app))
        let stockBID = inventoryID(of: inventory("Stock B", app: app))
        openBatch(app: app)
        tap(app.buttons["labels.select." + stockAID], app: app)
        assertInventoryReadyWithoutInteraction(price: "$35", labels: 1, app: app)

        tap(app.buttons["labels.select." + stockAID], app: app)
        tap(app.buttons["labels.select." + stockBID], app: app)
        assertInventoryReadyWithoutInteraction(price: "$5", labels: 1, app: app)
        assertNoBluetoothPrompt(app: app)
    }

    func testPrintAllIsReadyImmediatelyWithoutLayoutChanges() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.all"], app: app)
        assertInventoryReadyWithoutInteraction(price: "$35", labels: 3, app: app)
        assertNoBluetoothPrompt(app: app)
    }

    func testSingleCardDraftCancelPreservesInventoryAndBudget() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        let inventoryID = openSingleCardLabelDetails(app: app)
        let edit = app.buttons["labels.edit." + inventoryID]
        guard openInventoryLabelEditor(edit, app: app) else { return }
        assertNoPrintingPricePrompts(app: app)
        XCTAssertEqual(app.textFields["labels.editor.price"].value as? String, "35")
        XCTAssertEqual(app.textFields["labels.editor.copies"].value as? String, "1")
        enterLabelValue("12", field: app.textFields["labels.editor.price"], screen: "Edit Label", app: app)
        tapVisibleLabelControl(app.buttons["labels.editor.cancel"], screen: "Edit Label", app: app)
        assertContains("$35", element: edit)
        tapVisibleLabelControl(app.buttons["labels.close"], screen: "Price Tags", app: app)
        assertSingleCardInventoryUnchanged(app: app)
    }

    func testSingleCardDraftIsIsolatedAndAcceptsZeroWithoutClampingCopies() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        let inventoryID = openSingleCardLabelDetails(app: app)
        let edit = app.buttons["labels.edit." + inventoryID]
        guard openInventoryLabelEditor(edit, app: app) else { return }
        assertNoPrintingPricePrompts(app: app)
        XCTAssertEqual(app.textFields["labels.editor.price"].value as? String, "35")
        XCTAssertEqual(app.textFields["labels.editor.copies"].value as? String, "1")
        enterLabelValue("", field: app.textFields["labels.editor.price"], screen: "Edit Label", app: app)
        XCTAssertTrue(app.buttons["labels.editor.save"].isEnabled, "An empty asking price leaves a write-in area")
        enterLabelValue("0", field: app.textFields["labels.editor.price"], screen: "Edit Label", app: app)
        enterLabelValue("101", field: app.textFields["labels.editor.copies"], screen: "Edit Label", app: app)
        XCTAssertEqual(app.textFields["labels.editor.copies"].value as? String, "101")
        XCTAssertFalse(app.buttons["labels.editor.save"].isEnabled, "Copies above the explicit limit remain visible for correction")
        enterLabelValue("2", field: app.textFields["labels.editor.copies"], screen: "Edit Label", app: app)
        tapVisibleLabelControl(app.buttons["labels.editor.keyboardDone"], screen: "Edit Label", app: app)
        tap(app.buttons["labels.editor.preview"], app: app)
        let preview = app.images["labels.bitmapPreview"].firstMatch
        reveal(preview, app: app)
        XCTAssertTrue((preview.value as? String ?? "").contains("Blank price · write in"))
        XCTAssertTrue((preview.value as? String ?? "").contains("Card details"))
        tapVisibleLabelControl(app.buttons["labels.editor.save"], screen: "Edit Label", app: app)
        assertContains("Blank price · write in", element: edit)
        assertContains("2 labels", element: app.staticTexts["labels.totalCount"])
        tapVisibleLabelControl(app.buttons["labels.continueReview"], screen: "Price Tags", app: app)
        assertContains("Blank price · write in", element: app.descendants(matching: .any)["labels.review.price." + inventoryID])
        assertContains("2", element: app.descendants(matching: .any)["labels.review.copies." + inventoryID])
        tapVisibleLabelControl(app.buttons["labels.close"], screen: "Review Labels", app: app)
        assertSingleCardInventoryUnchanged(app: app)
    }

    func testBatchSearchCopiesPreviewAndSavedQueueSurviveRelaunch() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        openTopLoaderInventory(app: app)
        let stockAID = inventoryID(of: inventory("Stock A", app: app))
        let stockBID = inventoryID(of: inventory("Stock B", app: app))
        openBatch(app: app)
        XCTAssertTrue(app.collectionViews["labels.configuration"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["labels.continueReview"].isEnabled)
        let search = app.searchFields.firstMatch
        tap(search, app: app)
        search.typeText("Stock A")
        guard UITestInteraction.submitSearch(in: app, doneIdentifier: "labels.selection.keyboardDone") else { return }
        XCTAssertEqual(search.value as? String, "Stock A")
        XCTAssertFalse(app.buttons["labels.select." + stockBID].exists)
        tap(app.buttons["labels.select." + stockAID], app: app)
        tap(app.buttons["labels.showAll"], app: app)
        assertContains("1 label", element: app.staticTexts["labels.totalCount"])
        XCTAssertTrue(app.buttons["labels.select." + stockBID].waitForExistence(timeout: 5))
        tap(app.buttons["labels.select." + stockBID], app: app)
        assertContains("2 labels", element: app.staticTexts["labels.totalCount"])
        assertInitialInventoryPreview("$35", app: app)

        tap(app.buttons["labels.select." + stockAID], app: app)
        assertContains("1 label", element: app.staticTexts["labels.totalCount"])
        assertInitialInventoryPreview("$5", app: app)

        tap(app.buttons["labels.select." + stockAID], app: app)
        assertContains("2 labels", element: app.staticTexts["labels.totalCount"])
        assertInitialInventoryPreview("$35", app: app)
        tap(app.buttons["labels.layout"], app: app)
        tap(app.buttons["labels.matchQuantities"], app: app)
        assertContains("3 labels", element: app.staticTexts["labels.totalCount"])
        tap(app.buttons["labels.oneEach"], app: app)
        assertContains("2 labels", element: app.staticTexts["labels.totalCount"])

        guard openInventoryLabelEditor(app.buttons["labels.edit." + stockAID], app: app) else { return }
        enter("32.50", field: app.textFields["labels.editor.price"], app: app)
        XCTAssertFalse(app.buttons["labels.editor.save"].isEnabled, "Individual tags reject cents")
        enter("32", field: app.textFields["labels.editor.price"], app: app)
        tap(app.buttons["labels.editor.keyboardDone"], app: app)
        tap(app.buttons["labels.editor.save"], app: app)

        XCTAssertTrue(UITestInteraction.reveal(app.buttons["labels.style"], in: app, towardTopWhenMissing: true))
        tap(app.buttons["labels.style"], app: app)
        tap(app.buttons["PokéDen price"], app: app)
        tap(app.buttons["labels.paper"], app: app)
        tap(app.buttons["40 × 12 mm"], app: app)
        let preview = app.images["labels.bitmapPreview"].firstMatch
        XCTAssertTrue(UITestInteraction.reveal(preview, in: app, towardTopWhenMissing: true))
        XCTAssertTrue((preview.value as? String ?? "").contains("PokéDen price"))
        XCTAssertTrue((preview.value as? String ?? "").contains("40 × 12 mm"))
        tap(app.buttons["labels.continueReview"], app: app)
        assertContains("2", element: app.descendants(matching: .any)["labels.reviewCount"])
        let prices = [(stockAID, "$32"), (stockBID, "$5")]
        for (id, price) in prices {
            let amount = app.descendants(matching: .any)["labels.review.price." + id]
            reveal(amount, app: app)
            assertContains(price, element: amount)
            assertContains("1", element: app.descendants(matching: .any)["labels.review.copies." + id])
        }
        assertNoPrintingPricePrompts(app: app)
        XCTAssertTrue(app.buttons["labels.prepare"].isEnabled, "Known label prices do not require cost or profit approval")
        XCTAssertTrue(app.buttons["labels.prepare"].isHittable, "The final action stays available after reviewing every label")
        tap(app.buttons["labels.prepare"], app: app)
        assertUnstartedQueue(app: app)
        closeBatchToInventory(app: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        backFromFocusedLabelScreen("Show Inventory", app: app)
        assertBalances(app: app)

        app.terminate()
        app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        assertBalances(app: app)
        openTopLoaderInventory(app: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        openBatch(app: app)
        tap(app.buttons["labels.select." + stockAID], app: app)
        XCTAssertTrue(app.buttons["labels.prepare"].isEnabled)
        tap(app.buttons["labels.reviewSavedQueue"], app: app)
        assertUnstartedQueue(app: app)
        assertContains("$32", element: firstEntryInForegroundQueue(app: app))
        tap(app.buttons["Back to Batch"], app: app)
        tap(app.buttons["labels.prepare"], app: app)
        tap(app.buttons["labels.replaceDraft"], app: app)
        assertContains("0/1 completed", element: app.staticTexts["labelQueue.progress"])
        let queued = firstEntryInForegroundQueue(app: app)
        queued.tap()
        XCTAssertTrue(app.navigationBars["Queued Label"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.images["labels.bitmapPreview"].waitForExistence(timeout: 5))
        assertNoBluetoothPrompt(app: app)
    }

    private func chooseStockAForLabels(in app: XCUIApplication) -> String {
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.chooseCards"], app: app)
        let choice = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@", "labels.select.", "Stock A")).firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout: 5))
        let stockAID = String(choice.identifier.dropFirst("labels.select.".count))
        XCTAssertNotNil(UUID(uuidString: stockAID))
        tap(choice, app: app)
        assertContains("1 label", element: app.staticTexts["labels.totalCount"])
        return stockAID
    }

    private func previewFullStockQuantity(in app: XCUIApplication) {
        let list = app.collectionViews["labels.configuration"]
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        tap(list.buttons["labels.layout"], app: app)
        tap(list.buttons["labels.matchQuantities"], app: app)
        assertContains("2 labels", element: app.staticTexts["labels.totalCount"])
        tapVisibleLabelControl(app.buttons["labels.continueReview"], screen: "Price Tags", app: app)
    }

    func testStockQuantitiesEnableWholeLotStickerConfirmation() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        let stockAID = chooseStockAForLabels(in: app)
        tapVisibleLabelControl(app.buttons["labels.continueReview"], screen: "Price Tags", app: app)
        let keepSticker = app.switches["labels.keepExistingSticker." + stockAID]
        let review = app.collectionViews["labels.review"]
        let prepare = app.buttons["labels.prepare"]
        let partialCopies = review.descendants(matching: .any)["labels.review.copies." + stockAID].firstMatch
        guard revealInReviewAboveFooter(partialCopies, list: review, footer: prepare, app: app) else { return }
        XCTAssertFalse(keepSticker.exists, "One selected copy cannot confirm stickers for the two-copy lot")
        let reviewEdit = review.buttons["labels.reviewEdit." + stockAID]
        guard revealInReviewAboveFooter(reviewEdit, list: review, footer: prepare, app: app) else { return }
        XCTAssertFalse(keepSticker.exists, "The partial draft must not offer a whole-lot confirmation")

        backFromFocusedLabelScreen("Review Labels", app: app)
        previewFullStockQuantity(in: app)
        guard revealInReviewAboveFooter(keepSticker, list: review, footer: prepare, app: app) else { return }
        XCTAssertTrue(keepSticker.isEnabled)
        assertNoBluetoothPrompt(app: app)
    }

    func testExplicitlySelectedCardQueuesReplacementAfterKeepingExistingStickerAcrossRelaunch() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        let stockAID = chooseStockAForLabels(in: app)
        previewFullStockQuantity(in: app)
        let keepSticker = app.switches["labels.keepExistingSticker." + stockAID]
        let review = app.collectionViews["labels.review"]
        let prepare = app.buttons["labels.prepare"]
        guard revealInReviewAboveFooter(keepSticker, list: review, footer: prepare, app: app) else { return }
        let rowFrame = keepSticker.frame
        let nativeSwitches = app.switches.matching(NSPredicate(format: "identifier == %@", "")).allElementsBoundByIndex.filter {
            let frame = $0.frame
            return frame.width > 0 && frame.height > 0 && rowFrame.contains(frame) && frame.width < rowFrame.width
        }
        guard nativeSwitches.count == 1, let nativeSwitch = nativeSwitches.first,
              nativeSwitch.isEnabled, nativeSwitch.isHittable,
              revealInReviewAboveFooter(nativeSwitch, list: review, footer: prepare, app: app) else {
            XCTFail("Expected one visible native switch inside the Keep Existing Sticker row")
            return
        }
        tapVisibleLabelControl(nativeSwitch, screen: "Review Labels", app: app)
        let retained = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "1"), object: keepSticker)
        XCTAssertEqual(XCTWaiter.wait(for: [retained], timeout: 5), .completed,
                       "Keep Existing Sticker must be on before saving label choices")
        assertContains("0", element: app.descendants(matching: .any)["labels.reviewCount"])
        tapVisibleLabelControl(prepare, screen: "Review Labels", app: app)
        let saved = app.staticTexts["labels.preparationNotice"]
        XCTAssertTrue(UITestInteraction.reveal(saved, in: app, towardTopWhenMissing: true))
        assertContains("Label choices saved. No labels need printing.", element: saved)
        XCTAssertTrue(app.navigationBars["Review Labels"].exists)
        XCTAssertFalse(app.navigationBars["Label Print Queue"].exists)
        closeBatchToInventory(app: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])

        app.terminate()
        app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        openTopLoaderInventory(app: app)
        assertContains("Last printed: $35", element: inventory("Stock A", app: app))
        openBatch(app: app)
        tap(app.buttons["labels.select." + stockAID], app: app)
        assertContains("1 label", element: app.staticTexts["labels.totalCount"])
        let preview = app.images["labels.bitmapPreview"].firstMatch
        reveal(preview, app: app)
        XCTAssertTrue((preview.value as? String ?? "").contains("$35"),
                      "Explicitly selecting an already-labeled card prepares its unchanged price for a replacement tag")
        assertNoPrintingPricePrompts(app: app)
        XCTAssertTrue(app.buttons["labels.prepare"].isEnabled)
        tap(app.buttons["labels.prepare"], app: app)
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        assertContains("0/1 completed", element: app.staticTexts["labelQueue.progress"])
        assertContains("1", element: app.descendants(matching: .any)["labelQueue.totalCount"])
        let entry = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "labelQueue.entry.")).firstMatch
        reveal(entry, app: app)
        assertContains("Stock A", element: entry)
        assertContains("$35", element: entry)
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
        XCTAssertFalse(app.buttons["labelQueue.pause"].exists)
        assertNoBluetoothPrompt(app: app)
        closeBatchToInventory(app: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        assertContains("$35.00", element: inventory("Stock A", app: app))
        assertContains("Qty 2", element: inventory("Stock A", app: app))
        assertContains("$5.00", element: inventory("Stock B", app: app))
        assertContains("Qty 1", element: inventory("Stock B", app: app))
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        assertBalances(app: app)
    }

    func testPrintAllStartsWithStockQuantitiesAndPreviewCancelPreservesInventoryAndBudget() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        assertBalances(app: app)
        openTopLoaderInventory(app: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        let stockAID = inventoryID(of: inventory("Stock A", app: app))
        let stockBID = inventoryID(of: inventory("Stock B", app: app))
        openPriceTags(app: app)
        XCTAssertTrue(app.buttons["priceTags.all"].exists)
        XCTAssertTrue(app.buttons["priceTags.changed"].exists)
        XCTAssertTrue(app.buttons["priceTags.chooseCards"].exists)
        XCTAssertTrue(app.buttons["priceTags.custom"].exists)
        tap(app.buttons["priceTags.all"], app: app)

        XCTAssertTrue(app.collectionViews["labels.configuration"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["Price Tags"].firstMatch.exists)
        assertContains("3 labels", element: app.staticTexts["labels.totalCount"])
        XCTAssertTrue(app.buttons["labels.continueReview"].isHittable,
                      "Preview stays pinned while browsing the stock list")
        XCTAssertTrue(app.buttons["labels.continueReview"].isEnabled)
        let preview = app.images["labels.bitmapPreview"].firstMatch
        reveal(preview, app: app)
        XCTAssertTrue(preview.exists)
        assertNoBluetoothPrompt(app: app)
        tap(app.buttons["labels.continueReview"], app: app)
        XCTAssertTrue(app.navigationBars["Review Labels"].waitForExistence(timeout: 5))
        assertContains("3", element: app.descendants(matching: .any)["labels.reviewCount"])
        for (id, price, copies) in [(stockAID, "$35", "2"), (stockBID, "$5", "1")] {
            let amount = app.descendants(matching: .any)["labels.review.price." + id]
            reveal(amount, app: app)
            assertContains(price, element: amount)
            assertContains(copies, element: app.descendants(matching: .any)["labels.review.copies." + id])
        }
        assertNoPrintingPricePrompts(app: app)
        XCTAssertTrue(app.buttons["labels.prepare"].isEnabled, "Existing prices can be prepared without another approval")
        XCTAssertFalse(app.navigationBars["Label Print Queue"].exists)
        assertNoBluetoothPrompt(app: app)
        closeBatchToInventory(app: app)

        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        assertContains("$35.00", element: inventory("Stock A", app: app))
        assertContains("Qty 2", element: inventory("Stock A", app: app))
        assertContains("$5.00", element: inventory("Stock B", app: app))
        assertContains("Qty 1", element: inventory("Stock B", app: app))
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        assertBalances(app: app)
        assertNoBluetoothPrompt(app: app)
    }

    func testChooseCardsSelectAllAndSharedPriceRemainDraftsUntilPrepared() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        assertBalances(app: app)
        openTopLoaderInventory(app: app)
        let stockAID = inventoryID(of: inventory("Stock A", app: app))
        let stockBID = inventoryID(of: inventory("Stock B", app: app))
        openBatch(app: app)
        XCTAssertTrue(app.collectionViews["labels.configuration"].waitForExistence(timeout: 5))
        tap(app.buttons["labels.selectAll"], app: app)
        let selected = app.staticTexts["labels.selectedCount"]
        XCTAssertTrue(selected.waitForExistence(timeout: 5))
        XCTAssertEqual(selected.label.lowercased(), "2 cards selected")
        assertContains("2 labels", element: app.staticTexts["labels.totalCount"])
        tap(app.buttons["labels.layout"], app: app)

        tap(app.buttons["labels.setBatchPrice"], app: app)
        enter("6", field: app.textFields["labels.batchPrice.amount"], app: app)
        tap(app.buttons["labels.batchPrice.cancel"], app: app)
        reveal(app.buttons["labels.edit." + stockAID], app: app)
        assertContains("$35", element: app.buttons["labels.edit." + stockAID])
        reveal(app.buttons["labels.edit." + stockBID], app: app)
        assertContains("$5", element: app.buttons["labels.edit." + stockBID])

        XCTAssertTrue(UITestInteraction.reveal(app.buttons["labels.setBatchPrice"], in: app, towardTopWhenMissing: true))
        tap(app.buttons["labels.setBatchPrice"], app: app)
        enter("7", field: app.textFields["labels.batchPrice.amount"], app: app)
        tap(app.buttons["labels.batchPrice.keyboardDone"], app: app)
        tap(app.buttons["labels.batchPrice.apply"], app: app)
        for id in [stockAID, stockBID] {
            reveal(app.buttons["labels.edit." + id], app: app)
            assertContains("$7", element: app.buttons["labels.edit." + id])
        }
        assertContains("2 labels", element: app.staticTexts["labels.totalCount"])
        tap(app.buttons["labels.continueReview"], app: app)
        XCTAssertTrue(app.navigationBars["Review Labels"].waitForExistence(timeout: 5))
        for id in [stockAID, stockBID] {
            let amount = app.descendants(matching: .any)["labels.review.price." + id]
            reveal(amount, app: app)
            assertContains("$7", element: amount)
            let labels = [amount.label] + amount.staticTexts.allElementsBoundByIndex.map(\.label)
            XCTAssertTrue(labels.contains { $0 == "$7" || $0.hasSuffix(", $7") || $0.hasSuffix(" $7") },
                          "Each card must have the exact $7 shared asking price")
            assertContains("1", element: app.descendants(matching: .any)["labels.review.copies." + id])
        }
        assertNoPrintingPricePrompts(app: app)
        XCTAssertTrue(app.buttons["labels.prepare"].isEnabled)
        XCTAssertFalse(app.navigationBars["Label Print Queue"].exists)
        assertNoBluetoothPrompt(app: app)
        closeBatchToInventory(app: app)

        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        assertContains("$35.00", element: inventory("Stock A", app: app))
        assertContains("Qty 2", element: inventory("Stock A", app: app))
        assertContains("$5.00", element: inventory("Stock B", app: app))
        assertContains("Qty 1", element: inventory("Stock B", app: app))
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        assertBalances(app: app)
        assertNoBluetoothPrompt(app: app)
    }

    func testStandaloneCustomPriceAndCopiesPrepareWithoutInventoryApprovalOrAutomaticPrinting() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        assertBalances(app: app)
        tap(app.buttons["show.priceTags"], app: app)
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
        tap(app.buttons["priceTags.custom"], app: app)
        XCTAssertTrue(app.navigationBars["Custom Price Tag"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["Select Label Cards"].exists)
        XCTAssertEqual(app.textFields["customLabels.copies"].value as? String, "1")
        XCTAssertTrue(app.descendants(matching: .any)["customLabels.paper"].exists)
        enter("5", field: app.textFields["customLabels.price"], app: app)
        enter("3", field: app.textFields["customLabels.copies"], app: app)
        tap(app.buttons["customLabels.keyboardDone"], app: app)
        let tag = app.segmentedControls["customLabels.tag"]
        tap(tag.buttons["2 for $1"], app: app)
        XCTAssertFalse(app.textFields["customLabels.price"].exists)
        tap(tag.buttons["Individual price"], app: app)
        XCTAssertEqual(app.textFields["customLabels.price"].value as? String, "5",
                       "Switching tag kinds retains the individual price input")
        let preview = app.images["customLabels.preview"].firstMatch
        reveal(preview, app: app)
        XCTAssertTrue((preview.label + " " + (preview.value as? String ?? "")).contains("$5"))
        XCTAssertFalse(app.switches["labels.acknowledgePricingWarnings"].exists,
                       "A standalone price tag does not claim profitability for an unrelated inventory card")
        XCTAssertTrue(app.buttons["customLabels.prepare"].isEnabled)
        assertNoBluetoothPrompt(app: app)
        tap(app.buttons["customLabels.prepare"], app: app)
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        assertContains("0/3 completed", element: app.staticTexts["labelQueue.progress"])
        assertContains("3", element: app.descendants(matching: .any)["labelQueue.totalCount"])
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
        XCTAssertFalse(app.buttons["labelQueue.pause"].exists)
        let status = app.staticTexts["labelPrinter.status"]
        reveal(status, app: app)
        assertContains("Search for a NIIMBOT D110", element: status)
        assertNoBluetoothPrompt(app: app)

        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        XCTAssertTrue(app.navigationBars["Custom Price Tag"].waitForExistence(timeout: 5))
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 5))
        assertBalances(app: app)
        openTopLoaderInventory(app: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        assertContains("$35.00", element: inventory("Stock A", app: app))
        assertContains("Qty 2", element: inventory("Stock A", app: app))
        assertContains("$5.00", element: inventory("Stock B", app: app))
        assertContains("Qty 1", element: inventory("Stock B", app: app))
        assertNoBluetoothPrompt(app: app)
    }

    func testUnavailableAndZeroInventoryPricesPrepareWriteInLabelsAlongsidePricedAndDealTags() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--inventory-write-in-labels-fixture", "--inventory-bulk-labels-fixture"])
        defer { app.terminate() }
        assertBalances(app: app)
        openTopLoaderInventory(app: app)
        assertContains("6 copies available", element: app.staticTexts["showInventory.quantity"])
        let names = ["Unavailable Stock", "Zero Stock"]
        var ids: [String: String] = [:], descriptions: [String: String] = [:]
        for name in names {
            let row = inventory(name, app: app)
            reveal(row, app: app)
            ids[name] = inventoryID(of: row)
            descriptions[name] = row.label
        }
        openPriceTags(app: app)
        tap(app.buttons["priceTags.all"], app: app)
        assertContains("6 labels", element: app.staticTexts["labels.totalCount"])
        XCTAssertFalse(app.buttons["labels.skipUnpriced"].exists)
        tap(app.buttons["labels.continueReview"], app: app)
        assertContains("6", element: app.descendants(matching: .any)["labels.reviewCount"])
        for name in names {
            let id = ids[name]!
            let amount = app.descendants(matching: .any)["labels.review.price." + id]
            reveal(amount, app: app)
            assertContains("Blank price · write in", element: amount)
            XCTAssertFalse(app.switches["labels.keepExistingSticker." + id].exists)
        }
        tap(app.buttons["labels.expandReview." + ids["Unavailable Stock"]!], app: app)
        let preview = app.images["labels.bitmapPreview"].firstMatch
        attachLabelHierarchyIfMissing(preview, name: "Expanded unavailable-price label preview", app: app)
        reveal(preview, app: app)
        XCTAssertTrue((preview.value as? String ?? "").contains("Blank price · write in"))
        XCTAssertFalse((preview.value as? String ?? "").contains("$0"))
        XCTAssertTrue(app.buttons["labels.prepare"].isEnabled)
        tap(app.buttons["labels.prepare"], app: app)
        assertContains("0/6 completed", element: app.staticTexts["labelQueue.progress"])
        for name in names {
            let receipt = app.buttons.matching(NSPredicate(format:
                "identifier BEGINSWITH %@ AND label CONTAINS %@", "labelQueue.entry.", name)).firstMatch
            reveal(receipt, app: app)
            assertContains("Blank price · write in", element: receipt)
            XCTAssertFalse(receipt.label.contains("$0"))
        }
        let deal = app.buttons.matching(NSPredicate(format:
            "identifier BEGINSWITH %@ AND label CONTAINS %@", "labelQueue.entry.", "Bulk Stock")).firstMatch
        reveal(deal, app: app)
        assertContains("2 for $1", element: deal)
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
        clearQueue("labelQueue.clearQueue", app: app)
        tap(app.buttons["labels.close"], app: app)

        tap(app.buttons["priceTags.chooseCards"], app: app)
        for name in names { tap(app.buttons["labels.select." + ids[name]!], app: app) }
        assertContains("2 labels", element: app.staticTexts["labels.totalCount"])
        tap(app.buttons["labels.edit." + ids["Zero Stock"]!], app: app)
        enter("", field: app.textFields["labels.editor.price"], app: app)
        XCTAssertTrue(app.buttons["labels.editor.save"].isEnabled, "A blank field is an intentional write-in label")
        tap(app.buttons["labels.editor.keyboardDone"], app: app)
        tap(app.buttons["labels.editor.preview"], app: app)
        reveal(preview, app: app)
        XCTAssertTrue((preview.value as? String ?? "").contains("Blank price · write in"))
        tap(app.buttons["labels.editor.save"], app: app)
        XCTAssertTrue(app.buttons["labels.prepare"].isEnabled, "A blank-only batch needs no fabricated zero-price approval")
        tap(app.buttons["labels.prepare"], app: app)
        assertContains("0/2 completed", element: app.staticTexts["labelQueue.progress"])
        clearQueue("labelQueue.clearQueue", app: app)
        closeBatchToInventory(app: app)
        assertContains("6 copies available", element: app.staticTexts["showInventory.quantity"])
        for name in names {
            let row = inventory(name, app: app)
            reveal(row, app: app)
            XCTAssertEqual(row.label, descriptions[name], "Preparing blank labels cannot set an inventory price or change its category")
        }
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        assertBalances(app: app)
        assertNoBluetoothPrompt(app: app)
    }

    func testMixedAndAllBulkInventoryBatchesIncludeEveryRequestedCopyAndDealPreview() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--inventory-bulk-labels-fixture"])
        defer { app.terminate() }
        assertBalances(app: app)
        openTopLoaderInventory(app: app)
        assertContains("4 copies available", element: app.staticTexts["showInventory.quantity"])
        let bulkID = inventoryID(of: inventory("Bulk Stock", app: app))
        openPriceTags(app: app)
        tap(app.buttons["priceTags.all"], app: app)
        assertContains("4 labels", element: app.staticTexts["labels.totalCount"])
        tap(app.buttons["labels.continueReview"], app: app)
        assertContains("4", element: app.descendants(matching: .any)["labels.reviewCount"])
        let included = app.descendants(matching: .any)["labels.reviewBulkCount"]
        assertContains("included in total", element: included)
        assertContains("1", element: included)
        tap(app.buttons["labels.expandReview." + bulkID], app: app)
        let preview = app.images["labels.bitmapPreview"].firstMatch
        attachLabelHierarchyIfMissing(preview, name: "Expanded bulk label preview", app: app)
        reveal(preview, app: app)
        XCTAssertTrue((preview.value as? String ?? "").contains("2 for $1"))
        XCTAssertTrue(app.buttons["labels.prepare"].isEnabled)
        assertNoPrintingPricePrompts(app: app)
        tap(app.buttons["labels.prepare"], app: app)
        assertContains("0/4 completed", element: app.staticTexts["labelQueue.progress"])
        let bulkReceipt = app.buttons.matching(NSPredicate(format:
            "identifier BEGINSWITH %@ AND label CONTAINS %@", "labelQueue.entry.", "Bulk Stock")).firstMatch
        reveal(bulkReceipt, app: app)
        assertContains("2 for $1", element: bulkReceipt)
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
        clearQueue("labelQueue.clearQueue", app: app)
        tap(app.buttons["labels.close"], app: app)
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))

        tap(app.buttons["priceTags.chooseCards"], app: app)
        tap(app.buttons["labels.select." + bulkID], app: app)
        assertContains("1 label", element: app.staticTexts["labels.totalCount"])
        reveal(preview, app: app)
        XCTAssertTrue((preview.value as? String ?? "").contains("2 for $1"),
                      "A batch containing only a 2 for $1 inventory card still has a printable preview")
        tap(app.buttons["labels.edit." + bulkID], app: app)
        XCTAssertFalse(app.textFields["labels.editor.price"].exists, "Printing retains the saved deal")
        enter("2", field: app.textFields["labels.editor.copies"], app: app)
        tap(app.buttons["labels.editor.keyboardDone"], app: app)
        tap(app.buttons["labels.editor.preview"], app: app)
        reveal(preview, app: app)
        XCTAssertTrue((preview.value as? String ?? "").contains("2 for $1"))
        XCTAssertTrue(app.buttons["labels.editor.save"].isEnabled)
        tap(app.buttons["labels.editor.save"], app: app)
        assertContains("2 labels", element: app.staticTexts["labels.totalCount"])
        tap(app.buttons["labels.continueReview"], app: app)
        assertContains("2", element: app.descendants(matching: .any)["labels.reviewCount"])
        assertContains("2", element: app.descendants(matching: .any)["labels.reviewBulkCount"])
        tap(app.buttons["labels.prepare"], app: app)
        assertContains("0/2 completed", element: app.staticTexts["labelQueue.progress"])
        let allBulk = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "labelQueue.entry."))
        XCTAssertEqual(allBulk.count, 2)
        for receipt in allBulk.allElementsBoundByIndex {
            reveal(receipt, app: app)
            assertContains("Bulk Stock", element: receipt)
            assertContains("2 for $1", element: receipt)
        }
        assertNoBluetoothPrompt(app: app)
        closeBatchToInventory(app: app)
        assertContains("4 copies available", element: app.staticTexts["showInventory.quantity"])
        assertContains("Qty 1", element: inventory("Bulk Stock", app: app))
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        assertBalances(app: app)
    }

    func testBulkTagsPrepareWithoutPriceAndPreservePaperAcrossRelaunch() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        assertBalances(app: app)
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.bulk"], app: app)
        XCTAssertTrue(app.navigationBars["Custom Price Tag"].waitForExistence(timeout: 5))
        let tag = app.segmentedControls["customLabels.tag"]
        XCTAssertTrue(tag.buttons["2 for $1"].isSelected)
        XCTAssertFalse(app.textFields["customLabels.price"].exists)
        XCTAssertTrue(app.buttons["customLabels.prepare"].isEnabled, "A bulk-bin tag does not require an individual price")
        tap(tag.buttons["Individual price"], app: app)
        XCTAssertTrue(app.textFields["customLabels.price"].exists)
        XCTAssertFalse(app.buttons["customLabels.prepare"].isEnabled, "The individual price stays blank rather than becoming a zero-price or bulk tag")
        tap(tag.buttons["2 for $1"], app: app)
        tap(app.buttons["customLabels.paper"], app: app)
        tap(app.buttons["30 × 15 mm"], app: app)
        enter("3", field: app.textFields["customLabels.copies"], app: app)
        tap(app.buttons["customLabels.keyboardDone"], app: app)
        let preview = app.images["customLabels.preview"].firstMatch
        reveal(preview, app: app)
        XCTAssertTrue((preview.value as? String ?? "").contains("2 for $1"))
        XCTAssertTrue((preview.value as? String ?? "").contains("30 × 15 mm"))
        XCTAssertFalse(app.switches["labels.acknowledgePricingWarnings"].exists)
        tap(app.buttons["customLabels.prepare"], app: app)
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        assertContains("0/3 completed", element: app.staticTexts["labelQueue.progress"])
        assertContains("30 × 15 mm", element: app.descendants(matching: .any)["labelQueue.paper"])
        assertContains("PokéDen price", element: app.descendants(matching: .any)["labelQueue.style"])
        let entry = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "labelQueue.entry.")).firstMatch
        reveal(entry, app: app)
        assertContains("2 for $1", element: entry)
        let entryID = entry.identifier
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
        XCTAssertFalse(app.buttons["labelQueue.pause"].exists)
        assertNoBluetoothPrompt(app: app)

        backFromPrintScreen("Label Print Queue", app: app)
        backFromPrintScreen("Custom Price Tag", app: app)
        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        assertBalances(app: app)
        openTopLoaderInventory(app: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        assertContains("Qty 2", element: inventory("Stock A", app: app))
        assertContains("$35.00", element: inventory("Stock A", app: app))
        assertContains("Qty 1", element: inventory("Stock B", app: app))
        assertContains("$5.00", element: inventory("Stock B", app: app))
        openPriceTags(app: app)
        assertContains("Last used: 30 × 15 mm", element: app.staticTexts["priceTags.paperSize"])
        tap(app.buttons["priceTags.queue"], app: app)
        assertContains("0/3 completed", element: app.staticTexts["labelQueue.progress"])
        XCTAssertEqual(firstEntryInForegroundQueue(app: app).identifier, entryID)
        XCTAssertFalse(app.buttons["labelQueue.pause"].exists)
        assertNoBluetoothPrompt(app: app)
    }

    func testInventoryBatchPreparesKnownPricesWithoutApprovalsOrAnotherReviewPage() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        assertBalances(app: app)
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.all"], app: app)
        XCTAssertTrue(app.collectionViews["labels.configuration"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["Review Labels"].exists)
        assertContains("3 labels", element: app.staticTexts["labels.totalCount"])
        assertNoPrintingPricePrompts(app: app)
        XCTAssertTrue(app.buttons["labels.prepare"].isEnabled, "Known prices prepare directly even when acquisition costs are unknown")
        assertContains("Save Batch", element: app.buttons["labels.prepare"])
        tap(app.buttons["labels.prepare"], app: app)
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["Review Labels"].exists, "The primary action prepares the queue without an extra review screen")
        assertContains("0/3 completed", element: app.staticTexts["labelQueue.progress"])
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
        XCTAssertFalse(app.buttons["labelQueue.pause"].exists)
        assertNoBluetoothPrompt(app: app)
        tap(app.buttons["labels.close"], app: app)
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        assertBalances(app: app)
        openTopLoaderInventory(app: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        assertContains("$35.00", element: inventory("Stock A", app: app))
        assertContains("Qty 2", element: inventory("Stock A", app: app))
        assertContains("$5.00", element: inventory("Stock B", app: app))
        assertContains("Qty 1", element: inventory("Stock B", app: app))
    }

    func testQueueCanBeClearedFromPriceTagsCustomAndQueueWithoutChangingInventory() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--label-print-progress-fixture=failure-upload"])
        defer { app.terminate() }
        assertBalances(app: app)
        tap(app.buttons["show.priceTags"], app: app)
        XCTAssertFalse(app.buttons["priceTags.clearQueue"].isEnabled, "An empty queue has nothing to clear")
        tap(app.buttons["priceTags.custom"], app: app)
        XCTAssertFalse(app.buttons["customLabels.clearQueue"].isEnabled)
        enter("5", field: app.textFields["customLabels.price"], app: app)
        enter("3", field: app.textFields["customLabels.copies"], app: app)
        tap(app.buttons["customLabels.keyboardDone"], app: app)
        tap(app.buttons["customLabels.prepare"], app: app)
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        assertContains("0/3 completed", element: app.staticTexts["labelQueue.progress"])
        failFixtureUploadAndReviewQueue(app: app)
        backFromPrintScreen("Label Print Queue", app: app)
        backFromPrintScreen("Custom Price Tag", app: app)
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
        tap(app.buttons["priceTags.clearQueue"], app: app)
        tap(app.buttons["priceTags.clearQueue.cancel"], app: app)
        XCTAssertTrue(app.buttons["priceTags.clearQueue"].isEnabled, "Cancel retains the saved queue")
        tap(app.buttons["priceTags.queue"], app: app)
        assertContains("0/3 completed", element: app.staticTexts["labelQueue.progress"])
        backFromPrintScreen("Label Print Queue", app: app)
        clearQueue("priceTags.clearQueue", app: app)
        XCTAssertFalse(app.buttons["priceTags.clearQueue"].isEnabled)
        tap(app.buttons["priceTags.queue"], app: app)
        assertContains("0/0 completed", element: app.staticTexts["labelQueue.progress"])
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "labelQueue.entry.")).firstMatch.exists)
        backFromPrintScreen("Label Print Queue", app: app)

        tap(app.buttons["priceTags.custom"], app: app)
        enter("9", field: app.textFields["customLabels.price"], app: app)
        enter("2", field: app.textFields["customLabels.copies"], app: app)
        tap(app.buttons["customLabels.keyboardDone"], app: app)
        tap(app.buttons["customLabels.prepare"], app: app)
        assertContains("0/2 completed", element: app.staticTexts["labelQueue.progress"])
        failFixtureUploadAndReviewQueue(app: app)
        backFromPrintScreen("Label Print Queue", app: app)
        clearQueue("customLabels.clearQueue", app: app)
        XCTAssertFalse(app.buttons["customLabels.clearQueue"].isEnabled)
        XCTAssertEqual(app.textFields["customLabels.price"].value as? String, "9")
        XCTAssertEqual(app.textFields["customLabels.copies"].value as? String, "2")
        XCTAssertTrue(app.buttons["customLabels.prepare"].isEnabled, "Clearing the saved queue keeps the current draft ready")
        tap(app.buttons["customLabels.prepare"], app: app)
        assertContains("0/2 completed", element: app.staticTexts["labelQueue.progress"])
        clearQueue("labelQueue.clearQueue", app: app)
        assertContains("0/0 completed", element: app.staticTexts["labelQueue.progress"])
        XCTAssertFalse(app.buttons["labelQueue.clearQueue"].isEnabled)
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
        assertNoBluetoothPrompt(app: app)

        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        assertBalances(app: app)
        openTopLoaderInventory(app: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        assertContains("$35.00", element: inventory("Stock A", app: app))
        assertContains("Qty 2", element: inventory("Stock A", app: app))
        assertContains("$5.00", element: inventory("Stock B", app: app))
        assertContains("Qty 1", element: inventory("Stock B", app: app))
        openPriceTags(app: app)
        tap(app.buttons["priceTags.queue"], app: app)
        assertContains("0/0 completed", element: app.staticTexts["labelQueue.progress"])
        XCTAssertFalse(app.buttons["labelQueue.clearQueue"].isEnabled)
        assertNoBluetoothPrompt(app: app)
    }

    func testRememberedLabelSizeIsSharedWithoutChangingUnprintedQueue() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.custom"], app: app)
        tap(app.buttons["customLabels.paper"], app: app)
        tap(app.buttons["40 × 12 mm"], app: app)
        enter("5", field: app.textFields["customLabels.price"], app: app)
        enter("3", field: app.textFields["customLabels.copies"], app: app)
        tap(app.buttons["customLabels.keyboardDone"], app: app)
        tap(app.buttons["customLabels.prepare"], app: app)
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        assertContains("40 × 12 mm", element: app.descendants(matching: .any)["labelQueue.paper"])
        assertContains("0/3 completed", element: app.staticTexts["labelQueue.progress"])
        let queued = firstEntryInForegroundQueue(app: app)
        let queuedID = queued.identifier

        backFromPrintScreen("Label Print Queue", app: app)
        XCTAssertTrue(app.navigationBars["Custom Price Tag"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["customLabels.prepare"].isEnabled)
        tap(app.buttons["customLabels.paper"], app: app)
        tap(app.buttons["50 × 14 mm"], app: app)
        assertContains("50 × 14 mm", element: app.descendants(matching: .any)["customLabels.paper"])
        backFromPrintScreen("Custom Price Tag", app: app)
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
        assertContains("Last used: 50 × 14 mm", element: app.staticTexts["priceTags.paperSize"])
        tap(app.buttons["priceTags.queue"], app: app)
        assertContains("0/3 completed", element: app.staticTexts["labelQueue.progress"])
        assertContains("40 × 12 mm", element: app.descendants(matching: .any)["labelQueue.paper"])
        XCTAssertEqual(firstEntryInForegroundQueue(app: app).identifier, queuedID)
        XCTAssertFalse(app.buttons["labelQueue.pause"].exists)
        assertNoBluetoothPrompt(app: app)

        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        tap(app.buttons["show.priceTags"], app: app)
        assertContains("Last used: 50 × 14 mm", element: app.staticTexts["priceTags.paperSize"])
        tap(app.buttons["priceTags.custom"], app: app)
        XCTAssertTrue(app.navigationBars["Custom Price Tag"].waitForExistence(timeout: 5))
        assertContains("50 × 14 mm", element: app.descendants(matching: .any)["customLabels.paper"])
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        tap(app.buttons["priceTags.all"], app: app)
        XCTAssertTrue(app.collectionViews["labels.configuration"].waitForExistence(timeout: 5))
        tap(app.buttons["labels.layout"], app: app)
        assertContains("50 × 14 mm", element: app.descendants(matching: .any)["labels.paper"])
        let preview = app.images["labels.bitmapPreview"].firstMatch
        reveal(preview, app: app)
        XCTAssertTrue((preview.value as? String ?? "").contains("50 × 14 mm"),
                      "Inventory drafts and their initial preview use the remembered physical size")
        tap(app.buttons["labels.close"], app: app)
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        assertBalances(app: app)
        openTopLoaderInventory(app: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        assertNoBluetoothPrompt(app: app)
    }

    func testPricePositionPersistsAcrossPreparationPathsAndDoesNotRedrawSavedLabels() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        openTopLoaderInventory(app: app)
        let stockAID = inventoryID(of: inventory("Stock A", app: app))
        openPriceTags(app: app)
        tap(app.buttons["priceTags.printer"], app: app)
        let defaults = app.segmentedControls["labelPrinter.pricePosition"]
        tap(defaults.buttons["Price Left"], app: app)
        XCTAssertTrue(defaults.buttons["Price Left"].isSelected)
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        assertContains("Price Left", element: app.staticTexts["priceTags.pricePosition"])
        tap(app.buttons["priceTags.custom"], app: app)
        let customPosition = app.segmentedControls["customLabels.pricePosition"]
        XCTAssertTrue(customPosition.buttons["Price Left"].isSelected)
        enter("5", field: app.textFields["customLabels.price"], app: app)
        enter("2", field: app.textFields["customLabels.copies"], app: app)
        tap(app.buttons["customLabels.keyboardDone"], app: app)
        let customPreview = app.images["customLabels.preview"].firstMatch
        reveal(customPreview, app: app)
        XCTAssertTrue((customPreview.value as? String ?? "").contains("Price Left"))
        tap(app.buttons["customLabels.prepare"], app: app)
        assertContains("0/2 completed", element: app.staticTexts["labelQueue.progress"])
        let entry = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "labelQueue.entry.")).firstMatch
        revealInForegroundQueue(entry, app: app)
        let queuedID = entry.identifier
        entry.tap()
        XCTAssertTrue(app.navigationBars["Queued Label"].waitForExistence(timeout: 5))
        let queuedPreview = app.images["labels.bitmapPreview"].firstMatch
        reveal(queuedPreview, app: app)
        let queuedArtwork = queuedPreview.screenshot().pngRepresentation
        UITestInteraction.tapToolbar(app.navigationBars["Queued Label"].buttons["Done"], in: app)
        let savedDefault = app.segmentedControls["labelPrinter.pricePosition"]
        revealInForegroundQueue(savedDefault, towardTop: true, app: app)
        savedDefault.buttons["Price Right"].tap()
        let sameEntry = app.collectionViews["labelQueue.screen"].buttons[queuedID]
        revealInForegroundQueue(sameEntry, app: app)
        sameEntry.tap()
        XCTAssertTrue(app.navigationBars["Queued Label"].waitForExistence(timeout: 5))
        reveal(queuedPreview, app: app)
        XCTAssertEqual(queuedPreview.screenshot().pngRepresentation, queuedArtwork,
                       "Changing the default layout cannot redraw an already prepared label")
        UITestInteraction.tapToolbar(app.navigationBars["Queued Label"].buttons["Done"], in: app)
        assertContains("0/2 completed", element: app.staticTexts["labelQueue.progress"])
        backFromPrintScreen("Label Print Queue", app: app)
        XCTAssertTrue(app.navigationBars["Custom Price Tag"].waitForExistence(timeout: 5))
        reveal(customPreview, app: app)
        XCTAssertTrue((customPreview.value as? String ?? "").contains("Price Right"), "New previews follow the changed position")
        XCTAssertTrue(app.buttons["customLabels.prepare"].isEnabled)
        XCTAssertTrue(app.buttons["customLabels.reviewQueue"].waitForExistence(timeout: 5))
        tap(customPosition.buttons["Price Left"], app: app)
        backFromPrintScreen("Custom Price Tag", app: app)

        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        tap(app.buttons["show.priceTags"], app: app)
        assertContains("Price Left", element: app.staticTexts["priceTags.pricePosition"])
        tap(app.buttons["priceTags.printer"], app: app)
        reveal(defaults, app: app)
        XCTAssertTrue(defaults.buttons["Price Left"].isSelected, "The chosen side survives restarting the app")
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        tap(app.buttons["priceTags.custom"], app: app)
        XCTAssertTrue(customPosition.buttons["Price Left"].isSelected)
        enter("7", field: app.textFields["customLabels.price"], app: app)
        tap(app.buttons["customLabels.keyboardDone"], app: app)
        reveal(customPreview, app: app)
        XCTAssertTrue((customPreview.value as? String ?? "").contains("Price Left"))
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        tap(app.buttons["priceTags.bulk"], app: app)
        XCTAssertTrue(customPosition.buttons["Price Left"].isSelected)
        reveal(customPreview, app: app)
        XCTAssertTrue((customPreview.value as? String ?? "").contains("2 for $1"))
        XCTAssertTrue((customPreview.value as? String ?? "").contains("Price Left"))
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        tap(app.buttons["priceTags.all"], app: app)
        tap(app.buttons["labels.layout"], app: app)
        let batchPosition = app.segmentedControls["labels.pricePosition"]
        reveal(batchPosition, app: app)
        XCTAssertTrue(batchPosition.buttons["Price Left"].isSelected)
        let batchPreview = app.images["labels.bitmapPreview"].firstMatch
        reveal(batchPreview, app: app)
        XCTAssertTrue((batchPreview.value as? String ?? "").contains("Price Left"))
        tap(app.buttons["labels.style"], app: app)
        tap(app.buttons["Card details"], app: app)
        XCTAssertFalse(batchPosition.exists, "Classic card details keep their existing layout")
        reveal(batchPreview, app: app)
        XCTAssertFalse((batchPreview.value as? String ?? "").contains("Price Left"))
        tap(app.buttons["labels.close"], app: app)
        tap(app.buttons["priceTags.chooseCards"], app: app)
        tap(app.buttons["labels.select." + stockAID], app: app)
        tap(app.buttons["labels.layout"], app: app)
        let rememberedStyle = app.buttons["labels.style"]
        reveal(rememberedStyle, app: app)
        XCTAssertEqual(rememberedStyle.value as? String, "Card details")
        XCTAssertFalse(batchPosition.exists)
        tap(rememberedStyle, app: app)
        tap(app.buttons["PokéDen price"], app: app)
        reveal(batchPosition, app: app)
        XCTAssertTrue(batchPosition.buttons["Price Left"].isSelected, "Newly selected inventory drafts use the remembered side")
        tap(app.buttons["labels.edit." + stockAID], app: app)
        XCTAssertTrue(app.navigationBars["Edit Label"].waitForExistence(timeout: 5))
        reveal(batchPreview, app: app)
        XCTAssertTrue((batchPreview.value as? String ?? "").contains("Price Left"))
        tap(app.buttons["labels.editor.save"], app: app)
        tap(app.buttons["labels.prepare"], app: app)
        tap(app.buttons["labels.replaceDraft"], app: app)
        assertContains("0/1 completed", element: app.staticTexts["labelQueue.progress"])
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
        XCTAssertFalse(app.buttons["labelQueue.pause"].exists)
        closeBatchToInventory(app: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        assertContains("Qty 2", element: inventory("Stock A", app: app))
        assertContains("$35.00", element: inventory("Stock A", app: app))
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        assertBalances(app: app)
        assertNoBluetoothPrompt(app: app)
    }

    func testUnavailableRollEstimateStaysUnknownAcrossPrinterScreensAndDoesNotBlockPreparation() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        tap(app.buttons["show.priceTags"], app: app)
        assertContains("Estimated labels remaining: Unknown", element: app.staticTexts["priceTags.roll.estimate"])
        XCTAssertFalse(app.buttons["priceTags.roll.refresh"].isEnabled)
        XCTAssertFalse(app.staticTexts["priceTags.roll.warning"].exists)
        tap(app.buttons["priceTags.printer"], app: app)
        assertContains("Estimated labels remaining: Unknown", element: app.staticTexts["labelPrinter.roll.estimate"])
        XCTAssertFalse(app.buttons["labelPrinter.roll.refresh"].isEnabled)
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        tap(app.buttons["priceTags.custom"], app: app)
        enter("5", field: app.textFields["customLabels.price"], app: app)
        enter("3", field: app.textFields["customLabels.copies"], app: app)
        tap(app.buttons["customLabels.keyboardDone"], app: app)
        XCTAssertTrue(app.buttons["customLabels.prepare"].isEnabled, "An unavailable roll count does not block preparing labels")
        tap(app.buttons["customLabels.prepare"], app: app)
        assertContains("0/3 completed", element: app.staticTexts["labelQueue.progress"])
        let estimate = app.staticTexts["labelQueue.roll.estimate"]
        reveal(estimate, app: app)
        assertContains("Estimated labels remaining: Unknown", element: estimate)
        XCTAssertFalse(app.buttons["labelQueue.roll.refresh"].isEnabled)
        XCTAssertFalse(app.staticTexts["labelQueue.roll.warning"].exists, "An unknown count cannot claim the roll is empty or insufficient")
        clearQueue("labelQueue.clearQueue", app: app)
        assertContains("0/0 completed", element: app.staticTexts["labelQueue.progress"])
        reveal(estimate, app: app)
        assertContains("Estimated labels remaining: Unknown", element: estimate)
        XCTAssertFalse(app.buttons["labelQueue.roll.refresh"].isEnabled)
        assertNoBluetoothPrompt(app: app)
    }

    func testPaperModeCanBeChosenOfflineWithoutStartingBluetooth() {
        continueAfterFailure = false
        let app = launch()
        defer { restoreGapAndTerminate(app) }
        assertBalances(app: app)
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.printer"], app: app)
        XCTAssertTrue(app.navigationBars["Label Printer"].waitForExistence(timeout: 5))
        let mode = app.segmentedControls["labelPrinter.paperMode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 5))
        tapVisibleLabelControl(mode.buttons["Gap"], screen: "Label Printer", app: app)
        XCTAssertTrue(mode.buttons["Gap"].isSelected)
        let connection = app.staticTexts["labelPrinter.connection"]
        let status = app.staticTexts["labelPrinter.status"]
        let originalConnection = connection.label, originalStatus = status.label
        assertContains("not connected", element: connection)
        XCTAssertTrue(app.buttons["labelPrinter.applyPaperMode"].exists)
        XCTAssertTrue(app.buttons["labelPrinter.readPaperMode"].exists)
        XCTAssertFalse(app.buttons["labelPrinter.applyPaperMode"].isEnabled)
        XCTAssertFalse(app.buttons["labelPrinter.readPaperMode"].isEnabled)
        XCTAssertFalse(app.staticTexts["labelPrinter.paperModeStatus"].exists)

        tapVisibleLabelControl(mode.buttons["Transparent"], screen: "Label Printer", app: app)
        XCTAssertTrue(mode.buttons["Transparent"].isSelected)
        XCTAssertFalse(mode.buttons["Gap"].isSelected)
        XCTAssertEqual(connection.label, originalConnection)
        XCTAssertEqual(status.label, originalStatus, "Choosing paper offline cannot start a Bluetooth search or connection")
        XCTAssertFalse(app.buttons["labelPrinter.disconnect"].exists)
        XCTAssertFalse(app.buttons["labelPrinter.applyPaperMode"].isEnabled)
        XCTAssertFalse(app.buttons["labelPrinter.readPaperMode"].isEnabled)
        XCTAssertFalse(app.staticTexts["labelPrinter.paperModeStatus"].exists,
                       "Changing the preference alone must not claim to have configured a printer")
        assertNoBluetoothPrompt(app: app)
        tapVisibleLabelControl(mode.buttons["Gap"], screen: "Label Printer", app: app)
        XCTAssertTrue(mode.buttons["Gap"].isSelected)
        XCTAssertEqual(connection.label, originalConnection)
        XCTAssertEqual(status.label, originalStatus)
        backFromFocusedLabelScreen("Label Printer", app: app)
        backFromFocusedLabelScreen("Price Tags", app: app)
        assertBalances(app: app)
        openTopLoaderInventory(app: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
    }

    func testPaperModePreferenceAndUnprintedQueueSurviveRelaunch() {
        continueAfterFailure = false
        let app = launch()
        defer { restoreGapAndTerminate(app) }
        tap(app.buttons["show.priceTags"], app: app)
        prepareThreeCustomLabels(app: app)
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        assertContains("0/3 completed", element: app.staticTexts["labelQueue.progress"])
        assertContains("3", element: app.descendants(matching: .any)["labelQueue.totalCount"])
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
        XCTAssertFalse(app.buttons["labelQueue.pause"].exists)
        let queuedID = firstEntryInForegroundQueue(app: app).identifier
        backFromFocusedLabelScreen("Label Print Queue", app: app)
        XCTAssertTrue(app.navigationBars["Custom Price Tag"].waitForExistence(timeout: 5))
        backFromFocusedLabelScreen("Custom Price Tag", app: app)
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
        tap(app.buttons["priceTags.printer"], app: app)
        XCTAssertTrue(app.navigationBars["Label Printer"].waitForExistence(timeout: 5))
        let mode = app.segmentedControls["labelPrinter.paperMode"]
        let connection = app.staticTexts["labelPrinter.connection"]
        let status = app.staticTexts["labelPrinter.status"]
        tapVisibleLabelControl(mode.buttons["Gap"], screen: "Label Printer", app: app)
        XCTAssertTrue(mode.buttons["Gap"].isSelected)
        let originalConnection = connection.label, originalStatus = status.label
        assertContains("not connected", element: connection)
        tapVisibleLabelControl(mode.buttons["Transparent"], screen: "Label Printer", app: app)
        XCTAssertTrue(mode.buttons["Transparent"].isSelected)
        XCTAssertEqual(connection.label, originalConnection)
        XCTAssertEqual(status.label, originalStatus, "Choosing paper offline cannot start a Bluetooth search or connection")
        XCTAssertFalse(app.buttons["labelPrinter.applyPaperMode"].isEnabled)
        XCTAssertFalse(app.buttons["labelPrinter.readPaperMode"].isEnabled)
        assertNoBluetoothPrompt(app: app)

        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.printer"], app: app)
        XCTAssertTrue(app.navigationBars["Label Printer"].waitForExistence(timeout: 5))
        XCTAssertTrue(mode.buttons["Transparent"].isSelected, "The explicitly selected stock mode survives relaunch")
        XCTAssertEqual(connection.label, originalConnection)
        XCTAssertEqual(status.label, "Search for a NIIMBOT D110 or D110-M to connect.",
                       "The printer starts each process idle; connection status is not a saved preference")
        XCTAssertFalse(app.buttons["labelPrinter.disconnect"].exists)
        XCTAssertFalse(app.buttons["labelPrinter.applyPaperMode"].isEnabled)
        XCTAssertFalse(app.buttons["labelPrinter.readPaperMode"].isEnabled)
        assertNoBluetoothPrompt(app: app)
        let relaunchedStatus = status.label
        tapVisibleLabelControl(mode.buttons["Gap"], screen: "Label Printer", app: app)
        XCTAssertTrue(mode.buttons["Gap"].isSelected)
        XCTAssertEqual(connection.label, originalConnection)
        XCTAssertEqual(status.label, relaunchedStatus, "Changing paper mode must leave this process's idle status unchanged")
        backFromFocusedLabelScreen("Label Printer", app: app)
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
        tap(app.buttons["priceTags.queue"], app: app)
        assertContains("0/3 completed", element: app.staticTexts["labelQueue.progress"])
        XCTAssertEqual(firstEntryInForegroundQueue(app: app).identifier, queuedID)
        assertNoBluetoothPrompt(app: app)
    }

    func testPaperModeQueueReplacementPreservesLabelContentAndInventory() {
        continueAfterFailure = false
        let app = launch()
        defer { restoreGapAndTerminate(app) }
        assertBalances(app: app)
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.printer"], app: app)
        XCTAssertTrue(app.navigationBars["Label Printer"].waitForExistence(timeout: 5))
        let mode = app.segmentedControls["labelPrinter.paperMode"]
        let connection = app.staticTexts["labelPrinter.connection"]
        let status = app.staticTexts["labelPrinter.status"]
        let settingsConnection = connection.label, settingsStatus = status.label
        tapVisibleLabelControl(mode.buttons["Gap"], screen: "Label Printer", app: app)
        XCTAssertTrue(mode.buttons["Gap"].isSelected)
        assertContains("not connected", element: connection)
        XCTAssertEqual(connection.label, settingsConnection)
        XCTAssertEqual(status.label, settingsStatus)
        backFromFocusedLabelScreen("Label Printer", app: app)
        prepareThreeCustomLabels(app: app)
        let queued = firstEntryInForegroundQueue(app: app)
        let queuedID = queued.identifier, queuedDescription = queued.label
        assertContains("0/3 completed", element: app.staticTexts["labelQueue.progress"])
        backFromFocusedLabelScreen("Label Print Queue", app: app)
        XCTAssertTrue(app.navigationBars["Custom Price Tag"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["customLabels.clearQueue"].isEnabled)
        XCTAssertEqual(app.textFields["customLabels.price"].value as? String, "5")
        XCTAssertEqual(app.textFields["customLabels.copies"].value as? String, "3")
        // Replacing a pending batch from a new editor requires an explicit choice.
        backFromFocusedLabelScreen("Custom Price Tag", app: app)
        prepareThreeCustomLabels(app: app)
        tap(app.buttons["labels.replaceDraft"], app: app)
        revealInForegroundQueue(mode, app: app)
        XCTAssertTrue(mode.buttons["Gap"].isSelected, "Settings and the saved queue use the same paper preference")
        let queueConnection = connection.label, queueStatus = status.label
        assertContains("not connected", element: connection)
        XCTAssertEqual(connection.label, settingsConnection)
        tapVisibleLabelControl(mode.buttons["Transparent"], screen: "Label Print Queue", app: app)
        XCTAssertTrue(mode.buttons["Transparent"].isSelected)
        XCTAssertEqual(connection.label, queueConnection)
        XCTAssertEqual(status.label, queueStatus, "Changing the offline queue's mode cannot start Bluetooth")
        tapVisibleLabelControl(mode.buttons["Gap"], screen: "Label Print Queue", app: app)
        XCTAssertTrue(mode.buttons["Gap"].isSelected)
        XCTAssertEqual(connection.label, queueConnection)
        XCTAssertEqual(status.label, queueStatus, "Changing the offline queue's mode cannot start Bluetooth")
        XCTAssertFalse(app.buttons["labelPrinter.applyPaperMode"].isEnabled)
        XCTAssertFalse(app.buttons["labelPrinter.readPaperMode"].isEnabled)
        assertContains("0/3 completed", element: app.staticTexts["labelQueue.progress"])
        assertContains("3", element: app.descendants(matching: .any)["labelQueue.totalCount"])
        let replacement = firstEntryInForegroundQueue(app: app)
        XCTAssertNotEqual(replacement.identifier, queuedID, "A new batch requires an explicit preparation")
        XCTAssertEqual(replacement.label, queuedDescription, "Paper mode does not change the selected price or copy")
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
        XCTAssertFalse(app.buttons["labelQueue.pause"].exists)
        assertNoBluetoothPrompt(app: app)
        backFromFocusedLabelScreen("Label Print Queue", app: app)
        backFromFocusedLabelScreen("Custom Price Tag", app: app)
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
        backFromFocusedLabelScreen("Price Tags", app: app)
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 5))
        assertBalances(app: app)
        openTopLoaderInventory(app: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
    }

    func testGradedTagKeepsCardAndGradeInPrintOrderWithoutResearchAccount() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--label-print-progress-fixture=success-per-copy"])
        defer { app.terminate() }
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.graded"], app: app)
        XCTAssertTrue(app.navigationBars["Graded Price Tag"].waitForExistence(timeout: 5))
        let comps = app.buttons["customLabels.soldListings"]
        XCTAssertTrue(comps.waitForExistence(timeout: 5))
        XCTAssertFalse(comps.isEnabled)
        enter("Blastoise", field: app.textFields["customLabels.gradedCard"], app: app)
        enter("PSA 8", field: app.textFields["customLabels.grade"], app: app)
        tap(app.buttons["customLabels.keyboardDone"], app: app)
        XCTAssertTrue(comps.isEnabled, "An external search is optional. The fixture stays offline.")
        XCTAssertFalse(app.buttons["customLabels.print"].isEnabled)
        let lookup = app.buttons["customLabels.psaResearch"]
        XCTAssertTrue(UITestInteraction.reveal(lookup, in: app, towardTopWhenMissing: true))
        tap(lookup, app: app)
        XCTAssertTrue(app.buttons["psa.scan"].waitForExistence(timeout: 5))
        backFromFocusedLabelScreen("Research a PSA Slab", app: app)
        XCTAssertTrue(app.navigationBars["Graded Price Tag"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields["customLabels.gradedCard"].value as? String, "Blastoise")
        XCTAssertEqual(app.textFields["customLabels.grade"].value as? String, "PSA 8")
        enter("225", field: app.textFields["customLabels.price"], app: app)
        tap(app.buttons["customLabels.keyboardDone"], app: app)
        tap(app.buttons["customLabels.print"], app: app)
        assertLiveProgress("Confirmed printed: 0 of 1", app: app)
        let confirm = app.buttons["labelProgress.fixtureConfirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        tap(confirm, app: app)
        assertLiveProgress("Confirmed printed: 1 of 1", app: app)
        let finish = app.buttons["labelProgress.fixtureFinish"]
        XCTAssertTrue(finish.waitForExistence(timeout: 5))
        tap(finish, app: app)
        assertPrintOrder([("Blastoise · PSA 8", "$225.00")], app: app)
        tap(app.buttons["labelReceipt.done"], app: app)
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["Graded Price Tag"].exists)
        assertNoBluetoothPrompt(app: app)
    }

    func testCustomPrintStartsFromPreviewWithoutAQueueStepAndWaitsForFinalAcknowledgement() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--label-print-progress-fixture=success-per-copy"])
        defer { app.terminate() }
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.custom"], app: app)
        enter("5", field: app.textFields["customLabels.price"], app: app)
        enter("2", field: app.textFields["customLabels.copies"], app: app)
        tap(app.buttons["customLabels.keyboardDone"], app: app)
        XCTAssertTrue(app.images["customLabels.preview"].waitForExistence(timeout: 5))
        tap(app.buttons["customLabels.print"], app: app)
        assertLiveProgress("Confirmed printed: 0 of 2", app: app)
        XCTAssertFalse(app.navigationBars["Label Print Queue"].exists)
        tap(app.buttons["labelProgress.fixtureConfirm"], app: app)
        assertLiveProgress("Confirmed printed: 1 of 2", app: app)
        tap(app.buttons["labelProgress.fixtureConfirm"], app: app)
        assertLiveProgress("Confirmed printed: 2 of 2", app: app)
        XCTAssertFalse(app.navigationBars["Price Tags"].isHittable, "A full count still waits for the final printer reply")
        tap(app.buttons["labelProgress.fixtureFinish"], app: app)
        assertReturnedToPriceTags(app: app)
        XCTAssertEqual(app.buttons["priceTags.queue"].value as? String, "0")
        XCTAssertFalse(app.navigationBars["Custom Price Tag"].exists)
        assertNoBluetoothPrompt(app: app)
    }

    func testSelectedInventoryPrintsDirectlyAndCompletedReceiptsDoNotBlockCustomTags() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--label-print-progress-fixture=success"])
        defer { app.terminate() }
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.chooseCards"], app: app)
        let choice = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@", "labels.select.", "Stock B")).firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout: 5))
        tap(choice, app: app)
        XCTAssertTrue(app.collectionViews["labels.configuration"].waitForExistence(timeout: 5))
        tap(app.buttons["labels.print"], app: app)
        assertLiveProgress("Confirmed printed: 0 of 1", app: app)
        XCTAssertFalse(app.navigationBars["Label Print Queue"].exists)
        tap(app.buttons["labelProgress.fixtureConfirm"], app: app)
        tap(app.buttons["labelProgress.fixtureFinish"], app: app)
        assertPrintOrder([("Stock B", "$5.00")], app: app)
        tap(app.buttons["labelReceipt.done"], app: app)
        assertReturnedToPriceTags(app: app)
        XCTAssertEqual(app.buttons["priceTags.queue"].value as? String, "0", "Completed receipts are history, not waiting work")
        tap(app.buttons["priceTags.custom"], app: app)
        enter("7", field: app.textFields["customLabels.price"], app: app)
        tap(app.buttons["customLabels.keyboardDone"], app: app)
        XCTAssertFalse(app.buttons["customLabels.reviewQueue"].exists, "Completed inventory receipts cannot block a new custom job")
        XCTAssertTrue(app.buttons["customLabels.print"].isEnabled)
        tap(app.buttons["customLabels.print"], app: app)
        assertLiveProgress("Confirmed printed: 0 of 1", app: app)
        tap(app.buttons["labelProgress.fixtureConfirm"], app: app)
        tap(app.buttons["labelProgress.fixtureFinish"], app: app)
        assertReturnedToPriceTags(app: app)
        tap(app.buttons["priceTags.lastPrintOrder"], app: app)
        assertPrintOrder([("Stock B", "$5.00")], app: app)
        tap(app.buttons["labelReceipt.done"], app: app)
        assertNoBluetoothPrompt(app: app)
    }

    func testAddAndPrepareOpensOnlyNewCopiesAndReturnsToTheList() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--show-offer-checkout-fixture", "--label-print-progress-fixture=success"])
        defer { app.terminate() }
        tap(app.buttons["showFixture.reviewOffer"], app: app)
        tap(app.buttons["list.addOwnedInventory"], app: app)
        tap(app.buttons["list.addAndPrepareTags"], app: app)
        XCTAssertTrue(app.collectionViews["labels.configuration"].waitForExistence(timeout: 8))
        assertContains("1 label", element: app.staticTexts["labels.totalCount"])
        XCTAssertFalse(app.navigationBars["Label Print Queue"].exists)
        XCTAssertFalse(app.buttons["labelProgress.fixtureConfirm"].exists)
        tap(app.buttons["labels.print"], app: app)
        XCTAssertTrue(app.buttons["labelProgress.fixtureConfirm"].waitForExistence(timeout: 8))
        tap(app.buttons["labelProgress.fixtureConfirm"], app: app)
        tap(app.buttons["labelProgress.fixtureFinish"], app: app)
        assertPrintOrder([("Trade 5", "$6.00")], app: app)
        assertContains("Unassigned", element: app.buttons["labelReceipt.row.1"])
        tap(app.buttons["labelReceipt.done"], app: app)
        XCTAssertTrue(app.buttons["list.printPriceTags"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["list.addOwnedInventory"].exists)
        assertNoBluetoothPrompt(app: app)
    }

    func testSavedListPrintShowsCardAndStickerBeforeReturningToList() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--show-offer-checkout-fixture", "--label-print-progress-fixture=success"])
        defer { app.terminate() }
        tap(app.buttons["showFixture.reviewOffer"], app: app)
        tap(app.buttons["list.printPriceTags"], app: app)
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
        tap(app.buttons["savedListTags.layout"], app: app)
        let style = app.buttons["savedListTags.style"]
        XCTAssertTrue(style.waitForExistence(timeout: 5))
        XCTAssertEqual(style.value as? String, "PokéDen price")
        tap(app.buttons["savedListTags.print"], app: app)
        tap(app.buttons["labelProgress.fixtureConfirm"], app: app)
        tap(app.buttons["labelProgress.fixtureFinish"], app: app)
        // The $6.25 market price rounds down to a $6 sticker.
        assertPrintOrder([("Trade 5", "$6.00")], app: app)
        assertContains("Synthetic set", element: app.buttons["labelReceipt.row.1"])
        tap(app.buttons["labelReceipt.done"], app: app)
        XCTAssertTrue(app.buttons["list.addOwnedInventory"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["Label Print Queue"].exists)

        // Explicit reprint via saved batch must complete at the same list, too.
        tap(app.buttons["list.printPriceTags"], app: app)
        let mode = app.buttons["savedListTags.mode"]
        tap(mode, app: app)
        tap(app.buttons["Missing Tags"], app: app)
        assertContains("0 labels", element: app.staticTexts["savedListTags.count"])
        XCTAssertFalse(app.buttons["savedListTags.print"].isEnabled)
        XCTAssertFalse(app.buttons["savedListTags.prepare"].isEnabled)
        tap(mode, app: app)
        tap(app.buttons["All Cards"], app: app)
        assertContains("1 label", element: app.staticTexts["savedListTags.count"])
        tap(app.buttons["savedListTags.prepare"], app: app)
        assertContains("0/1 completed", element: app.staticTexts["labelQueue.progress"])
        tap(app.buttons["labelQueue.print"], app: app)
        tap(app.buttons["labelProgress.fixtureConfirm"], app: app)
        tap(app.buttons["labelProgress.fixtureFinish"], app: app)
        assertPrintOrder([("Trade 5", "$6.00")], app: app)
        tap(app.buttons["labelReceipt.done"], app: app)
        XCTAssertTrue(app.buttons["list.addOwnedInventory"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["savedListTags.print"].exists)
        XCTAssertFalse(app.navigationBars["Label Print Queue"].exists)
        assertNoBluetoothPrompt(app: app)
    }

    func testDirectPrintFailureRetainsUncertainLabelsAndRequiresCheckingBeforeRetry() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--label-print-progress-fixture=failure"])
        defer { app.terminate() }
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.custom"], app: app)
        enter("5", field: app.textFields["customLabels.price"], app: app)
        tap(app.buttons["customLabels.keyboardDone"], app: app)
        tap(app.buttons["customLabels.print"], app: app)
        assertLiveProgress("Confirmed printed: 0 of 1", app: app)
        tap(app.buttons["labelProgress.fixtureConfirm"], app: app)
        XCTAssertTrue(app.buttons["labelProgress.reviewQueue"].waitForExistence(timeout: 5))
        tap(app.buttons["labelProgress.reviewQueue"], app: app)
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        assertContains("0/1 completed", element: app.staticTexts["labelQueue.progress"])
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
        let selection = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "labelQueue.select.")).firstMatch
        reveal(selection, app: app); tap(selection, app: app)
        assertManualRetryVisible(in: app)
        tap(app.buttons["labelQueue.retrySelected"], app: app)
        XCTAssertTrue(app.navigationBars["Check Before Retrying"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["labelQueue.confirmRetry"].isEnabled, "Uncertain physical output still requires explicit checking")
        assertNoBluetoothPrompt(app: app)
    }

    func testCustomPrintingShowsProgressWaitsForFinalAcknowledgementAndReturnsToPriceTags() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--label-print-progress-fixture=success-per-copy"])
        defer { app.terminate() }
        prepareProgressFixture(app: app, copies: "3")
        tap(app.buttons["labelQueue.print"], app: app)
        assertLiveProgress("Confirmed printed: 0 of 3", app: app)
        tap(app.buttons["labelProgress.fixtureConfirm"], app: app)
        assertLiveProgress("Confirmed printed: 1 of 3", app: app)
        XCTAssertFalse(app.buttons["labelProgress.fixtureFinish"].exists,
                       "The first receipt must update the sheet before the next label or final acknowledgement")
        tap(app.buttons["labelProgress.fixtureConfirm"], app: app)
        assertLiveProgress("Confirmed printed: 2 of 3", app: app)
        tap(app.buttons["labelProgress.fixtureConfirm"], app: app)
        assertLiveProgress("Confirmed printed: 3 of 3", app: app)
        assertContains("Finishing print job", element: app.staticTexts["labelProgress.status"])
        XCTAssertTrue(app.buttons["labelProgress.pause"].exists,
                      "The final printer acknowledgement still owns the active job after the counter reaches its total")
        tap(app.buttons["labelProgress.fixtureFinish"], app: app)
        assertReturnedToPriceTags(app: app)
        XCTAssertFalse(app.navigationBars["Custom Price Tag"].exists)
        tap(app.buttons["priceTags.queue"], app: app)
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        assertEmptyPrintQueue(app: app)
        XCTAssertFalse(app.buttons["labelProgress.pause"].exists,
                       "A finished custom job clears its queue without opening progress again")
        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.queue"], app: app)
        assertEmptyPrintQueue(app: app)
        backFromPrintScreen("Label Print Queue", app: app)
        tap(app.buttons["priceTags.custom"], app: app)
        enter("7", field: app.textFields["customLabels.price"], app: app)
        tap(app.buttons["customLabels.keyboardDone"], app: app)
        XCTAssertFalse(app.buttons["customLabels.reviewQueue"].exists)
        XCTAssertTrue(app.buttons["customLabels.prepare"].isEnabled)
        tap(app.buttons["customLabels.prepare"], app: app)
        assertContains("0/1 completed", element: app.staticTexts["labelQueue.progress"])
        assertContains("$7.00", element: firstEntryInForegroundQueue(app: app))
        assertNoBluetoothPrompt(app: app)
    }

    func testUploadProgressStaysSeparateFromConfirmedPhysicalCopiesAndFinalAcknowledgement() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--label-print-progress-fixture=success-upload"])
        defer { app.terminate() }
        prepareProgressFixture(app: app, copies: "3")
        tap(app.buttons["labelQueue.print"], app: app)
        assertLiveProgress("Confirmed printed: 0 of 3", app: app)
        assertUploadProgress("0%", app: app)
        assertContains("Sending labels 1–3", element: app.staticTexts["labelProgress.uploadRange"])
        tap(app.buttons["labelProgress.fixtureUpload"], app: app)
        assertUploadProgress("50%", app: app)
        assertLiveProgress("Confirmed printed: 0 of 3", app: app)
        XCTAssertFalse(app.buttons["labelProgress.fixtureConfirm"].exists)
        tap(app.buttons["labelProgress.fixtureUpload"], app: app)
        assertUploadProgress("100%", app: app)
        assertLiveProgress("Confirmed printed: 0 of 3", app: app)
        XCTAssertFalse(app.buttons["labelProgress.fixtureFinish"].exists,
                       "Accepted image data is not physical completion or final job acknowledgement")
        tap(app.buttons["labelProgress.fixtureUpload"], app: app)
        XCTAssertTrue(app.buttons["labelProgress.fixtureConfirm"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.progressIndicators["labelProgress.uploadBar"].exists)
        assertContains("Waiting for printer confirmation", element: app.staticTexts["labelProgress.status"])
        assertLiveProgress("Confirmed printed: 0 of 3", app: app)
        for count in 1...3 {
            tap(app.buttons["labelProgress.fixtureConfirm"], app: app)
            assertLiveProgress("Confirmed printed: \(count) of 3", app: app)
        }
        assertContains("Finishing print job", element: app.staticTexts["labelProgress.status"])
        XCTAssertTrue(app.buttons["labelProgress.pause"].exists)
        tap(app.buttons["labelProgress.fixtureFinish"], app: app)
        assertReturnedToPriceTags(app: app)
        assertNoBluetoothPrompt(app: app)
    }

    func testPauseDuringUploadKeepsEveryUnconfirmedCopyAvailableForReview() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--label-print-progress-fixture=success-upload"])
        defer { app.terminate() }
        prepareProgressFixture(app: app, copies: "2")
        tap(app.buttons["labelQueue.print"], app: app)
        assertUploadProgress("0%", app: app)
        tap(app.buttons["labelProgress.fixtureUpload"], app: app)
        assertUploadProgress("50%", app: app)
        tap(app.buttons["labelProgress.pause"], app: app)
        XCTAssertTrue(app.buttons["labelProgress.reviewQueue"].waitForExistence(timeout: 5))
        assertLiveProgress("Confirmed printed: 0 of 2", app: app)
        XCTAssertFalse(app.progressIndicators["labelProgress.uploadBar"].exists)
        XCTAssertFalse(app.buttons["labelProgress.fixtureFinish"].exists)
        tap(app.buttons["labelProgress.reviewQueue"], app: app)
        assertContains("0/2 completed", element: app.staticTexts["labelQueue.progress"])
        assertManualRetryVisible(in: app)
        assertNoBluetoothPrompt(app: app)
    }

    func testQueuedPrintOrderMatchesSortedCopiesAndKeepsAppliedLabelsAcrossRelaunch() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--label-print-progress-fixture=success"])
        defer { app.terminate() }
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.all"], app: app)
        tap(app.buttons["labels.prepare"], app: app)
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        let sort = app.collectionViews["labelQueue.screen"].buttons["labelQueue.sortOrder"]
        revealInForegroundQueue(sort, app: app)
        tapVisibleLabelControl(sort, screen: "Label Print Queue", app: app)
        tap(app.buttons["Price: Low to High"], app: app)
        assertForegroundQueueCardOrder(["Stock B", "Stock A", "Stock A"], app: app)
        tap(app.buttons["labelQueue.print"], app: app)
        tap(app.buttons["labelProgress.fixtureConfirm"], app: app)
        assertContains("Finishing print job", element: app.staticTexts["labelProgress.status"])
        XCTAssertFalse(app.buttons["labelReceipt.done"].exists)
        tap(app.buttons["labelProgress.fixtureFinish"], app: app)
        let expected: [(name: String, price: String)] = [
            ("Stock B", "$5.00"), ("Stock A", "$35.00"), ("Stock A", "$35.00")
        ]
        assertPrintOrder(expected, app: app)
        let firstCopy = app.buttons["labelReceipt.row.2"]
        let secondCopy = app.buttons["labelReceipt.row.3"]
        XCTAssertTrue(firstCopy.label.localizedCaseInsensitiveContains("Copy 1"))
        XCTAssertTrue(secondCopy.label.localizedCaseInsensitiveContains("Copy 2"))
        XCTAssertEqual(firstCopy.value as? String, "Not applied")
        tap(firstCopy, app: app)
        let applied = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Applied"), object: firstCopy)
        XCTAssertEqual(XCTWaiter.wait(for: [applied], timeout: 5), .completed)
        XCTAssertEqual(secondCopy.value as? String, "Not applied")
        tap(app.buttons["labelReceipt.done"], app: app)
        assertReturnedToPriceTags(app: app)
        XCTAssertFalse(app.buttons["labels.close"].exists)
        tap(app.buttons["priceTags.queue"], app: app)
        assertContains("3/3 completed", element: app.staticTexts["labelQueue.progress"])

        app.terminate()
        app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.lastPrintOrder"], app: app)
        assertPrintOrder(expected, app: app)
        XCTAssertEqual(firstCopy.value as? String, "Applied")
        XCTAssertEqual(secondCopy.value as? String, "Not applied")
        tap(app.buttons["labelReceipt.done"], app: app)
        assertNoBluetoothPrompt(app: app)
    }

    func testPausedInventoryPrintShowsOnlyConfirmedLabelsAndAllowsQueueReview() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--label-print-progress-fixture=success-per-copy"])
        defer { app.terminate() }
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.all"], app: app)
        tap(app.buttons["labels.print"], app: app)
        assertLiveProgress("Confirmed printed: 0 of 3", app: app)
        tap(app.buttons["labelProgress.fixtureConfirm"], app: app)
        assertLiveProgress("Confirmed printed: 1 of 3", app: app)
        tap(app.buttons["labelProgress.pause"], app: app)
        XCTAssertTrue(app.buttons["labelProgress.reviewQueue"].waitForExistence(timeout: 5))
        assertPrintOrder([("Stock A", "$35.00")], app: app)
        tap(app.buttons["labelProgress.reviewQueue"], app: app)
        assertContains("1/3 completed", element: app.staticTexts["labelQueue.progress"])
        tap(app.buttons["labelQueue.printOrder"], app: app)
        assertPrintOrder([("Stock A", "$35.00")], app: app)
        tap(app.buttons["labelReceipt.done"], app: app)
        assertContains("1/3 completed", element: app.staticTexts["labelQueue.progress"])
        XCTAssertFalse(app.buttons["labelProgress.fixtureConfirm"].exists, "Review never resumes a paused send")
        assertManualRetryVisible(in: app)
        assertNoBluetoothPrompt(app: app)
    }

    func testPauseKeepsProgressForQueueReviewInsteadOfReturningToPriceTags() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--label-print-progress-fixture=success"])
        defer { app.terminate() }
        prepareProgressFixture(app: app, copies: "2")
        tap(app.buttons["labelQueue.print"], app: app)
        XCTAssertTrue(app.buttons["labelProgress.fixtureConfirm"].waitForExistence(timeout: 5))
        tap(app.buttons["labelProgress.pause"], app: app)
        XCTAssertTrue(app.buttons["labelProgress.reviewQueue"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["labelProgress.fixtureFinish"].exists)
        tap(app.buttons["labelProgress.reviewQueue"], app: app)
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        assertContains("0/2 completed", element: app.staticTexts["labelQueue.progress"])
        assertManualRetryVisible(in: app)
        assertNoBluetoothPrompt(app: app)
    }

    func testPrintingFailureStaysAvailableForReviewWithoutAutomaticRetryOrNavigation() {
        continueAfterFailure = false
        let app = launch(extraArguments: ["--label-print-progress-fixture=failure-upload"])
        defer { app.terminate() }
        prepareProgressFixture(app: app, copies: "2")
        tap(app.buttons["labelQueue.print"], app: app)
        assertUploadProgress("0%", app: app)
        tap(app.buttons["labelProgress.fixtureUpload"], app: app)
        assertUploadProgress("50%", app: app)
        tap(app.buttons["labelProgress.fixtureUpload"], app: app)
        XCTAssertTrue(app.buttons["labelProgress.reviewQueue"].waitForExistence(timeout: 5))
        assertLiveProgress("Confirmed printed: 0 of 2", app: app)
        XCTAssertFalse(app.progressIndicators["labelProgress.uploadBar"].exists)
        tap(app.buttons["labelProgress.reviewQueue"], app: app)
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        assertContains("0/2 completed", element: app.staticTexts["labelQueue.progress"])
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
        assertManualRetryVisible(in: app)
        assertNoBluetoothPrompt(app: app)
    }

    /// These focused scenarios already know the active screen. Resolve that
    /// screen's native control instead of traversing every covered navigation bar.
    private func tapVisibleLabelControl(_ element: XCUIElement, screen: String, app: XCUIApplication,
                                        file: StaticString = #filePath, line: UInt = #line) {
        guard app.navigationBars[screen].firstMatch.waitForExistence(timeout: 5),
              element.waitForExistence(timeout: 5), element.isEnabled, element.isHittable else {
            XCTFail("Expected a visible enabled control on \(screen)", file: file, line: line)
            return
        }
        let frame = element.frame
        guard frame.width > 0, frame.height > 0, app.windows.firstMatch.frame.contains(frame) else {
            XCTFail("The \(screen) control must be entirely inside the foreground window", file: file, line: line)
            return
        }
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func enterLabelValue(_ value: String, field: XCUIElement, screen: String, app: XCUIApplication) {
        if !field.exists || !field.isHittable { reveal(field, app: app) }
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists, field.exists, field.frame.maxY > keyboard.frame.minY {
            reveal(field, app: app)
        }
        tapVisibleLabelControl(field, screen: screen, app: app)
        if let existing = field.value as? String, !existing.isEmpty,
           existing != field.placeholderValue || existing.allSatisfy({ $0.isNumber }) {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count))
        }
        if !value.isEmpty { field.typeText(value) }
    }

    private func backFromFocusedLabelScreen(_ title: String, app: XCUIApplication) {
        tapVisibleLabelControl(app.navigationBars[title].buttons.element(boundBy: 0), screen: title, app: app)
    }

    private func prepareThreeCustomLabels(app: XCUIApplication) {
        tap(app.buttons["priceTags.custom"], app: app)
        enterLabelValue("5", field: app.textFields["customLabels.price"], screen: "Custom Price Tag", app: app)
        enterLabelValue("3", field: app.textFields["customLabels.copies"], screen: "Custom Price Tag", app: app)
        tapVisibleLabelControl(app.buttons["customLabels.keyboardDone"], screen: "Custom Price Tag", app: app)
        tapVisibleLabelControl(app.buttons["customLabels.prepare"], screen: "Custom Price Tag", app: app)
    }

    private func restoreGapAndTerminate(_ app: XCUIApplication) {
        let gap = app.segmentedControls["labelPrinter.paperMode"].buttons["Gap"]
        if app.state == .runningForeground && gap.exists && gap.isHittable { gap.tap() }
        app.terminate()
    }

    private func openSingleCardLabelDetails(app: XCUIApplication) -> String {
        assertBalances(app: app)
        openTopLoaderInventory(app: app)
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        let row = inventory("Stock A", app: app)
        let inventoryID = inventoryID(of: row)
        tapVisibleLabelControl(row, screen: "Show Inventory", app: app)
        XCTAssertTrue(app.navigationBars["Card Research"].waitForExistence(timeout: 5))
        let market = app.segmentedControls["cardResearch.section"].buttons["Market"]
        XCTAssertTrue(market.waitForExistence(timeout: 5)); XCTAssertTrue(market.isSelected)
        tapVisibleLabelControl(app.descendants(matching: .any).matching(identifier: "cardResearch.options").firstMatch,
                               screen: "Card Research", app: app)
        tapVisibleLabelControl(app.buttons["cardResearch.inventoryDetails"], screen: "Card Research", app: app)
        XCTAssertTrue(app.navigationBars["Card Details"].waitForExistence(timeout: 5))
        assertContains("$35.00", element: app.staticTexts["$35.00"])
        assertContains("Cost unknown", element: app.descendants(matching: .any)["inventory.cost"])
        tapVisibleLabelControl(app.descendants(matching: .any).matching(identifier: "inventory.options").firstMatch,
                               screen: "Card Details", app: app)
        tapVisibleLabelControl(app.buttons["inventory.printLabel"], screen: "Card Details", app: app)
        XCTAssertTrue(app.collectionViews["labels.configuration"].waitForExistence(timeout: 5))
        assertContains("1 label", element: app.staticTexts["labels.totalCount"])
        tap(app.buttons["labels.layout"], app: app)
        tap(app.buttons["labels.style"], app: app)
        tap(app.buttons["Card details"], app: app)
        tap(app.buttons["labels.layout"], app: app)
        return inventoryID
    }

    private func assertSingleCardInventoryUnchanged(app: XCUIApplication) {
        XCTAssertTrue(app.navigationBars["Card Details"].waitForExistence(timeout: 5))
        reveal(app.staticTexts["$35.00"], app: app)
        XCTAssertTrue(app.staticTexts["$35.00"].exists, "Label price edits must not change the saved market price")
        assertContains("Cost unknown", element: app.descendants(matching: .any)["inventory.cost"])
        backFromFocusedLabelScreen("Card Details", app: app)
        XCTAssertTrue(app.navigationBars["Card Research"].waitForExistence(timeout: 5))
        backFromFocusedLabelScreen("Card Research", app: app)
        XCTAssertTrue(app.navigationBars["Show Inventory"].waitForExistence(timeout: 5))
        assertContains("3 copies available", element: app.staticTexts["showInventory.quantity"])
        backFromFocusedLabelScreen("Show Inventory", app: app)
        assertBalances(app: app)
        assertNoBluetoothPrompt(app: app)
    }

    private func backFromPrintScreen(_ title: String, app: XCUIApplication) {
        let bar = app.navigationBars[title]
        XCTAssertTrue(bar.waitForExistence(timeout: 5))
        UITestInteraction.tapToolbar(bar.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
    }

    /// Observe both valid background states for the whole wait. Sequential
    /// waits can miss background arriving while only suspension is being checked.
    private func waitForBackground(_ app: XCUIApplication, timeout: TimeInterval = 10) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            let state = app.state
            if state == .runningBackground || state == .runningBackgroundSuspended { return true }
            guard state != .notRunning, ProcessInfo.processInfo.systemUptime < deadline else { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    private func assertPrintOrderChoice(_ expected: String, element: XCUIElement,
                                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 5), file: file, line: line)
        let shown = element.label + " " + (element.value as? String ?? "")
        XCTAssertTrue(shown.contains(expected), "Expected print order \(expected), received \(shown)", file: file, line: line)
    }

    private func revealInPrintList(_ element: XCUIElement, list: XCUIElement,
                                   file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(list.waitForExistence(timeout: 5), file: file, line: line)
        for _ in 0..<6 {
            if element.exists && element.isHittable { break }
            list.swipeUp()
        }
        XCTAssertTrue(element.exists && element.isHittable, "Expected a control in the foreground print list", file: file, line: line)
    }

    /// A lazy edit row can be reported hittable while its tap point is behind
    /// Preview or Save Batch. Keep the complete row above both actions.
    private func openInventoryLabelEditor(_ edit: XCUIElement, app: XCUIApplication,
                                          file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let navigationBar = app.navigationBars["Price Tags"].firstMatch
        let list = app.collectionViews["labels.configuration"]
        let footer = app.buttons["labels.continueReview"]
        guard navigationBar.waitForExistence(timeout: 5), list.waitForExistence(timeout: 5),
              footer.waitForExistence(timeout: 5), list.isHittable, footer.isHittable else {
            XCTFail("Expected the foreground Price Tags list and its fixed Preview action", file: file, line: line)
            return false
        }
        for attempt in 0...8 {
            let window = app.windows.firstMatch.frame
            let listFrame = list.frame.intersection(window)
            let top = max(listFrame.minY, navigationBar.frame.maxY)
            let bottom = min(listFrame.maxY, footer.frame.minY) - 8
            let viewport = CGRect(x: listFrame.minX, y: top, width: listFrame.width, height: max(0, bottom - top))
            if edit.exists, edit.isHittable, edit.frame.width > 0, edit.frame.height > 0,
               viewport.contains(edit.frame) {
                edit.tap()
                guard app.navigationBars["Edit Label"].waitForExistence(timeout: 5),
                      app.textFields["labels.editor.price"].waitForExistence(timeout: 5) else {
                    XCTFail("Selecting the visible card row must open Edit Label and its price field", file: file, line: line)
                    return false
                }
                return true
            }
            guard attempt < 8, viewport.width > 100, viewport.height > 100 else { break }
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let x = viewport.minX + viewport.width * 0.97
            let start = origin.withOffset(CGVector(dx: x, dy: viewport.minY + viewport.height * 0.77))
            let end = origin.withOffset(CGVector(dx: x, dy: viewport.minY + viewport.height * 0.24))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        XCTFail("The card edit row must be fully visible above the fixed Preview action", file: file, line: line)
        return false
    }

    /// XCTest can call a List switch hittable while its tap point is beneath a
    /// safe-area footer. Scroll the actual review list before interacting with it.
    private func revealInReviewAboveFooter(_ element: XCUIElement, list: XCUIElement,
                                          footer: XCUIElement, app: XCUIApplication,
                                          file: StaticString = #filePath, line: UInt = #line) -> Bool {
        guard list.waitForExistence(timeout: 5), footer.waitForExistence(timeout: 5) else {
            XCTFail("Expected the foreground review list and its fixed action", file: file, line: line)
            return false
        }
        for _ in 0..<6 {
            let window = app.windows.firstMatch.frame
            let listFrame = list.frame.intersection(window)
            let top = max(listFrame.minY, app.navigationBars["Review Labels"].frame.maxY)
            let bottom = min(listFrame.maxY, footer.frame.minY) - 8
            let viewport = CGRect(x: listFrame.minX, y: top, width: listFrame.width, height: max(0, bottom - top))
            if element.exists, element.isHittable, element.frame.height > 0, viewport.contains(element.frame) { return true }
            list.swipeUp()
        }
        XCTFail("The review control must be fully visible above the fixed Prepare footer", file: file, line: line)
        return false
    }

    private func assertForegroundQueueCardOrder(_ expected: [String], app: XCUIApplication,
                                                file: StaticString = #filePath, line: UInt = #line) {
        let queue = app.collectionViews["labelQueue.screen"]
        XCTAssertTrue(queue.waitForExistence(timeout: 5), file: file, line: line)
        let entries = queue.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "labelQueue.entry."))
        for _ in 0..<6 {
            if entries.count == expected.count { break }
            queue.swipeUp()
        }
        let rows = entries.allElementsBoundByIndex
        XCTAssertEqual(rows.count, expected.count, "Every selected card must reach the prepared queue", file: file, line: line)
        for (row, name) in zip(rows, expected) { assertContains(name, element: row, file: file, line: line) }
    }

    private func dismissInventoryPrintSheet(app: XCUIApplication) {
        let bar = app.navigationBars["Label Print Queue"]
        XCTAssertTrue(bar.waitForExistence(timeout: 5))
        let start = bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        let end = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9))
        start.press(forDuration: 0.1, thenDragTo: end)
    }

    private func assertEmptyPrintQueue(app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5), file: file, line: line)
        assertContains("0/0 completed", element: app.staticTexts["labelQueue.progress"], file: file, line: line)
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled, file: file, line: line)
        XCTAssertFalse(app.collectionViews["labelQueue.screen"].buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "labelQueue.entry.")).firstMatch.exists, file: file, line: line)
    }

    private func firstEntryInForegroundQueue(app: XCUIApplication) -> XCUIElement {
        let queue = app.collectionViews["labelQueue.screen"]
        XCTAssertTrue(queue.waitForExistence(timeout: 5))
        let entry = queue.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "labelQueue.entry.")).firstMatch
        revealInForegroundQueue(entry, app: app)
        return entry
    }

    private func revealInForegroundQueue(_ element: XCUIElement, towardTop: Bool = false, app: XCUIApplication) {
        let queue = app.collectionViews["labelQueue.screen"]
        let navigationBar = app.navigationBars["Label Print Queue"]
        let progress = app.staticTexts["labelQueue.progress"]
        guard queue.waitForExistence(timeout: 5), navigationBar.waitForExistence(timeout: 5),
              progress.waitForExistence(timeout: 5) else {
            XCTFail("Expected the foreground queue and its fixed print footer")
            return
        }
        for attempt in 0..<12 {
            let window = app.windows.firstMatch.frame
            let listFrame = queue.frame.intersection(window)
            let top = max(listFrame.minY, navigationBar.frame.maxY) + 8
            let bottom = min(listFrame.maxY, progress.frame.minY - 12)
            let viewport = CGRect(x: listFrame.minX, y: top, width: listFrame.width,
                                  height: max(0, bottom - top))
            let frame = element.exists ? element.frame : .zero
            if queue.isHittable, element.exists, element.isHittable,
               frame.width > 0, frame.height > 0, viewport.contains(frame) { return }
            guard attempt < 11, viewport.width > 0, viewport.height > 44 else { break }
            let scrollTowardTop = frame.width > 0 && frame.height > 0
                ? frame.midY < viewport.midY : towardTop
            let origin = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
            let x = viewport.minX + viewport.width * 0.97 - window.minX
            let upper = viewport.minY + viewport.height * 0.28 - window.minY
            let lower = viewport.minY + viewport.height * 0.72 - window.minY
            let start = origin.withOffset(CGVector(dx: x, dy: scrollTowardTop ? upper : lower))
            let end = origin.withOffset(CGVector(dx: x, dy: scrollTowardTop ? lower : upper))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        XCTFail("Expected the complete control above the foreground queue's fixed print footer")
    }

    private func assertManualRetryVisible(in app: XCUIApplication,
                                          file: StaticString = #filePath, line: UInt = #line) {
        let retry = app.buttons["labelQueue.retrySelected"]
        let foregroundQueue = app.collectionViews["labelQueue.screen"]
        XCTAssertTrue(foregroundQueue.waitForExistence(timeout: 5), file: file, line: line)
        for _ in 0..<12 {
            if retry.exists && retry.frame.height > 0 && foregroundQueue.frame.contains(retry.frame)
                && retry.frame.maxY < app.staticTexts["labelQueue.progress"].frame.minY - 12 { break }
            if retry.exists && retry.frame.height > 0 && retry.frame.minY < foregroundQueue.frame.minY { foregroundQueue.swipeDown() }
            else { foregroundQueue.swipeUp() }
        }
        XCTAssertTrue(retry.exists, file: file, line: line)
        XCTAssertTrue(retry.frame.height > 0 && foregroundQueue.frame.contains(retry.frame),
                      "The retry control must occupy the foreground queue", file: file, line: line)
        XCTAssertLessThan(retry.frame.maxY, app.staticTexts["labelQueue.progress"].frame.minY - 12,
                          "The retry control must be visible above the fixed print footer", file: file, line: line)
    }

    private func failFixtureUploadAndReviewQueue(app: XCUIApplication) {
        app.buttons["labelQueue.print"].tap()
        XCTAssertTrue(app.buttons["labelProgress.fixtureUpload"].waitForExistence(timeout: 5))
        app.buttons["labelProgress.fixtureUpload"].tap()
        assertUploadProgress("50%", app: app)
        app.buttons["labelProgress.fixtureUpload"].tap()
        XCTAssertTrue(app.buttons["labelProgress.reviewQueue"].waitForExistence(timeout: 5))
        app.buttons["labelProgress.reviewQueue"].tap()
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
    }

    private func prepareProgressFixture(app: XCUIApplication, copies: String) {
        tap(app.buttons["show.priceTags"], app: app)
        tap(app.buttons["priceTags.custom"], app: app)
        enter("5", field: app.textFields["customLabels.price"], app: app)
        enter(copies, field: app.textFields["customLabels.copies"], app: app)
        XCTAssertEqual(app.textFields["customLabels.copies"].value as? String, copies,
                       "Replace the existing copy count before preparing the print fixture")
        tap(app.buttons["customLabels.keyboardDone"], app: app)
        tap(app.buttons["customLabels.prepare"], app: app)
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["labelProgress.pause"].exists, "Preparation never starts a print job")
        XCTAssertTrue(app.buttons["labelQueue.print"].isEnabled)
    }

    /// Reading accessibility state is passive: revealing or scrolling the list
    /// here could refresh the destination and hide a first-navigation failure.
    private func assertInventoryReadyWithoutInteraction(price: String, labels: Int, app: XCUIApplication,
                                                        file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.collectionViews["labels.configuration"].waitForExistence(timeout: 5), file: file, line: line)
        assertContains(labels == 1 ? "1 label" : "\(labels) labels", element: app.staticTexts["labels.totalCount"], file: file, line: line)
        let prepare = app.buttons["labels.prepare"]
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND isEnabled == true AND isHittable == true"), object: prepare)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed,
                       "Prepare must work before touching a layout control or scrolling", file: file, line: line)
        let configuration = app.collectionViews["labels.configuration"]
        XCTAssertTrue(configuration.waitForExistence(timeout: 10), file: file, line: line)
        let preview = configuration.images["labels.bitmapPreview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 15),
                      "The initial preview must appear without a refresh gesture", file: file, line: line)
        // The image and its draft description are published together. Read one
        // scoped snapshot instead of repeatedly resolving a global Image query
        // through a short Foundation predicate deadline on a slow simulator.
        let shown = preview.value as? String ?? ""
        XCTAssertTrue(shown.contains("PokéDen price") && shown.contains(price),
                      "Expected the current selection's initial \(price) preview, received \(shown)", file: file, line: line)
    }

    private func assertInitialInventoryPreview(_ price: String, app: XCUIApplication,
                                               file: StaticString = #filePath, line: UInt = #line) {
        let preview = app.images["labels.bitmapPreview"].firstMatch
        reveal(preview, app: app, file: file, line: line)
        XCTAssertTrue(preview.waitForExistence(timeout: 5),
                      "Selected cards must show their default preview before any layout control is changed", file: file, line: line)
        let rendered = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value CONTAINS %@ AND value CONTAINS %@", "PokéDen price", price), object: preview)
        XCTAssertEqual(XCTWaiter.wait(for: [rendered], timeout: 5), .completed,
                       "Expected the selected card's initial PokéDen \(price) preview", file: file, line: line)
    }

    private func assertUploadProgress(_ expected: String, app: XCUIApplication,
                                      file: StaticString = #filePath, line: UInt = #line) {
        let value = app.staticTexts["labelProgress.uploadPercent"]
        XCTAssertTrue(value.waitForExistence(timeout: 5), file: file, line: line)
        let update = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", expected), object: value)
        XCTAssertEqual(XCTWaiter.wait(for: [update], timeout: 5), .completed,
                       "Expected upload progress \(expected), received \(value.label)", file: file, line: line)
        XCTAssertTrue(app.progressIndicators["labelProgress.uploadBar"].exists, file: file, line: line)
    }

    private func assertLiveProgress(_ expected: String, app: XCUIApplication,
                                    file: StaticString = #filePath, line: UInt = #line) {
        let count = app.staticTexts["labelProgress.count"]
        XCTAssertTrue(count.waitForExistence(timeout: 5), file: file, line: line)
        let update = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", expected), object: count)
        XCTAssertEqual(XCTWaiter.wait(for: [update], timeout: 5), .completed,
                       "Expected live progress \(expected), received \(count.label)", file: file, line: line)
    }

    private func assertPrintOrder(_ labels: [(name: String, price: String)], app: XCUIApplication,
                                  file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.navigationBars["Print Order"].waitForExistence(timeout: 5), file: file, line: line)
        for (index, label) in labels.enumerated() {
            let row = app.buttons["labelReceipt.row.\(index + 1)"]
            if !row.exists { reveal(row, app: app, file: file, line: line) }
            XCTAssertTrue(row.exists, file: file, line: line)
            let description = row.label
            for detail in ["Label \(index + 1)", label.name, label.price] {
                XCTAssertTrue(description.contains(detail), "Expected \(detail) in \(description)", file: file, line: line)
            }
        }
        XCTAssertFalse(app.buttons["labelReceipt.row.\(labels.count + 1)"].exists, file: file, line: line)
    }

    private func assertReturnedToPriceTags(app: XCUIApplication) {
        XCTAssertTrue(app.navigationBars["Price Tags"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(UITestInteraction.reveal(app.buttons["priceTags.custom"], in: app, towardTopWhenMissing: true))
        XCTAssertFalse(app.collectionViews["labels.configuration"].exists)
        XCTAssertFalse(app.buttons["labelProgress.pause"].exists)
    }

    private func launch(extraArguments: [String] = [], mixedGames: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        app.launchArguments = ["--show-transactions-ui-fixture", "--show-transactions-fixture-id=" + UUID().uuidString,
                               "--uitest-disable-printer-auto-connect"] + extraArguments
        if mixedGames { app.launchArguments.append("--inventory-games-fixture") }
        app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        return app
    }

    private func clearQueue(_ identifier: String, app: XCUIApplication) {
        tap(app.buttons[identifier], app: app)
        tap(app.buttons[identifier + ".confirm"], app: app)
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while true {
            let button = app.buttons[identifier]
            let frame = button.exists ? button.frame : .zero
            if !app.buttons[identifier + ".confirm"].exists, !app.buttons[identifier + ".cancel"].exists,
               button.exists, !button.isEnabled, frame.width > 0, frame.height > 0,
               app.windows.firstMatch.frame.contains(frame) { return }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                XCTFail("Clearing must dismiss confirmation and disable the visible empty-queue action")
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    private func chooseGame(_ game: String, picker: XCUIElement, app: XCUIApplication) {
        tap(picker, app: app)
        tap(app.buttons[game], app: app)
        assertGameChoice(game, picker: picker)
    }

    private func assertGameChoice(_ game: String, picker: XCUIElement,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let selected = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", game, game), object: picker)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed,
                       "Expected selected game \(game)", file: file, line: line)
    }

    private func assertNoPrintingPricePrompts(app: XCUIApplication,
                                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(app.switches["labels.acknowledgePricingWarnings"].exists, file: file, line: line)
        XCTAssertFalse(app.buttons["labels.useSuggestedPrices"].exists, file: file, line: line)
        XCTAssertFalse(app.buttons["labels.editor.useSuggestedPrice"].exists, file: file, line: line)
        XCTAssertFalse(app.buttons["labels.pricingSettings"].exists, file: file, line: line)
    }

    private func openBatch(app: XCUIApplication) {
        openPriceTags(app: app)
        tap(app.buttons["priceTags.chooseCards"], app: app)
    }

    private func openTopLoaderInventory(app: XCUIApplication) {
        tap(app.buttons["show.inventory"], app: app)
        XCTAssertTrue(UITestInteraction.selectInventoryScope("topLoaders", in: app))
    }

    private func openPriceTags(app: XCUIApplication) {
        XCTAssertTrue(app.navigationBars["Show Inventory"].waitForExistence(timeout: 5))
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 5))
        tap(app.buttons["show.priceTags"], app: app)
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
    }

    private func closeBatchToInventory(app: XCUIApplication) {
        tap(app.buttons["labels.close"], app: app)
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 5))
        openTopLoaderInventory(app: app)
        XCTAssertTrue(app.navigationBars["Show Inventory"].waitForExistence(timeout: 5))
    }

    private func assertUnstartedQueue(app: XCUIApplication) {
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        assertContains("0/2 completed", element: app.staticTexts["labelQueue.progress"])
        assertContains("2", element: app.descendants(matching: .any)["labelQueue.totalCount"])
        assertContains("40 × 12 mm", element: app.descendants(matching: .any)["labelQueue.paper"])
        assertContains("PokéDen price", element: app.descendants(matching: .any)["labelQueue.style"])
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
        XCTAssertFalse(app.buttons["labelQueue.pause"].exists)
        let status = app.staticTexts["labelPrinter.status"]
        reveal(status, app: app)
        assertContains("Search for a NIIMBOT D110", element: status)
        assertNoBluetoothPrompt(app: app)
    }

    private func assertBalances(app: XCUIApplication) {
        tap(app.buttons["budget.summary"], app: app)
        assertContains("$300.00", element: app.staticTexts["budget.available"])
        assertContains("$0.00", element: app.staticTexts["budget.saved"])
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
    }

    private func assertNoBluetoothPrompt(app: XCUIApplication) {
        let bluetooth = NSPredicate(format: "label CONTAINS[c] %@", "Bluetooth")
        XCTAssertFalse(app.alerts.matching(bluetooth).firstMatch.exists)
        XCTAssertFalse(XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.matching(bluetooth).firstMatch.exists)
    }

    private func inventory(_ name: String, app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@", "showInventory.item.", name)).firstMatch
    }

    private func inventoryID(of row: XCUIElement) -> String {
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        let value = String(row.identifier.dropFirst("showInventory.item.".count))
        XCTAssertNotNil(UUID(uuidString: value))
        return value
    }

    private func assertContains(_ value: String, element: XCUIElement,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 5), file: file, line: line)
        let text = element.label + " " + element.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
        XCTAssertTrue(text.contains(value), "Expected \(value), received \(text)", file: file, line: line)
    }

    private func attachLabelHierarchyIfMissing(_ element: XCUIElement, name: String, app: XCUIApplication) {
        guard !element.waitForExistence(timeout: 5) else { return }
        let hierarchy = app.debugDescription
        XCTContext.runActivity(named: name) { activity in
            let attachment = XCTAttachment(string: hierarchy)
            attachment.name = name
            attachment.lifetime = .keepAlways
            activity.add(attachment)
        }
    }

    private func enter(_ value: String, field: XCUIElement, app: XCUIApplication) {
        tap(field, app: app)
        if let existing = field.value as? String, !existing.isEmpty,
           existing != field.placeholderValue || existing.allSatisfy({ $0.isNumber }) {
            // A real numeric default can equal its placeholder (copies starts
            // at "1"). It must still be replaced rather than appended to.
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count))
        }
        if !value.isEmpty { field.typeText(value) }
    }

    private func reveal(_ element: XCUIElement, app: XCUIApplication,
                        file: StaticString = #filePath, line: UInt = #line) {
        UITestInteraction.reveal(element, in: app, file: file, line: line)
    }

    private func tap(_ element: XCUIElement, app: XCUIApplication,
                     file: StaticString = #filePath, line: UInt = #line) {
        UITestInteraction.tap(element, in: app, file: file, line: line)
    }
}
