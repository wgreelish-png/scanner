import XCTest

/// Keep each walkthrough independent so a broken route doesn't prevent review
/// of the other seller screens. Only the simulated printer can receive a job.
@MainActor final class ReviewSellerUITests: XCTestCase {
    func testListsAndSavedMarket() {
        let app = openLists()
        XCTAssertEqual(app.staticTexts["savedLists.count"].label, "1")
        XCTAssertEqual(app.staticTexts["savedLists.market"].label, "$25.00")
        reviewCapture(app, "20-my-lists", "My Lists")

        openSavedList(in: app)
        XCTAssertTrue(app.staticTexts["$25.00 market"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.segmentedControls["list.section"].buttons["Cards"].isSelected)
        reviewCapture(app, "21-saved-list", "Saved cards and market total")
    }

    func testLongListAndCheckoutControls() {
        let app = openShow(["--show-offer-checkout-fixture", "--show-transactions-large-incoming"])
        UITestInteraction.tap(app.buttons["showFixture.reviewOffer"], in: app)
        XCTAssertTrue(app.navigationBars["Review & Offer"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["list.quantity"].label.contains("80 cards"))
        reviewCapture(app, "25-long-list", "Long scanned list with pinned actions")

        UITestInteraction.tap(app.buttons["list.recordTransaction"], in: app)
        let cash = app.buttons["showTransaction.editOfferCashAmount"]
        XCTAssertTrue(cash.waitForExistence(timeout: 5))
        let record = app.buttons["showTransaction.record"]
        reviewCapture(app, "52-long-checkout", "Checkout with 80 cards")
        XCTAssertTrue(cash.isHittable)
        XCTAssertTrue(record.isHittable)
        XCTAssertFalse(record.isEnabled)
    }

    func testOfferAndPurchaseReceipt() {
        let app = openScannedList()
        let offer = app.segmentedControls["list.section"].buttons["Offer"]
        UITestInteraction.tap(offer, in: app)
        XCTAssertTrue(offer.isSelected)
        XCTAssertFalse(app.textFields["list.search"].exists)
        reviewCapture(app, "22-offer", "Cash offer for a scanned list")

        let transaction = app.buttons["list.recordTransaction"]
        UITestInteraction.tap(transaction, in: app)
        XCTAssertTrue(app.navigationBars["Confirm Transaction"].waitForExistence(timeout: 5))
        let record = app.buttons["showTransaction.record"]
        let cash = app.buttons["showTransaction.editOfferCashAmount"]
        XCTAssertTrue(cash.waitForExistence(timeout: 5))
        XCTAssertEqual(cash.value as? String, "Not entered")
        XCTAssertFalse(record.isEnabled, "Cash must be confirmed before recording a purchase")
        UITestInteraction.tap(app.buttons["showTransaction.useCalculatedOffer"], in: app)
        XCTAssertEqual(cash.value as? String, "4")
        XCTAssertTrue(record.isEnabled)
        reviewCapture(app, "50-confirm-purchase", "Confirm a purchase at the rounded cash offer")

        UITestInteraction.tap(record, in: app)
        XCTAssertTrue(app.navigationBars["Review & Offer"].waitForExistence(timeout: 5))
        XCTAssertEqual(transaction.label, "View Transaction")
        XCTAssertTrue(app.staticTexts["$6.25 market"].exists, "Recording cash must preserve the market reference")
        UITestInteraction.tap(transaction, in: app)
        XCTAssertTrue(app.navigationBars["Transaction Receipt"].waitForExistence(timeout: 5))
        let paid = app.descendants(matching: .any)["showTransaction.receipt.paid"]
        UITestInteraction.reveal(paid, in: app)
        let amounts = [paid.label, paid.value as? String ?? ""] + paid.staticTexts.allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(amounts.contains { $0.contains("$4.00") })
        reviewCapture(app, "51-purchase-receipt", "Purchase receipt and cash paid")
    }

    func testCardResearchAndEditor() {
        let app = openLists()
        openSavedList(in: app)
        UITestInteraction.tap(app.buttons["list.card.10000000-0000-0000-0000-000000000001"], in: app)
        XCTAssertTrue(app.navigationBars["Card Research"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.segmentedControls["cardResearch.section"].buttons["Market"].isSelected)
        XCTAssertEqual(app.staticTexts["cardResearch.name"].label, "Navigation Draft Card")
        reviewCapture(app, "23-card-research", "Card Research from a saved list")

        let options = app.descendants(matching: .any).matching(identifier: "cardResearch.options").firstMatch
        UITestInteraction.tapToolbar(options, in: app)
        UITestInteraction.tap(app.buttons["cardResearch.editCard"], in: app)
        XCTAssertTrue(app.navigationBars["Card Details"].waitForExistence(timeout: 5))
        let price = app.staticTexts["cardEditor.marketPrice"]
        XCTAssertTrue(price.waitForExistence(timeout: 5))
        XCTAssertEqual(price.label, "$25.00")
        reviewCapture(app, "24-card-details", "Edit a saved card")
    }

    func testPriceTagsWithoutPrinter() {
        let app = openTags()
        let sample = app.images["labels.bitmapPreview"].firstMatch
        XCTAssertTrue(sample.waitForExistence(timeout: 15))
        XCTAssertTrue((sample.value as? String ?? "").contains("Seller WILL"))
        XCTAssertTrue(app.buttons["savedListTags.continueReview"].isEnabled)
        XCTAssertFalse(app.buttons["savedListTags.print"].isEnabled)
        reviewCapture(app, "30-price-tags", "Price Tags without a connected printer")

        // Only the expansion button carries the layout identifier.
        let layout = app.buttons["savedListTags.layout"].firstMatch
        UITestInteraction.tap(layout, in: app, identifier: "savedListTags.layout")
        // The adjacent "Style" text can precede the picker in the hierarchy.
        let style = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND elementType != %@", "savedListTags.style",
            NSNumber(value: XCUIElement.ElementType.staticText.rawValue))).firstMatch
        XCTAssertTrue(style.waitForExistence(timeout: 5), "Label layout must expand to show Style")
        UITestInteraction.reveal(style, in: app, identifier: "savedListTags.style")
        XCTAssertEqual(style.value as? String, "PokéDen price")
        XCTAssertEqual(layout.value as? String, "Expanded")
        reviewCapture(app, "31-tag-layout", "Label layout and copies")
    }

    func testTagSelectionEditorAndPreview() {
        let app = openTags()
        let preview = app.buttons["savedListTags.continueReview"]
        let count = app.staticTexts["savedListTags.count"]
        guard tapTagRow(app.buttons["savedListTags.clearSelection"], above: preview, in: app) else { return }
        assertTagSelection(count, equals: "0 labels", preview: preview, enabled: false)
        guard tapTagRow(app.buttons["savedListTags.selectResults"], above: preview, in: app) else { return }
        assertTagSelection(count, equals: "1 label", preview: preview, enabled: true)
        let edit = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "savedListTags.editor.")).firstMatch
        UITestInteraction.reveal(edit, in: app, identifier: "savedListTags.editor")
        XCTAssertEqual(edit.label, "Edit & Preview")
        reviewCapture(app, "32-tag-selection", "Select cards for labels")

