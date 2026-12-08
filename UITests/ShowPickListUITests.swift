import XCTest

@MainActor final class ShowPickListUITests: XCTestCase {
    func testCombinedFiltersIncludeStockOutsideShowLocationsAndResumePickingOffline() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        let originalLots = showInventoryLots(in: app)

        openBuilder(in: app)
        setText("Saturday show", field: "showPickList.builder.name", in: app)
        finishTyping(in: app)
        tap("showPickList.builder.game", in: app)
        tap("Pokémon", in: app)
        tap("showPickList.builder.set", in: app)
        tap("showPickList.builder.chooseSet.Pokémon.Frontier", in: app)
        setText("5", field: "showPickList.builder.minimumPrice", in: app)
        finishTyping(in: app)
        setText("10", field: "showPickList.builder.maximumPrice", in: app)
        finishTyping(in: app)
        tap("showPickList.builder.preview", in: app)

        expectText("5 copies in 2 stock rows across 2 locations", id: "showPickList.builder.matches", in: app)
        tap("showPickList.builder.selectAll", in: app)
        expectText("5 copies selected in 2 stock rows", id: "showPickList.builder.selection", in: app)
        for sourceID in [8401, 8402] {
            let row = app.buttons["showPickList.builder.row.\(sourceID).11"]
            XCTAssertTrue(UITestInteraction.reveal(row, in: app))
            XCTAssertTrue(row.label.contains("Trail Scout"))
        }
        tap("showPickList.builder.create", in: app)
        expectText("0 of 5 picked", id: "showPickList.progress", in: app)

        tap("showPickList.quantity.8401.11", in: app)
        setText("2", field: "showPickList.quantityField", in: app)
        tap("showPickList.saveQuantity", in: app)
        tap("showPickList.toggle.8402.11", in: app)
        expectText("4 of 5 picked", id: "showPickList.progress", in: app)
        XCTAssertFalse(app.buttons["showPickList.toggle.8402.11"].exists)

        app.terminate()
        app.launchArguments.append("--show-pick-list-offline")
        app.launch()
        tap("show.pickLists", in: app)
        let saved = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                                                    "pickLists.open.", "Saturday show")).firstMatch
        XCTAssertTrue(UITestInteraction.tap(saved, in: app))
        expectText("4 of 5 picked", id: "showPickList.progress", in: app)
        XCTAssertEqual(app.buttons["showPickList.quantity.8401.11"].value as? String, "2 of 3 picked, 1 remaining")
        XCTAssertFalse(app.buttons["showPickList.toggle.8402.11"].exists)
        tap("showPickList.toggle.8401.11", in: app)
        expectText("5 of 5 picked", id: "showPickList.progress", in: app)
        let complete = app.descendants(matching: .any).matching(identifier: "showPickList.complete").firstMatch
        XCTAssertTrue(complete.waitForExistence(timeout: 5))
        back(from: "Saturday show", in: app)
        back(from: "Pick Lists", in: app)
        XCTAssertEqual(showInventoryLots(in: app), originalLots)
    }

    func testUnpricedCardsCanBePlannedInExactCopiesWithoutPriceBounds() throws {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        openBuilder(in: app)
        let name = app.textFields["showPickList.builder.name"]
        XCTAssertTrue(UITestInteraction.reveal(name, in: app))
        let defaultName = try XCTUnwrap(name.placeholderValue)
        XCTAssertTrue(defaultName.hasPrefix("Pick List"))
        tap("showPickList.builder.preview", in: app)
        tap("showPickList.builder.row.8403.16", in: app)
        tap("showPickList.builder.quantity.8403.16", in: app)
        setText("3", field: "showPickList.builder.quantityInput", in: app)
        tap("showPickList.builder.saveQuantity", in: app)
        tap("showPickList.builder.create", in: app)
        expectText("0 of 3 picked", id: "showPickList.progress", in: app)
        XCTAssertTrue(app.navigationBars[defaultName].exists)
        tap("showPickList.toggle.8403.16", in: app)
        expectText("3 of 3 picked", id: "showPickList.progress", in: app)
        tap("showPickList.undo", in: app)
        expectText("0 of 3 picked", id: "showPickList.progress", in: app)
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        app.launchArguments = ["-autoDatabaseUpdates", "NO", "-betaAutomaticIPAllowlist", "NO",
                               "--show-transactions-ui-fixture", "--show-pick-list-fixture",
                               "--show-transactions-fixture-id=" + UUID().uuidString]
        app.launch()
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        return app
    }

    private func openBuilder(in app: XCUIApplication) {
        tap("show.pickLists", in: app)
        tap("pickLists.new", in: app)
        XCTAssertTrue(app.navigationBars["New Pick List"].waitForExistence(timeout: 5))
    }

    private func showInventoryLots(in app: XCUIApplication) -> [String] {
        tap("show.inventory", in: app)
        expectText("3 cards available", id: "showInventory.quantity", in: app)
        let lots = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "showInventory.combined.open."))
        let ids = [("Stock A", 2), ("Stock B", 1)].map { name, quantity -> String in
            let row = lots.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
            XCTAssertTrue(UITestInteraction.reveal(row, in: app))
            let text = ([row.label] + row.staticTexts.allElementsBoundByIndex.map(\.label)).joined(separator: " ")
            XCTAssertTrue(text.contains("Qty \(quantity)"), text)
            XCTAssertTrue(row.identifier.hasSuffix(".topLoaders"))
            return row.identifier
        }
        back(from: "Show Inventory", in: app)
        return ids
    }

    private func tap(_ id: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(UITestInteraction.tap(app.buttons[id].firstMatch, in: app, file: file, line: line),
                      file: file, line: line)
    }

    private func back(from title: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(UITestInteraction.tapToolbar(app.navigationBars[title].buttons.element(boundBy: 0), in: app,
                                                   file: file, line: line), file: file, line: line)
    }

    private func setText(_ text: String, field id: String, in app: XCUIApplication,
                         file: StaticString = #filePath, line: UInt = #line) {
        let field = app.textFields[id]
        guard UITestInteraction.tap(field, in: app, file: file, line: line) else { return }
        if let current = field.value as? String, current != field.placeholderValue, !current.isEmpty {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        field.typeText(text)
    }

    private func finishTyping(in app: XCUIApplication) {
        if app.keyboards.firstMatch.exists { tap("showPickList.builder.keyboardDone", in: app) }
    }

    private func expectText(_ expected: String, id: String, in app: XCUIApplication,
                            file: StaticString = #filePath, line: UInt = #line) {
        let element = app.descendants(matching: .any).matching(identifier: id).firstMatch
        if !element.waitForExistence(timeout: 2) {
            guard UITestInteraction.reveal(element, in: app, towardTopWhenMissing: id == "showPickList.progress",
                                            file: file, line: line) else { return }
        }
        let updated = XCTNSPredicateExpectation(predicate: NSPredicate(
            format: "exists == true AND (label CONTAINS %@ OR value CONTAINS %@)", expected, expected), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 5), .completed, file: file, line: line)
    }
}
