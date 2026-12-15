import XCTest

@MainActor final class CardShowInventoryUITests: XCTestCase {
    func testReplaceRequiresConfirmationAndCancelDoesNotImport() {
        continueAfterFailure = false
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        app.launchArguments = ["-autoDatabaseUpdates", "NO", "--uitest-card-show-inventory"]
        app.launch(); defer { app.terminate() }
        let mode = app.segmentedControls["cardShowInventory.importMode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 10))
        XCTAssertTrue(mode.buttons["Merge"].isSelected)
        UITestInteraction.tap(mode.buttons["Replace"], in: app)
        let refresh = app.buttons["cardShowInventory.refresh"]
        XCTAssertTrue(refresh.isHittable, "Import actions stay outside the scrolling snapshot")
        UITestInteraction.tap(refresh, in: app)
        assertPreview(in: app, mode: "Replace", before: 0, after: 2, added: 2, removed: 0)
        closePreview(in: app, apply: false)
        XCTAssertFalse(app.buttons["cardShowInventory.open"].exists)
        XCTAssertFalse(app.staticTexts["cardShowInventory.quantity"].exists)

        UITestInteraction.tap(mode.buttons["Merge"], in: app)
        UITestInteraction.tap(refresh, in: app)
        assertPreview(in: app, mode: "Merge", before: 0, after: 3, added: 3, removed: 0)
        closePreview(in: app, apply: true)
        let stock = app.staticTexts["cardShowInventory.workingQuantity"]
        reveal(stock, in: app)
        assertValue("3", title: "Available in local stock", element: stock)

        reveal(mode, in: app, towardTop: true)
        UITestInteraction.tap(mode.buttons["Replace"], in: app)
        UITestInteraction.tap(refresh, in: app)
        assertPreview(in: app, mode: "Replace", before: 3, after: 1, added: 0, removed: 2)
        closePreview(in: app, apply: false)
        let snapshot = app.staticTexts["cardShowInventory.quantity"]
        reveal(snapshot, in: app)
        assertValue("3", title: "Physical cards", element: snapshot)
        assertValue("3", title: "Available in local stock", element: stock)

        UITestInteraction.tap(refresh, in: app)
        assertPreview(in: app, mode: "Replace", before: 3, after: 1, added: 0, removed: 2)
        closePreview(in: app, apply: true)
        reveal(stock, in: app)
        assertValue("1", title: "Available in local stock", element: stock)
        assertValue("1", title: "Physical cards", element: snapshot)
    }

    func testDirectSourceFixtureCanCancelLocalRescanAndStillMergeWebsiteStock() {
        continueAfterFailure = false
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        app.launchArguments = ["-autoDatabaseUpdates", "NO", "--uitest-card-show-inventory"]
        app.launch(); defer { app.terminate() }
        XCTAssertTrue(app.navigationBars["Card Show Inventory"].waitForExistence(timeout: 10))

        let refresh = app.buttons["cardShowInventory.refresh"]
        let working = app.staticTexts["cardShowInventory.workingQuantity"]
        let snapshot = app.staticTexts["cardShowInventory.quantity"]
        XCTAssertTrue(UITestInteraction.tap(refresh, in: app))
        closePreview(in: app, apply: true)
        reveal(snapshot, in: app)
        assertValue("2", title: "Physical cards", element: snapshot)
        reveal(working, in: app)
        assertValue("2", title: "Available in local stock", element: working)

        let checkTags = app.switches["cardShowInventory.checkPriceTags"].firstMatch
        XCTAssertTrue(UITestInteraction.reveal(checkTags, in: app))
        let rescan = app.buttons["showInventory.clearAndRescan"]
        XCTAssertTrue(rescan.isHittable, "Local rescan remains reachable from the fixed footer")
        XCTAssertTrue(UITestInteraction.tap(rescan, in: app))
        let rescanAlert = app.alerts.firstMatch
        XCTAssertTrue(rescanAlert.buttons["Start Rescan"].waitForExistence(timeout: 5))
        XCTAssertTrue(UITestInteraction.tap(rescanAlert.buttons["Cancel"], in: app))
        XCTAssertFalse(app.buttons["scanner.close"].exists)

        reveal(snapshot, in: app, towardTop: true)
        assertValue("2", title: "Physical cards", element: snapshot)
        reveal(working, in: app)
        assertValue("2", title: "Available in local stock", element: working)
        XCTAssertTrue(UITestInteraction.tap(refresh, in: app))
        closePreview(in: app, apply: true)
        reveal(working, in: app)
        let merged = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label IN %@",
            ["3", "Available in local stock, 3"]), object: working)
        XCTAssertEqual(XCTWaiter.wait(for: [merged], timeout: 5), .completed)
    }

    func testExplicitImportAndRefreshKeepOneSavedInventoryRow() async throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        app.launchArguments = ["-autoDatabaseUpdates", "NO", "--uitest-card-show-inventory"]
        app.launch(); defer { app.terminate() }
        XCTAssertTrue(app.navigationBars["Card Show Inventory"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["cardShowInventory.open"].exists, "Opening the page alone must not import")
        let refresh = app.buttons["cardShowInventory.refresh"]
        UITestInteraction.tap(refresh, in: app, identifier: "cardShowInventory.refresh")
        closePreview(in: app, apply: true)
        let quantity = app.staticTexts["cardShowInventory.quantity"]
        reveal(quantity, in: app)
        assertValue("2", title: "Physical cards", element: quantity)
        assertValue("2", title: "Available in local stock", element: app.staticTexts["cardShowInventory.workingQuantity"])
        reveal(app.staticTexts["cardShowInventory.updated"], in: app)
        UITestInteraction.tap(refresh, in: app, identifier: "cardShowInventory.refresh")
        closePreview(in: app, apply: true)
        reveal(quantity, in: app)
        let updated = NSPredicate(format: "label == %@ OR label == %@", "3", "Physical cards, 3")
        let changed = expectation(for: updated, evaluatedWith: quantity)
        await fulfillment(of: [changed], timeout: 5)
        assertValue("3", title: "Available in local stock", element: app.staticTexts["cardShowInventory.workingQuantity"])
        let open = app.buttons["cardShowInventory.open"]
        UITestInteraction.tap(open, in: app, identifier: "cardShowInventory.open")
        let options = app.descendants(matching: .any).matching(identifier: "list.options").firstMatch
        UITestInteraction.tapToolbar(options, in: app, identifier: "list.options")
        let export = app.buttons["list.exportCSV"]
        XCTAssertTrue(export.waitForExistence(timeout: 5)); XCTAssertTrue(export.isEnabled)
        // The menu's dismissing backdrop covers the bar for accessibility.
        // Its title remains visibly outside the popover; tap that verified
        // location without asking AXScrollToVisible to scroll the fixed bar.
        let title = app.navigationBars["Trade Case"].staticTexts["Trade Case"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertTrue(app.windows.firstMatch.frame.contains(title.frame))
        XCTAssertGreaterThan(title.frame.width, 0)
        XCTAssertGreaterThan(title.frame.height, 0)
        title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertFalse(app.buttons["list.searchAndAdd"].exists)
        let cards = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "list.card."))
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(cards.count, 1)
        UITestInteraction.tap(cards.firstMatch, in: app)
        XCTAssertTrue(app.navigationBars["Card Research"].waitForExistence(timeout: 5))
        let market = app.segmentedControls["cardResearch.section"].buttons["Market"]
        XCTAssertTrue(market.waitForExistence(timeout: 5)); XCTAssertTrue(market.isSelected)
        XCTAssertFalse(app.buttons["cardEditor.save"].exists, "Imported cards open read-only research")
        UITestInteraction.tapToolbar(app.descendants(matching: .any).matching(identifier: "cardResearch.options").firstMatch,
                                     in: app, identifier: "cardResearch.options")
        UITestInteraction.tap(app.buttons["cardResearch.importedDetails"], in: app)
        XCTAssertTrue(app.navigationBars["Card Details"].waitForExistence(timeout: 5))
        let savedQuantity = app.descendants(matching: .any)["cardShowInventory.cardQuantity"]
        reveal(savedQuantity, in: app)
        assertValue("3", title: "Quantity", element: savedQuantity)
        XCTAssertFalse(app.buttons["cardEditor.save"].exists)
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app,
                                     identifier: "navigation.back")
        XCTAssertTrue(app.navigationBars["Card Research"].waitForExistence(timeout: 5))
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app,
                                     identifier: "navigation.back")
        XCTAssertTrue(app.navigationBars["Trade Case"].waitForExistence(timeout: 5))
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app,
                                     identifier: "navigation.back")
        XCTAssertTrue(app.navigationBars["Card Show Inventory"].waitForExistence(timeout: 5))
        reveal(quantity, in: app)
        assertValue("3", title: "Physical cards", element: app.staticTexts["cardShowInventory.quantity"])
    }

    private func assertPreview(in app: XCUIApplication, mode: String, before: Int, after: Int, added: Int, removed: Int,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.navigationBars["Review Inventory Import"].waitForExistence(timeout: 5), file: file, line: line)
        for (id, title, value) in [("destination", "Destination", "Trade Case (#9001)"),
                                   ("mode", "Import mode", mode), ("website", "Website copies", String(after)),
                                   ("before", "Before import", String(before)), ("added", "Copies to add", String(added)),
                                   ("removed", "Copies to remove", String(removed)), ("after", "After import", String(after))] {
            let element = app.descendants(matching: .any).matching(identifier: "cardShowInventory.preview." + id).firstMatch
            reveal(element, in: app, file: file, line: line)
            assertValue(value, title: title, element: element, file: file, line: line)
        }
    }

    private func closePreview(in app: XCUIApplication, apply: Bool, file: StaticString = #filePath, line: UInt = #line) {
        let title = app.navigationBars["Review Inventory Import"]
        XCTAssertTrue(title.waitForExistence(timeout: 5), file: file, line: line)
        let action = app.buttons["cardShowInventory.preview." + (apply ? "apply" : "cancel")]
        XCTAssertTrue(UITestInteraction.tap(action, in: app, file: file, line: line), file: file, line: line)
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: title)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed, file: file, line: line)
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication, towardTop: Bool = false,
                        file: StaticString = #filePath, line: UInt = #line) {
        UITestInteraction.reveal(element, in: app, towardTopWhenMissing: towardTop, file: file, line: line)
    }

    private func assertValue(_ expected: String, title: String, element: XCUIElement,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue([expected, title + ", " + expected].contains(element.label) || (element.value as? String) == expected,
                      "Expected \(title): \(expected); got \(element.label)", file: file, line: line)
    }
}
