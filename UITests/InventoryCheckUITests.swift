import XCTest

@MainActor final class InventoryCheckUITests: XCTestCase {
    func testSwipeUndoSkipResumeAndConfirmOnlyOneMissingCopy() {
        continueAfterFailure = false
        let app = startCheck()
        defer { app.terminate() }

        let current = app.staticTexts["inventoryCheck.current"]
        let center = current.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.1, thenDragTo: center.withOffset(CGVector(dx: -110, dy: 0)))
        expect("Stock B", in: current)
        tap("inventoryCheck.undo", in: app)
        expect("Stock A", in: current)
        tap("inventoryCheck.skip", in: app)
        expect("Stock B", in: current)
        tap("inventoryCheck.have", in: app)
        tap("inventoryCheck.revisit", in: app)
        expect("Stock A", in: current)
        tap("inventoryCheck.setCount", in: app)
        let quantity = app.textFields["inventoryCheck.quantity"]
        enter("1", in: quantity, app: app)
        tap("inventoryCheck.saveCount", in: app)
        expect("3 of 3 checked", in: app.staticTexts["inventoryCheck.progress"])
        tap("inventoryCheck.close", in: app)
        returnToInventory(in: app)
        expect("3 copies available", in: app.staticTexts["showInventory.quantity"])

        app.terminate()
        app.launch()
        expect("3 copies in local stock", in: app.buttons["show.inventory"])
        openManualCheck(in: app)
        tap("inventoryCheck.resume", in: app)
        tap("inventoryCheck.review", in: app)
        expect("2 kept · 1 missing", in: app.staticTexts["inventoryCheck.summary"])
        XCTAssertTrue(app.buttons["inventoryCheck.export"].exists)
        XCTAssertFalse(app.buttons["inventoryCheck.apply"].exists)
        XCTAssertTrue(row("Stock A", prefix: "inventoryCheck.decision.", in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(row("Stock B", prefix: "inventoryCheck.decision.", in: app).exists)
        tap("inventoryCheck.bulk", in: app)
        tap("Remove from Inventory", in: app)
        tap("inventoryCheck.apply", in: app)
        answerConfirmation("Cancel", in: app)
        expect("2 kept · 1 missing", in: app.staticTexts["inventoryCheck.summary"])
        confirmChanges(in: app)

        UITestInteraction.selectInventoryScope("topLoaders", in: app)
        let remaining = row("Stock A", prefix: "showInventory.item.", in: app)
        expect("Qty 1", in: remaining)
        expect("Near Mint", in: remaining)
        expect("Qty 1", in: row("Stock B", prefix: "showInventory.item.", in: app))
        verifyRelaunch(app, available: "$300.00", saved: "$0.00")
    }

    func testChecklistRecordsMissedSaleAtActualProceedsOnlyOnce() {
        continueAfterFailure = false
        let app = startCheck()
        defer { app.terminate() }
        UITestInteraction.tap(app.segmentedControls["inventoryCheck.mode"].buttons["Checklist"], in: app)
        let first = row("Stock A", prefix: "inventoryCheck.row.", in: app)
        let second = row("Stock B", prefix: "inventoryCheck.row.", in: app)
        UITestInteraction.tap(first, in: app)
        let quantity = app.textFields["inventoryCheck.quantity"]
        XCTAssertTrue(quantity.waitForExistence(timeout: 5))
        XCTAssertEqual(quantity.value as? String, "2")
        tap("inventoryCheck.saveCount", in: app)
        expect("2 of 2 on hand", in: first)
        UITestInteraction.tap(second, in: app)
        enter("0", in: quantity, app: app)
        tap("inventoryCheck.saveCount", in: app)
        expect("0 of 1 on hand", in: second)
        tap("inventoryCheck.review", in: app)
        expect("2 kept · 1 missing", in: app.staticTexts["inventoryCheck.summary"])
        UITestInteraction.tap(row("Stock B", prefix: "inventoryCheck.decision.", in: app), in: app)
        tap("Mark as Sold", in: app)
        // $4 actually received for a card with a $5 quote. The show saves 35%.
        enter("4", in: app.textFields["inventoryCheck.saleAmount"], app: app)
        confirmChanges(in: app)
        verifyRelaunch(app, available: "$302.60", saved: "$1.40")
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app)
        openManualCheck(in: app)
        tap("inventoryCheck.start", in: app)
        tap("inventoryCheck.review", in: app)
        expect("2 expected", in: app.staticTexts["inventoryCheck.summary"])
    }

