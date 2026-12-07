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
        let replace = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label BEGINSWITH %@",
            "cardShowInventory.confirmReplace", "Replace ")).firstMatch
        XCTAssertTrue(replace.waitForExistence(timeout: 5))
        UITestInteraction.tap(app.buttons["Cancel"], in: app)
        XCTAssertFalse(app.buttons["cardShowInventory.open"].exists)
        XCTAssertFalse(app.staticTexts["cardShowInventory.quantity"].exists)
        UITestInteraction.tap(mode.buttons["Merge"], in: app)
        UITestInteraction.tap(refresh, in: app)
        XCTAssertTrue(app.staticTexts["cardShowInventory.quantity"].waitForExistence(timeout: 5))
        assertValue("2", title: "Physical cards", element: app.staticTexts["cardShowInventory.quantity"])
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
        let quantity = app.staticTexts["cardShowInventory.quantity"]
        reveal(quantity, in: app)
        assertValue("2", title: "Physical cards", element: quantity)
        assertValue("1", title: "Inventory rows", element: app.staticTexts["cardShowInventory.rows"])
        assertValue("2", title: "Available in local stock", element: app.staticTexts["cardShowInventory.workingQuantity"])
        XCTAssertTrue(app.staticTexts["cardShowInventory.updated"].exists)
        UITestInteraction.tap(refresh, in: app, identifier: "cardShowInventory.refresh")
        reveal(quantity, in: app)
        let updated = NSPredicate(format: "label == %@ OR label == %@", "3", "Physical cards, 3")
        let changed = expectation(for: updated, evaluatedWith: quantity)
        await fulfillment(of: [changed], timeout: 5)
        assertValue("1", title: "Inventory rows", element: app.staticTexts["cardShowInventory.rows"])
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
        let card = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "list.card.")).firstMatch
        UITestInteraction.tap(card, in: app)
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
        assertValue("1", title: "Inventory rows", element: app.staticTexts["cardShowInventory.rows"])
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication, towardTop: Bool = false,
                        file: StaticString = #filePath, line: UInt = #line) {
        UITestInteraction.reveal(element, in: app, towardTopWhenMissing: towardTop, file: file, line: line)
    }

    private func assertValue(_ expected: String, title: String, element: XCUIElement,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue([expected, title + ", " + expected].contains(element.label),
                      "Expected \(title): \(expected); got \(element.label)", file: file, line: line)
    }
}
