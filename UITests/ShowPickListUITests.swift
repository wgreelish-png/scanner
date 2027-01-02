import XCTest

@MainActor final class ShowPickListUITests: XCTestCase {
    func testFiltersSortAcrossLocationsAndKeepEarlierPicksOnFinalReview() {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        openBuilder(in: app)
        setText("Saturday show", field: "showPickList.builder.name", in: app)
        finishTyping(in: app)
        tap("showPickList.builder.game", in: app)
        tap("Pokémon", in: app)
        tap("showPickList.builder.set", in: app)
        tap("showPickList.builder.chooseSet.Pokémon.Frontier", in: app)
        tap("showPickList.builder.condition", in: app)
        tap("Near Mint", in: app)
        setText("5", field: "showPickList.builder.minimumPrice", in: app)
        finishTyping(in: app)
        setText("10", field: "showPickList.builder.maximumPrice", in: app)
        finishTyping(in: app)
        tap("showPickList.builder.sort", in: app)
        tap("Market Price: High to Low", in: app)
        tap("showPickList.builder.preview", in: app)
        expectText("5 copies in 2 stock rows across 2 locations", id: "showPickList.builder.matches", in: app)

        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "showPickList.builder.row."))
        let higher = "showPickList.builder.row.8402.11"
        let lower = "showPickList.builder.row.8401.11"
        XCTAssertTrue(UITestInteraction.reveal(app.buttons[higher], in: app))
        XCTAssertTrue(app.buttons[lower].waitForExistence(timeout: 5))
        XCTAssertEqual(rows.allElementsBoundByIndex.map(\.identifier), [higher, lower])
        tap(higher, in: app)
        tap("showPickList.builder.condition", in: app, towardTop: true)
        tap("Lightly Played", in: app)
        tap("showPickList.builder.preview", in: app)
        expectText("1 copy in 1 stock row", id: "showPickList.builder.matches", in: app)
        tap("showPickList.builder.selectAll", in: app)
        expectText("2 copies", id: "showPickList.builder.selection", in: app)
        tap("showPickList.builder.reviewSelection", in: app)
        for id in ["8402.11", "8401.17"] {
            XCTAssertTrue(app.descendants(matching: .any)["showPickList.builder.reviewRow." + id].firstMatch
                .waitForExistence(timeout: 5))
        }
        chooseDestinationAndCreate(in: app)
        XCTAssertTrue(app.buttons["showPickList.start"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["2 planned copies across 2 locations"].exists)
        XCTAssertTrue(app.navigationBars["Saturday show"].exists)
    }

    func testGuidedRunResumesOfflineAndExportsOnlyPickedCopiesAcrossLocations() {
        continueAfterFailure = false
        let app = launch(arguments: ["--show-pick-list-guided-fixture"])
        defer { app.terminate() }
        let originalLots = showInventoryLots(in: app)
        openBuilder(in: app)
        tap("showPickList.builder.preview", in: app)
        tap("showPickList.builder.selectAll", in: app)
        tap("showPickList.builder.reviewSelection", in: app)
        chooseDestinationAndCreate(in: app)
        tap("showPickList.start", in: app)
        expectText("Cabinet A", id: "showPickList.run.location", in: app)
        tap("showPickList.run.partial", in: app)
        XCTAssertTrue(app.navigationBars["Picked Quantity"].waitForExistence(timeout: 5))
        let save = UITestInteraction.enterPickedQuantity("2", in: app)
        UITestInteraction.tapToolbar(save, in: app)
        expectText("2 picked · 1 to find", id: "showPickList.run.targetCounts", in: app)
        tap("showPickList.run.skip", in: app)
        expectText("Reserve B", id: "showPickList.run.location", in: app)
        tap("showPickList.run.chooseLocation", in: app)
        tap("showPickList.run.jump.8403", in: app)
        expectText("Shelf C", id: "showPickList.run.location", in: app)

        app.terminate()
        app.launchArguments.append("--show-pick-list-offline")
        app.launch()
        tap("show.pickLists", in: app)
        let saved = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "pickLists.open.")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        saved.tap()
        expectText("Shelf C", id: "showPickList.run.location", in: app)
        tap("showPickList.run.pick", in: app)
        expectText("Reserve B", id: "showPickList.run.location", in: app)
        tap("showPickList.run.missing", in: app)
        tap("showPickList.run.finish", in: app)
        expectText("3", id: "showPickList.run.pickedCount", in: app)
        expectText("1", id: "showPickList.run.skippedCount", in: app)
        expectText("2", id: "showPickList.run.missingCount", in: app)
        expectText("3 picked copies in 2 transfer rows", id: "showPickList.transfer.counts", in: app)
        XCTAssertTrue(app.buttons["showPickList.transfer.share"].isEnabled)
        XCTAssertTrue(app.buttons["showPickList.transfer.save"].isEnabled)
        expectText(".csv", id: "showPickList.transfer.filename", in: app)

        XCTAssertTrue(UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app))
        back(from: "Pick Lists", in: app)
        XCTAssertEqual(showInventoryLots(in: app), originalLots)
    }

    func testUnpricedCardsCanBePlannedInExactCopiesWithoutPriceBounds() throws {
        continueAfterFailure = false
        let app = launch()
        defer { app.terminate() }
        openBuilder(in: app)
        let name = app.textFields["showPickList.builder.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        let defaultName = try XCTUnwrap(name.placeholderValue)
        XCTAssertTrue(defaultName.hasPrefix("Pick List"))
        tap("showPickList.builder.condition", in: app)
        tap("Damaged", in: app)
        tap("showPickList.builder.preview", in: app)
        tap("showPickList.builder.row.8403.16", in: app)
        tap("showPickList.builder.quantity.8403.16", in: app)
        setText("3", field: "showPickList.builder.quantityInput", in: app)
        tap("showPickList.builder.saveQuantity", in: app)
        tap("showPickList.builder.reviewSelection", in: app)
        chooseDestinationAndCreate(in: app)
        XCTAssertTrue(app.buttons["showPickList.start"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "3 planned copies")).firstMatch.exists)
        XCTAssertTrue(app.navigationBars[defaultName].exists)

        tap("showPickList.editPlan", in: app)
        tap("showPickList.builder.reviewSelection", in: app)
        tap("showPickList.builder.reviewQuantity.8403.16", in: app)
        setText("2", field: "showPickList.builder.quantityInput", in: app)
        tap("showPickList.builder.saveQuantity", in: app)
        tap("showPickList.builder.create", in: app)
        let revisedCount = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "2 planned copies")).firstMatch
        XCTAssertTrue(revisedCount.waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars[defaultName].exists)
    }

    private func chooseDestinationAndCreate(in app: XCUIApplication,
                                            file: StaticString = #filePath, line: UInt = #line) {
        tap("showPickList.builder.destination", in: app, file: file, line: line)
        tap("showPickList.builder.chooseDestination.8404", in: app, file: file, line: line)
        tap("showPickList.builder.create", in: app, file: file, line: line)
    }

    private func launch(arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        app.launchArguments = ["-autoDatabaseUpdates", "NO", "-betaAutomaticIPAllowlist", "NO",
                               "--show-transactions-ui-fixture", "--show-pick-list-fixture",
                               "--show-transactions-fixture-id=" + UUID().uuidString] + arguments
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

    private func tap(_ id: String, in app: XCUIApplication, towardTop: Bool = false,
                     file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons[id].firstMatch
        if !button.waitForExistence(timeout: 1) || !button.isHittable {
            guard UITestInteraction.reveal(button, in: app, towardTopWhenMissing: towardTop, file: file, line: line)
            else { return }
        }
        XCTAssertTrue(button.isEnabled, file: file, line: line)
        button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func back(from title: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(UITestInteraction.tapToolbar(app.navigationBars[title].buttons.element(boundBy: 0), in: app,
                                                   file: file, line: line), file: file, line: line)
    }

    private func setText(_ text: String, field id: String, in app: XCUIApplication,
                         file: StaticString = #filePath, line: UInt = #line) {
        let field = app.textFields[id]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND hittable == true"),
                                               object: field)
        if XCTWaiter.wait(for: [ready], timeout: 2) != .completed {
            guard UITestInteraction.reveal(field, in: app, file: file, line: line) else { return }
        }
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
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

extension UITestInteraction {
    /// The review captures the editor before tapping Save. Both flows need the
    /// right-aligned starting zero replaced and the new quantity validated first.
    static func enterPickedQuantity(_ value: String, in app: XCUIApplication,
                                    file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let field = app.textFields["showPickList.quantityField"]
        let save = app.buttons["showPickList.saveQuantity"]
        guard tap(field, in: app, file: file, line: line) else { return save }
        replaceTrailingNumber(value, in: field, file: file, line: line)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                               object: save)
        if XCTWaiter.wait(for: [ready], timeout: 5) != .completed {
            let actual = field.exists ? (field.value as? String ?? "<empty>") : "<missing>"
            let status = save.exists ? (save.isEnabled ? "enabled" : "disabled") : "missing"
            XCTFail("Expected Save enabled for \(value) picked copies, observed '\(actual)' with Save \(status)",
                    file: file, line: line)
        }
        return save
    }
}