    func testFilteringChecklistKeepsCountsOutsideTheSearch() {
        continueAfterFailure = false
        let app = startCheck()
        defer { app.terminate() }
        tap("inventoryCheck.have", in: app)
        expect("Stock B", in: app.staticTexts["inventoryCheck.current"])
        UITestInteraction.tap(app.segmentedControls["inventoryCheck.mode"].buttons["Checklist"], in: app)
        let first = row("Stock A", prefix: "inventoryCheck.row.", in: app)
        expect("2 of 2 on hand", in: first)
        let search = app.searchFields["Card, set, SKU or location"]
        UITestInteraction.tap(search, in: app)
        search.typeText("Stock B")
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: first)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 5), .completed)
        expect("1 to check", in: row("Stock B", prefix: "inventoryCheck.row.", in: app))
        expect("2 of 3 checked", in: app.staticTexts["inventoryCheck.progress"])
    }

    private func startCheck() -> XCUIApplication {
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        app.launchArguments = ["-autoDatabaseUpdates", "NO", "-betaAutomaticIPAllowlist", "NO",
                               "--show-transactions-ui-fixture", "--show-transactions-fixture-id=" + UUID().uuidString]
        app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        openManualCheck(in: app)
        tap("inventoryCheck.start", in: app)
        expect("Stock A", in: app.staticTexts["inventoryCheck.current"])
        return app
    }

    private func openManualCheck(in app: XCUIApplication) {
        tap("show.inventory", in: app)
        UITestInteraction.selectInventoryScope("topLoaders", in: app)
        tap("showInventory.check", in: app)
        XCTAssertTrue(app.navigationBars["Post-Show Count"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["postShow.start"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["inventoryCheck.start"].exists)
        tap("postShow.options", in: app)
        tap("postShow.manual", in: app)
    }

    private func returnToInventory(in app: XCUIApplication) {
        let bar = app.navigationBars["Post-Show Count"]
        XCTAssertTrue(bar.waitForExistence(timeout: 5))
        UITestInteraction.tapToolbar(bar.buttons.element(boundBy: 0), in: app, identifier: "navigation.back")
        XCTAssertTrue(app.navigationBars["Show Inventory"].waitForExistence(timeout: 5))
    }

    private func confirmChanges(in app: XCUIApplication) {
        tap("inventoryCheck.apply", in: app)
        answerConfirmation("Confirm Changes", in: app)
        returnToInventory(in: app)
        expect("2 copies available", in: app.staticTexts["showInventory.quantity"])
    }

    private func answerConfirmation(_ response: String, in app: XCUIApplication) {
        let button = app.alerts.firstMatch.buttons[response]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
    }

    private func verifyRelaunch(_ app: XCUIApplication, available: String, saved: String) {
        app.terminate()
        app.launch()
        expect("2 copies in local stock", in: app.buttons["show.inventory"])
        tap("budget.summary", in: app)
        expect(available, in: app.staticTexts["budget.available"])
        expect(saved, in: app.staticTexts["budget.saved"])
    }

    private func row(_ name: String, prefix: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@", prefix, name)).firstMatch
    }

    private func enter(_ value: String, in field: XCUIElement, app: XCUIApplication) {
        UITestInteraction.tap(field, in: app)
        if let existing = field.value as? String, existing != field.placeholderValue, !existing.isEmpty {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count))
        }
        field.typeText(value)
    }

    private func tap(_ id: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        UITestInteraction.tap(app.buttons[id], in: app, file: file, line: line)
    }

    private func expect(_ text: String, in element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        var rendered = ""
        repeat {
            if element.exists {
                rendered = [element.label, element.value as? String ?? ""].joined(separator: " ")
                if rendered.contains(text) { return }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        } while ProcessInfo.processInfo.systemUptime < deadline
        XCTFail("Expected \(text), got \(rendered)", file: file, line: line)
    }
}