        // Recheck the editor after the audit, which can scroll the list.
        guard tapTagRow(edit, above: preview, in: app) else { return }
        // A bitmap is also visible before expanding the row. Check the
        // actual editor and its rounded value before capturing the preview.
        let prompt = "Whole-dollar price or blank"
        let price = app.textFields.matching(NSPredicate(
            format: "placeholderValue == %@ OR label == %@", prompt, prompt)).firstMatch
        XCTAssertTrue(price.waitForExistence(timeout: 5), "Trade 5 must open its inline price editor")
        XCTAssertEqual(edit.label, "Hide Details")
        XCTAssertEqual(price.value as? String, "6.00")
        let sticker = app.images["labels.bitmapPreview"].firstMatch
        XCTAssertTrue(sticker.waitForExistence(timeout: 15))
        UITestInteraction.reveal(sticker, in: app)
        XCTAssertTrue((sticker.value as? String ?? "").contains("Seller WILL"))
        reviewCapture(app, "33-tag-editor", "Individual price and label preview")

        UITestInteraction.tap(preview, in: app)
        XCTAssertTrue(app.navigationBars["Preview"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Trade 5"].waitForExistence(timeout: 5))
        let batchTag = app.images["labels.bitmapPreview"].firstMatch
        XCTAssertTrue(batchTag.waitForExistence(timeout: 15))
        XCTAssertTrue((batchTag.value as? String ?? "").contains("Seller WILL"))
        XCTAssertFalse(app.buttons["savedListTags.previewPrint"].isEnabled)
        reviewCapture(app, "34-tag-preview", "Batch preview in scan order")
    }

    func testSimulatedPrintOrder() {
        let app = openTags(simulatePrinter: true)
        UITestInteraction.tap(app.buttons["savedListTags.print"], in: app)
        UITestInteraction.tap(app.buttons["labelProgress.fixtureConfirm"], in: app)
        UITestInteraction.tap(app.buttons["labelProgress.fixtureFinish"], in: app)
        XCTAssertTrue(app.navigationBars["Print Order"].waitForExistence(timeout: 5))
        let first = app.buttons["labelReceipt.row.1"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(first.label.contains("Trade 5") && first.label.contains("$6.00"))
        XCTAssertFalse(app.buttons["labelReceipt.row.2"].exists)
        reviewCapture(app, "35-print-order", "Print Order after a simulated print")
    }

    func testShowInventoryAndSale() {
        let app = openShow()
        XCTAssertTrue(app.buttons["show.inventory"].waitForExistence(timeout: 5))
        reviewCapture(app, "40-show", "Show dashboard")

        UITestInteraction.tap(app.buttons["show.inventory"], in: app)
        XCTAssertTrue(app.navigationBars["Show Inventory"].waitForExistence(timeout: 5))
        let scope = menu("showInventory.chooseLocation", label: "Choose inventory", in: app)
        XCTAssertTrue(scope.waitForExistence(timeout: 5), "Inventory location picker is missing")
        UITestInteraction.tap(scope, in: app, identifier: "showInventory.chooseLocation")
        let topLoaders = app.buttons.matching(NSPredicate(
            format: "identifier == %@ OR label == %@", "showInventory.location.topLoaders", "Toploaders")).firstMatch
        XCTAssertTrue(topLoaders.waitForExistence(timeout: 5), "Toploaders must be a location option")
        XCTAssertTrue(topLoaders.isEnabled)
        topLoaders.tap()
        let selected = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND value == %@", "Toploaders"), object: scope)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed, "Scope must switch to Toploaders")
        let quantity = app.staticTexts["showInventory.quantity"]
        XCTAssertTrue(quantity.waitForExistence(timeout: 5))
        XCTAssertTrue(quantity.label.contains("3 cards available"))
        reviewCapture(app, "41-inventory", "Toploaders inventory")

        UITestInteraction.tap(app.buttons["showInventory.select"], in: app)
        for name in ["Stock A", "Stock B"] {
            let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@",
                                                       "showInventory.item.", name)).firstMatch
            UITestInteraction.tap(row, in: app)
            XCTAssertTrue(row.isSelected)
        }
        XCTAssertTrue(app.staticTexts["showInventory.selectedQuantity"].label.contains("2 selected"))
        reviewCapture(app, "42-inventory-selection", "Inventory selection for a sale")

        UITestInteraction.tap(app.buttons["showInventory.recordTransaction"], in: app)
        XCTAssertTrue(app.navigationBars["Confirm Transaction"].waitForExistence(timeout: 5))
        let cart = app.buttons["showTransaction.selectInventory"]
        UITestInteraction.reveal(cart, in: app)
        XCTAssertEqual(cart.value as? String, "2 selected")
        XCTAssertFalse(app.buttons["showTransaction.record"].isEnabled)
        reviewCapture(app, "43-sale", "Confirm a sale before entering cash")
    }

