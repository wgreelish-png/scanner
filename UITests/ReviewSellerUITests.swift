import XCTest

/// Keep each walkthrough independent so a broken route doesn't prevent review
/// of the other seller screens. Only the simulated printer can receive a job.
@MainActor final class ReviewSellerUITests: XCTestCase {
    func testListsAndSavedMarket() {
        let app = openLists()
        XCTAssertEqual(app.staticTexts["savedLists.count"].label, "1")
        XCTAssertEqual(app.staticTexts["savedLists.market"].label, "$25.00")
        XCTAssertFalse(app.staticTexts["No status"].exists)
        XCTAssertTrue(app.staticTexts["Saved market value"].exists)
        reviewCapture(app, "20-my-lists", "My Lists")

        openSavedList(in: app)
        XCTAssertTrue(app.staticTexts["$25.00 market"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.segmentedControls["list.section"].buttons["Cards"].isSelected)
        XCTAssertEqual(app.staticTexts["list.quantity"].label, "1 card")
        XCTAssertTrue(app.navigationBars["Navigation Test List"].exists)
        XCTAssertTrue(app.buttons["list.continueScanning"].isHittable)
        XCTAssertTrue(app.buttons["list.recordTransaction"].isHittable)
        XCTAssertTrue(app.buttons["list.printPriceTags"].isHittable)
        reviewCapture(app, "21-saved-list", "Saved cards and market total")
    }

    func testNewListAndEmptyState() {
        let app = openLists()
        UITestInteraction.tapToolbar(app.buttons["savedLists.newList"], in: app)
        let name = app.textFields["savedLists.newName"]
        let create = app.buttons["savedLists.create"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertFalse(create.isEnabled)
        let title = "Saturday inventory"
        UITestInteraction.tap(name, in: app)
        name.typeText(title + "\n")
        XCTAssertEqual(name.value as? String, title)
        XCTAssertTrue(create.isEnabled)
        reviewCapture(app, "100-new-list", "Name a new list")

        UITestInteraction.tapToolbar(create, in: app)
        let saved = app.cells.containing(.staticText, identifier: title).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        UITestInteraction.tap(saved, in: app)
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["list.quantity"].label, "0 cards")
        XCTAssertFalse(app.staticTexts["list.outcomeValue"].exists)
        XCTAssertTrue(app.buttons["list.searchAndAdd"].isEnabled)
        reviewCapture(app, "101-empty-list", "Add the first card to a new list")
    }

    func testListSelectionAndDeleteReview() {
        let app = reviewLaunch(["--uitest-bulk-list-delete"])
        XCTAssertTrue(app.navigationBars["My Lists"].waitForExistence(timeout: 10))
        UITestInteraction.tapToolbar(app.buttons["savedLists.selectionMode"], in: app)
        let delete = app.buttons["savedLists.deleteSelected"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        XCTAssertFalse(delete.isEnabled)
        for name in ["Bulk Fixture Alpha", "Bulk Fixture Beta"] {
            UITestInteraction.tap(app.buttons["savedLists.select." + name], in: app)
        }
        XCTAssertEqual(delete.label, "Delete Selected (2)")
        XCTAssertTrue(delete.isEnabled)
        reviewCapture(app, "102-list-selection", "Select multiple lists")

        UITestInteraction.tap(delete, in: app)
        XCTAssertTrue(app.navigationBars["Delete Selected Lists"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["bulkDeletion.confirm"].isHittable)
        XCTAssertTrue(app.buttons["bulkDeletion.cancel"].isEnabled)
        reviewCapture(app, "103-delete-lists", "Review the selected lists before deleting")
        UITestInteraction.tapToolbar(app.buttons["bulkDeletion.cancel"], in: app)
        XCTAssertTrue(app.navigationBars["My Lists"].waitForExistence(timeout: 5))
        XCTAssertEqual(delete.label, "Delete Selected (2)")
        XCTAssertEqual(app.staticTexts["savedLists.count"].label, "3")
    }

    func testListOutcomeAndOptions() {
        let app = openLists()
        openSavedList(in: app)
        let status = app.staticTexts["list.outcomeValue"]
        XCTAssertFalse(status.exists)
        UITestInteraction.tap(app.segmentedControls["list.section"].buttons["Offer"], in: app)
        UITestInteraction.tap(app.buttons["list.nothingHappened"], in: app)
        let recorded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Nothing Happened"),
                                                 object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [recorded], timeout: 5), .completed)
        XCTAssertTrue(app.staticTexts["list.outcomeRecordedAt"].exists)
        XCTAssertEqual(app.buttons["list.recordTransaction"].label, "Record Transaction")
        reviewCapture(app, "104-list-outcome", "Mark a deal that did not go ahead")

        UITestInteraction.tapToolbar(app.navigationBars.buttons["list.options"], in: app)
        let clear = menu("list.clearOutcome", label: "Clear List Outcome", in: app)
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        XCTAssertTrue(clear.isEnabled)
        reviewCapture(app, "105-list-options", "Options for a list with a recorded outcome")
    }

    func testManualSearchAndConfirmation() {
        // The catalog and pricing provider are deterministic. Only the actual
        // search and confirmation screens belong in the review gallery.
        let app = reviewLaunch(["--uitest-manual-add"])
        XCTAssertTrue(app.buttons["manualAdd.open"].waitForExistence(timeout: 10))
        UITestInteraction.tap(app.buttons["manualAdd.open"], in: app)
        let query = app.textFields["catalog.query"]
        let filters = app.buttons["catalog.filters"]
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["Search & Add"].exists)
        XCTAssertFalse(app.textFields["catalog.setFilter"].exists)
        reviewCapture(app, "106-manual-search", "Look up a card without scanning")

        UITestInteraction.tap(query, in: app)
        query.typeText("Synthetic")
        UITestInteraction.tap(filters, in: app)
        let set = app.textFields["catalog.setFilter"]
        let number = app.textFields["catalog.numberFilter"]
        UITestInteraction.tap(set, in: app)
        set.typeText("test")
        UITestInteraction.tap(number, in: app)
        number.typeText("1")
        UITestInteraction.tap(app.buttons["catalog.keyboardDone"], in: app)
        let result = app.buttons["catalog.result.mock:manual-add:1"]
        waitForEnabled(result)
        XCTAssertTrue(UITestInteraction.reveal(result, in: app))
        XCTAssertEqual(set.value as? String, "test")
        XCTAssertEqual(number.value as? String, "1")
        reviewCapture(app, "107-manual-filters", "Filter catalog results by set and collector number")

        UITestInteraction.tap(result, in: app)
        XCTAssertTrue(app.navigationBars["Confirm Card"].waitForExistence(timeout: 5))
        let add = app.buttons["catalog.confirmAdd"]
        waitForEnabled(add)
        XCTAssertLessThanOrEqual(app.sheets.count, 1)
        reviewCapture(app, "108-confirm-card", "Confirm the printing, condition and price")

        UITestInteraction.tapToolbar(app.navigationBars["Confirm Card"].buttons["Cancel"], in: app)
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        XCTAssertEqual(query.value as? String, "Synthetic")
        XCTAssertEqual(set.value as? String, "test")
        XCTAssertEqual(number.value as? String, "1")
        UITestInteraction.tap(result, in: app)
        waitForEnabled(add)
        UITestInteraction.tap(add, in: app)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == %@", "Saved rows: 1"),
                                              object: app.staticTexts["manualAdd.savedRows"])
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 5), .completed)
        XCTAssertEqual(app.staticTexts["manualAdd.quantity"].label, "Cards: 1")
        XCTAssertEqual(app.staticTexts["manualAdd.card"].label, "Synthetic manual card")
    }

    func testMissingPriceRecovery() {
        // This session injects a $17 pricing provider. The second card has a
        // known zero value and must be excluded from the refresh.
        let app = reviewLaunch(["--uitest-streamlined-review", "--uitest-missing-prices"])
        XCTAssertTrue(app.navigationBars["Review & Offer"].waitForExistence(timeout: 10))
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "list.card."))
        let before = rows.allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(before.contains { $0.contains("Synthetic card 1") && $0.contains("Market unavailable") })
        XCTAssertTrue(before.contains { $0.contains("Synthetic card 2") && $0.contains("$0.00") })
        reviewCapture(app, "120-missing-prices", "Distinguish a missing quote from a zero price")

        let options = app.buttons["list.options"]
        let refresh = app.buttons["list.refreshMissingPrices"]
        UITestInteraction.tapToolbar(options, in: app)
        UITestInteraction.tap(refresh, in: app)
        let summary = app.staticTexts["list.priceRefresh.status"]
        XCTAssertTrue(summary.waitForExistence(timeout: 8))
        XCTAssertTrue(summary.label.contains("Updated 1 of 1 entries"))
        XCTAssertTrue(summary.label.contains("0 still have no price"))
        XCTAssertEqual(app.staticTexts["list.quantity"].label, "2 cards")
        let after = rows.allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(after.contains { $0.contains("Synthetic card 1") && $0.contains("$17.00") })
        XCTAssertTrue(after.contains { $0.contains("Synthetic card 2") && $0.contains("$0.00") })
        reviewCapture(app, "121-price-refresh", "Refresh only the missing price and keep the zero quote")
        UITestInteraction.tapToolbar(options, in: app)
        XCTAssertTrue(refresh.waitForExistence(timeout: 5))
        XCTAssertFalse(refresh.isEnabled)
    }

    func testDraftOfferAndSessionRates() {
        let app = reviewLaunch(["--uitest-streamlined-review"])
        XCTAssertTrue(app.navigationBars["Review & Offer"].waitForExistence(timeout: 10))
        let sections = app.segmentedControls["list.section"]
        UITestInteraction.tap(sections.buttons["Offer"], in: app)
        let price = app.textFields["My Card Price"]
        XCTAssertFalse(price.exists)
        UITestInteraction.tap(app.buttons["Trade + Cash"], in: app)
        UITestInteraction.tap(price, in: app)
        price.typeText("20")
        UITestInteraction.tap(app.buttons["offer.keyboardDone"], in: app)

        UITestInteraction.tap(sections.buttons["Cards"], in: app)
        XCTAssertFalse(price.exists)
        UITestInteraction.tap(sections.buttons["Offer"], in: app)
        XCTAssertTrue(UITestInteraction.reveal(price, in: app))
        XCTAssertEqual(price.value as? String, "20")
        XCTAssertTrue(app.buttons["Trade + Cash"].isSelected)
        reviewCapture(app, "122-offer-draft", "Keep a trade and cash estimate while reviewing cards")

        UITestInteraction.tapToolbar(app.buttons["list.options"], in: app)
        UITestInteraction.tap(app.buttons["list.offerPercentages"], in: app)
        let editor = app.navigationBars["Session Pricing"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        let rates = app.textFields.allElementsBoundByIndex.compactMap { $0.value as? String }
        XCTAssertTrue(["70", "80", "75"].allSatisfy { rates.contains($0) }, "Expected this session’s cash, trade and maximum rates")
        XCTAssertTrue(editor.buttons["Save"].isEnabled)
        reviewCapture(app, "123-session-pricing", "Set cash, trade and maximum buy rates for this session")
        UITestInteraction.tapToolbar(editor.buttons["Cancel"], in: app)
        XCTAssertTrue(app.navigationBars["Review & Offer"].waitForExistence(timeout: 5))
        XCTAssertEqual(price.value as? String, "20")
    }

    func testLongListAndCheckoutControls() {
        let app = openShow(["--show-offer-checkout-fixture", "--show-transactions-large-incoming"])
        UITestInteraction.tap(app.buttons["showFixture.reviewOffer"], in: app)
        XCTAssertTrue(app.navigationBars["Review & Offer"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["list.quantity"].label.contains("80 cards"))
        XCTAssertEqual(app.staticTexts["list.name"].label, "Trade 5")
        let quantities = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "list.cardQuantity."))
        XCTAssertGreaterThanOrEqual(quantities.allElementsBoundByIndex.filter { $0.isHittable }.count, 3)
        XCTAssertTrue(app.buttons["list.addOwnedInventory"].isHittable)
        reviewCapture(app, "25-long-list", "Long scanned list with pinned actions")

        UITestInteraction.tap(app.buttons["list.recordTransaction"], in: app)
        let cash = app.buttons["showTransaction.editOfferCashAmount"]
        XCTAssertTrue(cash.waitForExistence(timeout: 5))
        let record = app.buttons["showTransaction.record"]
        XCTAssertTrue(cash.isHittable)
        XCTAssertTrue(record.isHittable)
        XCTAssertFalse(record.isEnabled)
        XCTAssertEqual(cash.value as? String, "Not entered")
        XCTAssertTrue(app.buttons["showTransaction.useCalculatedOffer"].isHittable)
        let summary = app.descendants(matching: .any)["showTransaction.incomingSummary"].firstMatch
        let count = [summary.label, summary.value as? String ?? ""] + summary.staticTexts.allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(count.contains { $0.contains("80 cards") })
        let market = app.descendants(matching: .any)["showTransaction.preview.incomingMarket"].firstMatch
        let prices = [market.label, market.value as? String ?? ""] + market.staticTexts.allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(prices.contains { $0.contains("$6.25") })
        reviewCapture(app, "52-long-checkout", "Checkout with 80 cards")
    }

    func testOfferAndPurchaseReceipt() {
        let app = openScannedList()
        let offer = app.segmentedControls["list.section"].buttons["Offer"]
        UITestInteraction.tap(offer, in: app)
        XCTAssertTrue(offer.isSelected)
        XCTAssertFalse(app.textFields["list.search"].exists)
        XCTAssertFalse(app.textFields["My Card Price"].exists)
        let calculated = app.staticTexts["offer.calculatedCash"]
        let rounded = app.staticTexts["offer.roundedCash"]
        XCTAssertEqual(calculated.label, "$4.38")
        XCTAssertEqual(rounded.label, "$4.00")
        XCTAssertTrue(rounded.isHittable)
        XCTAssertLessThan(rounded.frame.maxY, app.buttons["list.recordTransaction"].frame.minY)
        for title in ["Cash Only", "Trade + Cash", "Trade Credit Only"] {
            XCTAssertTrue(app.buttons[title].isHittable)
        }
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
        XCTAssertTrue(record.label.contains("$4.00"))
        XCTAssertTrue(app.descendants(matching: .any)["showTransaction.offerApplied"].firstMatch.exists)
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
        XCTAssertTrue(app.buttons["showTransaction.done"].isHittable)
        let location = app.descendants(matching: .any)["showTransaction.receipt.inventoryLocation"].firstMatch
        let labels = [location.label, location.value as? String ?? ""] + location.staticTexts.allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(labels.contains { $0.contains("Toploaders") })
        reviewCapture(app, "51-purchase-receipt", "Purchase receipt and cash paid")
    }

    func testCardResearchAndEditor() {
        let app = openLists()
        openSavedList(in: app)
        UITestInteraction.tap(app.buttons["list.card.10000000-0000-0000-0000-000000000001"], in: app)
        XCTAssertTrue(app.navigationBars["Card Research"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.segmentedControls["cardResearch.section"].buttons["Market"].isSelected)
        XCTAssertEqual(app.staticTexts["cardResearch.name"].label, "Navigation Draft Card")
        let retry = app.buttons["cardResearch.retryPrice"]
        XCTAssertTrue(retry.waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["marketDetails.marketPrice"].label, "Price unavailable")
        let saved = app.staticTexts["cardResearch.savedPrice"]
        XCTAssertEqual(saved.label, "$25.00")
        UITestInteraction.tap(retry, in: app)
        XCTAssertTrue(retry.waitForExistence(timeout: 5))
        XCTAssertEqual(saved.label, "$25.00")
        reviewCapture(app, "23-card-research", "Card Research from a saved list")

        let options = app.descendants(matching: .any).matching(identifier: "cardResearch.options").firstMatch
        UITestInteraction.tapToolbar(options, in: app)
        UITestInteraction.tap(app.buttons["cardResearch.editCard"], in: app)
        XCTAssertTrue(app.navigationBars["Card Details"].waitForExistence(timeout: 5))
        let price = app.staticTexts["cardEditor.marketPrice"]
        XCTAssertTrue(price.waitForExistence(timeout: 5))
        XCTAssertEqual(price.label, "$25.00")
        XCTAssertTrue(app.buttons["cardEditor.adjustPrice"].isHittable)
        XCTAssertTrue(app.buttons["cardEditor.cancel"].isHittable)
        XCTAssertTrue(app.buttons["cardEditor.save"].isHittable)
        reviewCapture(app, "24-card-details", "Edit a saved card")

        let quantity = app.steppers["cardEditor.quantity"]
        UITestInteraction.tap(quantity.buttons["cardEditor.quantity-Increment"], in: app)
        let adjustment = app.buttons["cardEditor.adjustPrice"]
        XCTAssertTrue(UITestInteraction.reveal(adjustment, in: app, towardTopWhenMissing: true))
        UITestInteraction.tap(adjustment, in: app)
        let amount = app.textFields["cardEditor.manualPrice"]
        UITestInteraction.tap(amount, in: app)
        let original = amount.value as? String ?? ""
        amount.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: original.count) + "18")
        UITestInteraction.tap(app.buttons["cardEditor.keyboardDone"], in: app)
        XCTAssertTrue(UITestInteraction.reveal(amount, in: app, towardTopWhenMissing: true))
        XCTAssertEqual(amount.value as? String, "18")
        XCTAssertTrue(UITestInteraction.reveal(quantity.buttons["cardEditor.quantity-Increment"], in: app))
        XCTAssertTrue(quantity.value as? String == "2" || quantity.label.contains("2") || quantity.staticTexts["2"].exists)
        XCTAssertTrue(app.buttons["cardEditor.save"].isEnabled)
        reviewCapture(app, "109-price-quantity", "Edit the saved price and copy count")
        UITestInteraction.tapToolbar(app.buttons["cardEditor.cancel"], in: app)
        XCTAssertTrue(app.navigationBars["Card Research"].waitForExistence(timeout: 5))
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        XCTAssertEqual(saved.label, "$25.00", "Cancel leaves the saved card unchanged")
    }

    func testPriceTagsWithoutPrinter() {
        let app = openTags()
        let sample = app.images["labels.bitmapPreview"].firstMatch
        XCTAssertTrue(sample.waitForExistence(timeout: 15))
        XCTAssertTrue((sample.value as? String ?? "").contains("Seller WILL"))
        XCTAssertTrue((sample.value as? String ?? "").contains("$25"))
        XCTAssertTrue((sample.value as? String ?? "").contains("NM"))
        XCTAssertTrue(app.buttons["savedListTags.continueReview"].isEnabled)
        XCTAssertTrue(app.buttons["savedListTags.prepare"].isEnabled)
        XCTAssertTrue(app.buttons["savedListTags.connectPrinter"].isHittable)
        XCTAssertFalse(app.buttons["savedListTags.print"].exists)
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
        XCTAssertTrue(price.waitForExistence(timeout: 5), "The selected card must open its inline price editor")
        XCTAssertEqual(edit.label, "Hide Details")
        XCTAssertEqual(price.value as? String, "25.00")
        let sticker = app.images["labels.bitmapPreview"].firstMatch
        XCTAssertTrue(sticker.waitForExistence(timeout: 15))
        UITestInteraction.reveal(sticker, in: app)
        XCTAssertTrue((sticker.value as? String ?? "").contains("Seller WILL"))
        reviewCapture(app, "33-tag-editor", "Individual price and label preview")

        UITestInteraction.tap(preview, in: app)
        XCTAssertTrue(app.navigationBars["Preview"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Navigation Draft Card"].waitForExistence(timeout: 5))
        let batchTag = app.images["labels.bitmapPreview"].firstMatch
        XCTAssertTrue(batchTag.waitForExistence(timeout: 15))
        XCTAssertTrue((batchTag.value as? String ?? "").contains("Seller WILL"))
        XCTAssertTrue(app.buttons["savedListTags.previewConnect"].isEnabled)
        XCTAssertFalse(app.buttons["savedListTags.previewPrint"].exists)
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
        XCTAssertTrue(first.label.contains("Navigation Draft Card") && first.label.contains("$25.00") && first.label.contains("NM"))
        XCTAssertFalse(app.buttons["labelReceipt.row.2"].exists)
        let printed = app.descendants(matching: .any)["labelProgress.count"].firstMatch
        let applied = app.descendants(matching: .any)["labelReceipt.applied"].firstMatch
        XCTAssertEqual(printed.label, "Printed: 1 of 1")
        XCTAssertEqual(applied.label, "Applied: 0 of 1")
        reviewCapture(app, "35-print-order", "Print Order after a simulated print")
        UITestInteraction.tap(first, in: app)
        XCTAssertEqual(applied.label, "Applied: 1 of 1")
        UITestInteraction.tap(first, in: app)
        XCTAssertEqual(applied.label, "Applied: 0 of 1")
        XCTAssertEqual(printed.label, "Printed: 1 of 1")
    }

    func testPriceTagsHubAndCustomDeal() {
        let app = openPriceTagsHub()
        XCTAssertTrue(app.buttons["priceTags.custom"].isEnabled)
        XCTAssertTrue(app.buttons["priceTags.graded"].isEnabled)
        XCTAssertTrue(app.buttons["priceTags.chooseCards"].exists)
        reviewCapture(app, "110-price-tags-hub", "Choose a label source or create a custom tag")

        UITestInteraction.tap(app.buttons["priceTags.custom"], in: app)
        XCTAssertTrue(app.navigationBars["Custom Price Tag"].waitForExistence(timeout: 5))
        let prepare = app.buttons["customLabels.prepare"]
        let price = app.textFields["customLabels.price"]
        XCTAssertFalse(prepare.isEnabled)
        UITestInteraction.tap(price, in: app)
        price.typeText("25")
        UITestInteraction.tap(app.buttons["customLabels.keyboardDone"], in: app)
        waitForEnabled(prepare)
        XCTAssertEqual(price.value as? String, "25")
        XCTAssertEqual(app.textFields["customLabels.copies"].value as? String, "1")
        XCTAssertFalse(app.buttons["customLabels.print"].exists)
        XCTAssertTrue(app.buttons["customLabels.connectPrinter"].isEnabled)
        reviewCapture(app, "111-custom-price", "Create an individual $25 label without inventory")

        let deal = app.segmentedControls["customLabels.tag"].buttons["Deal"]
        XCTAssertTrue(UITestInteraction.reveal(deal, in: app, towardTopWhenMissing: true))
        UITestInteraction.tap(deal, in: app)
        XCTAssertTrue(deal.isSelected)
        XCTAssertFalse(price.exists)
        XCTAssertEqual(app.textFields["customLabels.dealCount"].value as? String, "3")
        XCTAssertEqual(app.textFields["customLabels.dealTotal"].value as? String, "5")
        waitForEnabled(prepare)
        let preview = app.images["customLabels.preview"].firstMatch
        XCTAssertTrue(UITestInteraction.reveal(preview, in: app))
        XCTAssertTrue((preview.label + " " + (preview.value as? String ?? "")).contains("3 for $5"))
        reviewCapture(app, "112-deal-tag", "Preview a three-for-five-dollar deal")

        UITestInteraction.tap(prepare, in: app)
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        let progress = app.staticTexts["labelQueue.progress"]
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        XCTAssertTrue(progress.label.contains("0/1 completed"), "One deal sticker should enter the queue")
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
        XCTAssertFalse(app.buttons["labelQueue.pause"].exists)
        reviewCapture(app, "113-label-queue", "Review a queued label before connecting a printer")
    }

    func testGradedTag() {
        let app = openPriceTagsHub()
        UITestInteraction.tap(app.buttons["priceTags.graded"], in: app)
        XCTAssertTrue(app.navigationBars["Graded Price Tag"].waitForExistence(timeout: 5))
        let listings = app.buttons["customLabels.soldListings"]
        XCTAssertTrue(listings.waitForExistence(timeout: 5))
        XCTAssertFalse(listings.isEnabled)
        let card = app.textFields["customLabels.gradedCard"]
        let grade = app.textFields["customLabels.grade"]
        UITestInteraction.tap(card, in: app)
        card.typeText("Blastoise")
        UITestInteraction.tap(grade, in: app)
        grade.typeText("PSA 8")
        UITestInteraction.tap(app.buttons["customLabels.keyboardDone"], in: app)
        XCTAssertTrue(listings.isEnabled, "External lookup should be available without opening it")
        XCTAssertEqual(card.value as? String, "Blastoise")
        XCTAssertEqual(grade.value as? String, "PSA 8")
        XCTAssertFalse(app.buttons["customLabels.prepare"].isEnabled)
        reviewCapture(app, "114-graded-tag", "Set a graded card and grade before pricing")
    }

    func testSellerNameAndDesigner() {
        let app = reviewLaunch(["--uitest-price-tag-name"])
        XCTAssertTrue(app.buttons["betaSetup.skip"].waitForExistence(timeout: 10))
        UITestInteraction.tapToolbar(app.buttons["betaSetup.skip"], in: app)
        let name = app.textFields["priceTagName.field"]
        let save = app.buttons["priceTagName.save"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertFalse(save.isEnabled)
        UITestInteraction.tap(name, in: app)
        name.typeText("Will\n")
        waitForEnabled(save)
        let sample = app.images.matching(NSPredicate(format: "label CONTAINS[c] %@", "Sample PokéDen price tag for Will")).firstMatch
        XCTAssertTrue(UITestInteraction.reveal(sample, in: app))
        XCTAssertTrue(sample.label.contains("$25"))
        reviewCapture(app, "115-tag-seller", "Preview the seller name on a sample label")

        XCTAssertTrue(UITestInteraction.reveal(save, in: app, towardTopWhenMissing: true))
        UITestInteraction.tap(save, in: app)
        XCTAssertTrue(app.tabBars.buttons["Settings"].waitForExistence(timeout: 10))
        UITestInteraction.tapToolbar(app.tabBars.buttons["Settings"], in: app)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        UITestInteraction.tap(app.buttons["settings.tagDesigner"], in: app)
        XCTAssertTrue(app.navigationBars["Price Tag Designer"].waitForExistence(timeout: 5))
        let newTemplate = app.buttons["tagDesigner.new"]
        UITestInteraction.tap(newTemplate, in: app)
        XCTAssertEqual(newTemplate.value as? String, "Expanded")
        XCTAssertTrue(app.buttons["tagDesigner.branded"].isEnabled)
        XCTAssertTrue(app.buttons["tagDesigner.seller"].exists)
        reviewCapture(app, "116-tag-designer", "Choose a starter layout in Price Tag Designer")

        UITestInteraction.tap(app.buttons["tagDesigner.branded"], in: app)
        XCTAssertTrue(app.navigationBars["New Template"].waitForExistence(timeout: 5))
        waitForEnabled(app.buttons["tagDesigner.preview"])
        XCTAssertEqual(app.textFields["tagDesigner.name"].value as? String, "Logo & price")
        XCTAssertTrue(app.buttons["tagDesigner.save"].isEnabled)
        reviewCapture(app, "117-tag-template", "Arrange the logo and price on a new template")
    }

    func testInventoryLabelsAndReview() {
        let app = openPriceTagsHub()
        UITestInteraction.tap(app.buttons["priceTags.all"], in: app)
        XCTAssertTrue(app.collectionViews["labels.configuration"].waitForExistence(timeout: 5))
        let preview = app.buttons["labels.continueReview"]
        waitForEnabled(preview)
        XCTAssertTrue(app.staticTexts["labels.totalCount"].label.contains("3 labels"))
        XCTAssertFalse(app.buttons["labels.print"].exists)
        XCTAssertTrue(app.buttons["labels.connectPrinter"].isEnabled)
        reviewCapture(app, "118-label-stock-selection", "Prepare labels for all copies in inventory")

        UITestInteraction.tap(preview, in: app)
        XCTAssertTrue(app.navigationBars["Review Labels"].waitForExistence(timeout: 5))
        let count = app.descendants(matching: .any)["labels.reviewCount"].firstMatch
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        let values = [count.label, count.value as? String ?? ""] + count.staticTexts.allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(values.contains { $0.contains("3") })
        waitForEnabled(app.buttons["labels.prepare"])
        XCTAssertFalse(app.navigationBars["Label Print Queue"].exists)
        reviewCapture(app, "119-stock-label-review", "Review stock labels before saving a batch")
    }

    func testBulkTag() {
        let app = openPriceTagsHub()
        UITestInteraction.tap(app.buttons["priceTags.bulk"], in: app)
        XCTAssertTrue(app.navigationBars["Custom Price Tag"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.segmentedControls["customLabels.tag"].buttons["2 for $1"].isSelected)
        XCTAssertFalse(app.textFields["customLabels.price"].exists)
        UITestInteraction.tap(app.buttons["customLabels.paper"], in: app)
        UITestInteraction.tap(app.buttons["30 × 15 mm"], in: app)
        let copies = app.textFields["customLabels.copies"]
        UITestInteraction.tap(copies, in: app)
        XCTAssertEqual(copies.value as? String, "1")
        copies.typeText(XCUIKeyboardKey.delete.rawValue + "3")
        UITestInteraction.tap(app.buttons["customLabels.keyboardDone"], in: app)
        XCTAssertEqual(copies.value as? String, "3")
        let preview = app.images["customLabels.preview"].firstMatch
        XCTAssertTrue(UITestInteraction.reveal(preview, in: app))
        let description = preview.value as? String ?? ""
        XCTAssertTrue(description.contains("2 for $1") && description.contains("30 × 15 mm"))
        waitForEnabled(app.buttons["customLabels.prepare"])
        XCTAssertFalse(app.buttons["customLabels.print"].exists)
        XCTAssertTrue(app.buttons["customLabels.connectPrinter"].isEnabled)
        reviewCapture(app, "124-bulk-tag", "Preview three bulk stickers on 30 × 15 mm paper")
    }

    func testLabelsFromInventoryList() {
        let app = openPriceTagsHub(["--inventory-label-source-scope-fixture"])
        UITestInteraction.tap(app.buttons["priceTags.lists"], in: app)
        XCTAssertTrue(app.navigationBars["Print From List"].waitForExistence(timeout: 5))
        let listA = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Label List A")).firstMatch
        let listB = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Label List B")).firstMatch
        XCTAssertTrue(listA.waitForExistence(timeout: 5))
        XCTAssertTrue(listB.exists)
        reviewCapture(app, "125-print-from-list", "Choose a list to print from inventory")

        UITestInteraction.tap(listA, in: app)
        let location = app.staticTexts["priceTags.inventoryLocation"]
        XCTAssertTrue(location.waitForExistence(timeout: 5))
        XCTAssertTrue(location.label.contains("Toploaders"))
        let source = app.buttons["priceTags.source"]
        XCTAssertTrue((source.label + " " + (source.value as? String ?? "")).contains("Label List A"))
        XCTAssertFalse(source.isEnabled)
        XCTAssertFalse(app.buttons["priceTags.inventoryPicker"].exists)
        reviewCapture(app, "126-tag-source", "Keep the selected list and inventory location fixed")

        // List A and List B both contain the shared SKU. Only A's two copies
        // plus its one changed price belong in this batch.
        UITestInteraction.tap(app.buttons["priceTags.changed"], in: app)
        XCTAssertTrue(app.collectionViews["labels.configuration"].waitForExistence(timeout: 5))
        let prepare = app.buttons["labels.prepare"]
        waitForEnabled(prepare)
        let count = app.staticTexts["labels.totalCount"]
        XCTAssertEqual(count.label, "3 labels")
        let search = app.searchFields.firstMatch
        UITestInteraction.tap(search, in: app)
        search.typeText("Changed in List A")
        guard UITestInteraction.submitSearch(in: app, doneIdentifier: "labels.selection.keyboardDone") else { return }
        let hidden = app.descendants(matching: .any)["labels.hiddenSelection"].firstMatch
        XCTAssertTrue(hidden.waitForExistence(timeout: 5))
        XCTAssertTrue(hidden.label.contains("2 selected copies hidden"))
        XCTAssertFalse(prepare.isEnabled)
        XCTAssertFalse(app.buttons["labels.continueReview"].isEnabled)
        XCTAssertFalse(app.buttons["labels.print"].exists)
        XCTAssertTrue(app.buttons["labels.connectPrinter"].isEnabled)
        reviewCapture(app, "127-hidden-selection", "Block a batch while filtering hides selected copies")

        UITestInteraction.tap(app.buttons["labels.selectAll"], in: app)
        waitForEnabled(prepare)
        XCTAssertEqual(count.label, "1 label")
        XCTAssertFalse(hidden.exists)
        UITestInteraction.tap(prepare, in: app)
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["labelQueue.progress"].label, "0/1 completed")
        let queued = app.descendants(matching: .any)["labelQueue.source"].firstMatch
        XCTAssertTrue(queued.waitForExistence(timeout: 5))
        let values = [queued.label, queued.value as? String ?? ""] + queued.staticTexts.allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(values.contains { $0.contains("Label List A") })
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
    }

    func testUncertainPrintAndRetryGuard() {
        // The fixture stops after sending a label without confirming output.
        let app = openPriceTagsHub(["--label-print-progress-fixture=failure"])
        UITestInteraction.tap(app.buttons["priceTags.custom"], in: app)
        let price = app.textFields["customLabels.price"]
        UITestInteraction.tap(price, in: app)
        price.typeText("5")
        UITestInteraction.tap(app.buttons["customLabels.keyboardDone"], in: app)
        let printButton = app.buttons["customLabels.print"]
        waitForEnabled(printButton)
        UITestInteraction.tap(printButton, in: app)
        let confirm = app.buttons["labelProgress.fixtureConfirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["labelProgress.count"].label, "Confirmed printed: 0 of 1")
        UITestInteraction.tap(confirm, in: app)
        let review = app.buttons["labelProgress.reviewQueue"]
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        UITestInteraction.tap(review, in: app)
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        let progress = app.staticTexts["labelQueue.progress"]
        XCTAssertEqual(progress.label, "0/1 completed")
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
        let selection = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "labelQueue.select.")).firstMatch
        guard tapTagRow(selection, above: progress, in: app) else { return }
        XCTAssertTrue(selection.isSelected)
        let retry = app.buttons["labelQueue.retrySelected"]
        XCTAssertTrue(UITestInteraction.reveal(retry, in: app, towardTopWhenMissing: true))
        XCTAssertTrue(retry.isEnabled)
        XCTAssertEqual(retry.label, "Retry Selected (1)")
        reviewCapture(app, "128-uncertain-queue", "Review a simulated failure before retrying a label")

        guard tapTagRow(retry, above: progress, in: app) else { return }
        let check = app.navigationBars["Check Before Retrying"]
        XCTAssertTrue(check.waitForExistence(timeout: 5))
        XCTAssertTrue(app.switches["labelQueue.acknowledgeUncertain"].exists)
        XCTAssertFalse(app.buttons["labelQueue.confirmRetry"].isEnabled)
        reviewCapture(app, "129-retry-check", "Require a check for duplicate labels before requeuing")
        UITestInteraction.tapToolbar(check.buttons["Cancel"], in: app)
        XCTAssertTrue(app.navigationBars["Label Print Queue"].waitForExistence(timeout: 5))
        XCTAssertEqual(progress.label, "0/1 completed")
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
    }

    func testFinishedScansAndReplacementLabels() {
        // This scan found two acceptable stickers and one $3 sticker on a $5 card.
        let app = openPriceTagsHub(["--show-market-sticker-fixture"])
        UITestInteraction.tap(app.buttons["priceTags.finishedScans"], in: app)
        XCTAssertTrue(app.navigationBars["Finished Scans"].waitForExistence(timeout: 5))
        let scan = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                                                   "priceTags.finishedScans.", "3 cards counted")).firstMatch
        XCTAssertTrue(scan.waitForExistence(timeout: 5))
        reviewCapture(app, "180-finished-scans", "Find a previous inventory count")

        UITestInteraction.tap(scan, in: app)
        XCTAssertTrue(app.navigationBars["Finished Scan"].waitForExistence(timeout: 5))
        for (field, expected) in [("copies", 3), ("keep", 2), ("replace", 1), ("pending", 1)] {
            let row = app.descendants(matching: .any)["priceTags.finishedScanSummary." + field].firstMatch
            guard UITestInteraction.reveal(row, in: app) else { return }
            let text = ([row.label, row.value as? String ?? ""] + row.staticTexts.allElementsBoundByIndex.map(\.label))
                .joined(separator: " ")
            XCTAssertTrue(text.split(whereSeparator: { !$0.isNumber }).contains(Substring(String(expected))),
                          "Unexpected \(field) count in \(text)")
        }
        let preview = app.buttons["priceTags.previewRescanReplacements"]
        waitForEnabled(preview)
        reviewCapture(app, "181-finished-scan", "Compare stickers to keep and replace after a count")

        UITestInteraction.tap(preview, in: app)
        let setup = app.collectionViews["labels.configuration"]
        XCTAssertTrue(setup.waitForExistence(timeout: 5))
        waitForEnabled(app.buttons["labels.prepare"])
        XCTAssertEqual(app.staticTexts["labels.totalCount"].label, "1 label")
        let artwork = setup.images["labels.bitmapPreview"].firstMatch
        XCTAssertTrue(artwork.waitForExistence(timeout: 15))
        XCTAssertTrue((artwork.value as? String ?? "").contains("$5"))
        XCTAssertFalse(app.buttons["labels.print"].exists)
        XCTAssertTrue(app.buttons["labels.connectPrinter"].isEnabled)
        reviewCapture(app, "182-replacement-labels", "Preview the single $5 replacement sticker")
    }

    func testQueuedLabelAndDraftProtection() {
        let app = openPriceTagsHub()
        UITestInteraction.tap(app.buttons["priceTags.custom"], in: app)
        let price = app.textFields["customLabels.price"]
        UITestInteraction.tap(price, in: app)
        price.typeText("5")
        UITestInteraction.tap(app.buttons["customLabels.keyboardDone"], in: app)
        let prepare = app.buttons["customLabels.prepare"]
        waitForEnabled(prepare)
        UITestInteraction.tap(prepare, in: app)
        let queue = app.collectionViews["labelQueue.screen"]
        let progress = app.staticTexts["labelQueue.progress"]
        let entry = queue.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "labelQueue.entry.")).firstMatch
        XCTAssertTrue(queue.waitForExistence(timeout: 5))
        XCTAssertTrue(UITestInteraction.reveal(entry, in: app))
        let original = entry.identifier
        XCTAssertTrue(entry.label.contains("$5"))
        XCTAssertEqual(progress.label, "0/1 completed")
        guard tapTagRow(entry, above: progress, in: app) else { return }
        let preview = app.navigationBars["Queued Label"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        XCTAssertTrue(app.images["labels.bitmapPreview"].firstMatch.waitForExistence(timeout: 10))
        reviewCapture(app, "183-queued-label", "Inspect the saved label before printing")
        UITestInteraction.tapToolbar(preview.buttons["Done"], in: app)

        for title in ["Label Print Queue", "Custom Price Tag"] {
            let bar = app.navigationBars[title]
            XCTAssertTrue(bar.waitForExistence(timeout: 5))
            UITestInteraction.tapToolbar(bar.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        }
        UITestInteraction.tap(app.buttons["priceTags.bulk"], in: app)
        waitForEnabled(prepare)
        UITestInteraction.tap(prepare, in: app)
        let keep = app.buttons["labels.keepDraft"]
        XCTAssertTrue(keep.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["labels.replaceDraft"].isEnabled)
        reviewCapture(app, "184-replace-draft", "Choose whether to replace an unsent batch")
        UITestInteraction.tap(keep, in: app)
        UITestInteraction.tap(app.buttons["customLabels.reviewQueue"], in: app)
        XCTAssertTrue(queue.waitForExistence(timeout: 5))
        XCTAssertTrue(UITestInteraction.reveal(entry, in: app))
        XCTAssertEqual(entry.identifier, original, "Keep Draft must retain the original label")
        XCTAssertTrue(entry.label.contains("$5"))
        XCTAssertEqual(progress.label, "0/1 completed")
        XCTAssertFalse(app.buttons["labelQueue.print"].isEnabled)
    }

    func testShowInventoryAndSale() {
        let app = openShow()
        XCTAssertTrue(app.buttons["show.inventory"].waitForExistence(timeout: 5))
        let record = app.buttons["show.recordTransaction"]
        XCTAssertTrue(record.isHittable)
        XCTAssertLessThan(record.frame.midY, app.buttons["show.inventory"].frame.midY)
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
        XCTAssertTrue(quantity.label.contains("3 copies available"))
        XCTAssertTrue(app.buttons["showInventory.select"].isHittable)
        reviewCapture(app, "41-inventory", "Toploaders inventory")

        UITestInteraction.tap(app.buttons["showInventory.select"], in: app)
        for name in ["Stock A", "Stock B"] {
            let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@",
                                                       "showInventory.item.", name)).firstMatch
            UITestInteraction.tap(row, in: app)
            XCTAssertTrue(row.isSelected)
        }
        XCTAssertTrue(app.staticTexts["showInventory.selectedQuantity"].label.contains("2 copies selected"))
        XCTAssertTrue(app.staticTexts["showInventory.selectedMarket"].label.contains("$40.00"))
        XCTAssertTrue(app.buttons["showInventory.recordTransaction"].isHittable)
        XCTAssertFalse(app.buttons["showInventory.deleteSelected"].exists)
        reviewCapture(app, "42-inventory-selection", "Inventory selection for a sale")

        UITestInteraction.tap(app.buttons["showInventory.recordTransaction"], in: app)
        XCTAssertTrue(app.navigationBars["Confirm Transaction"].waitForExistence(timeout: 5))
        let cart = app.buttons["showTransaction.selectInventory"]
        UITestInteraction.reveal(cart, in: app)
        XCTAssertEqual(cart.value as? String, "2 selected")
        XCTAssertFalse(app.buttons["showTransaction.record"].isEnabled)
        let cash = app.buttons["showTransaction.editSaleAmount"]
        XCTAssertTrue(cash.isHittable)
        XCTAssertEqual(cash.value as? String, "Not entered")
        XCTAssertLessThan(cash.frame.midY, cart.frame.midY)
        XCTAssertEqual(app.staticTexts["showTransaction.nextStep"].label, "Enter cash received")
        reviewCapture(app, "43-sale", "Confirm a sale before entering cash")
    }

    private func waitForEnabled(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, file: file, line: line)
    }

    private func openPriceTagsHub(_ extra: [String] = []) -> XCUIApplication {
        let app = openShow(extra)
        UITestInteraction.tap(app.buttons["show.priceTags"], in: app)
        XCTAssertTrue(app.navigationBars["Price Tags"].waitForExistence(timeout: 5))
        return app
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
        XCTAssertTrue(app.staticTexts[illustrated ? "$25.00 market" : "$6.25 market"].waitForExistence(timeout: 5))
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