    private func tapTagRow(_ button: XCUIElement, above preview: XCUIElement, in app: XCUIApplication,
                           file: StaticString = #filePath, line: UInt = #line) -> Bool {
        guard preview.waitForExistence(timeout: 5) else {
            XCTFail("Price Tags preview footer is missing", file: file, line: line)
            return false
        }
        guard UITestInteraction.reveal(button, in: app, file: file, line: line) else { return false }
        // A hittable row can sit behind the footer. Its top padding is 8 points.
        if button.frame.maxY >= preview.frame.minY - 8 {
            guard UITestInteraction.scrollContent(in: app, towardTop: false, file: file, line: line),
                  UITestInteraction.reveal(button, in: app, file: file, line: line) else { return false }
        }
        guard button.isEnabled, button.frame.midY < preview.frame.minY - 8 else {
            XCTFail("Cannot tap \(button.identifier) at \(button.frame) above Preview \(preview.frame)",
                    file: file, line: line)
            return false
        }
        button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        return true
    }

    private func assertTagSelection(_ count: XCUIElement, equals expected: String, preview: XCUIElement,
                                    enabled: Bool, file: StaticString = #filePath, line: UInt = #line) {
        let countReady = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND label == %@", expected), object: count)
        let previewReady = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == %@", NSNumber(value: enabled)), object: preview)
        XCTAssertEqual(XCTWaiter.wait(for: [countReady, previewReady], timeout: 5), .completed,
                       "Expected \(expected) with Preview enabled=\(enabled), got \(count.label) enabled=\(preview.isEnabled)",
                       file: file, line: line)
    }

    private func menu(_ identifier: String, label: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ OR label == %@", identifier, label)).firstMatch
    }

    private func openLists() -> XCUIApplication {
        continueAfterFailure = false
        let app = reviewLaunch(["--uitest-persistent-navigation"])
        XCTAssertTrue(app.tabBars.buttons["Lists"].waitForExistence(timeout: 10))
        UITestInteraction.tapToolbar(app.tabBars.buttons["Lists"], in: app)
        XCTAssertTrue(app.staticTexts["Navigation Test List"].waitForExistence(timeout: 5))
        return app
    }

    private func openSavedList(in app: XCUIApplication) {
        UITestInteraction.tap(app.staticTexts["Navigation Test List"], in: app)
        XCTAssertTrue(app.navigationBars["Navigation Test List"].waitForExistence(timeout: 5))
    }

    private func openShow(_ extra: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = reviewLaunch(["--show-transactions-ui-fixture", "--show-transactions-fixture-id=" + UUID().uuidString] + extra)
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        return app
    }

    private func openScannedList(simulatePrinter: Bool = false, illustrated: Bool = false) -> XCUIApplication {
        var arguments = ["--show-offer-checkout-fixture"]
        if illustrated { arguments.append("--uitest-illustrated-label") }
        if simulatePrinter { arguments.append("--label-print-progress-fixture=success") }
        let app = openShow(arguments)
        UITestInteraction.tap(app.buttons["showFixture.reviewOffer"], in: app)
        XCTAssertTrue(app.navigationBars["Review & Offer"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["$6.25 market"].waitForExistence(timeout: 5))
        return app
    }

    private func openTags(simulatePrinter: Bool = false) -> XCUIApplication {
        let app = openScannedList(simulatePrinter: simulatePrinter, illustrated: true)
        UITestInteraction.tap(app.buttons["list.printPriceTags"], in: app)
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
        let count = app.staticTexts["savedListTags.count"]
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        XCTAssertEqual(count.label, "1 label")
        return app
    }
}
