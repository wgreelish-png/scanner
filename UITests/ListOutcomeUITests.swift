import XCTest

/// Records only explicit list outcomes through the ordinary saved-list UI.
@MainActor final class ListOutcomeUITests: XCTestCase {
    func testTransactionReviewDoesNotRecordUntilConfirmedAndNothingHappenedPersists() async throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        let suffix = String(UUID().uuidString.prefix(8))
        let recordedName = "UITest Outcome \(suffix)"
        let untouchedName = "UITest Unmarked \(suffix)"
        app.launchArguments = ["-autoDatabaseUpdates", "NO", "-betaAutomaticIPAllowlist", "NO"]
        app.launch()
        defer { app.terminate() }
        openLists(in: app)
        createList(recordedName, in: app)
        createList(untouchedName, in: app)
        openList(untouchedName, in: app)
        assertOutcome("No status", in: app)
        XCTAssertEqual(app.buttons["list.recordTransaction"].label, "Record Transaction")

        // Review uses the list and current offer directly. Merely opening and
        // cancelling checkout never marks an empty list as a purchase.
        _ = UITestInteraction.tap(app.buttons["list.recordTransaction"], in: app)
        XCTAssertTrue(app.navigationBars["Confirm Transaction"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["showTransaction.kind.purchase"].exists)
        XCTAssertFalse(app.buttons["showTransaction.incomingList"].exists)
        XCTAssertFalse(app.buttons["showTransaction.record"].isEnabled)
        _ = UITestInteraction.tapToolbar(app.buttons["Cancel"].firstMatch, in: app)
        assertOutcome("No status", in: app)
        relaunchToLists(in: app)
        assertRow(untouchedName, outcome: "No status", in: app)
        assertRow(recordedName, outcome: "No status", in: app)
        openList(recordedName, in: app)

        _ = UITestInteraction.tap(app.buttons["list.recordTransaction"], in: app)
        XCTAssertTrue(app.navigationBars["Confirm Transaction"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["showTransaction.kind.trade"].exists)
        XCTAssertFalse(app.buttons["showTransaction.editIncomingList"].exists)
        XCTAssertFalse(app.buttons["showTransaction.reloadIncoming"].exists)
        _ = UITestInteraction.tapToolbar(app.buttons["Cancel"].firstMatch, in: app)
        assertOutcome("No status", in: app)
        relaunchToLists(in: app)
        assertRow(recordedName, outcome: "No status", in: app)
        assertRow(untouchedName, outcome: "No status", in: app)
        openList(recordedName, in: app)

        let sections = app.segmentedControls["list.section"]
        XCTAssertTrue(sections.waitForExistence(timeout: 5))
        _ = UITestInteraction.tap(sections.buttons["Offer"], in: app)
        let nothing = app.buttons["list.nothingHappened"]
        _ = UITestInteraction.tap(nothing, in: app)
        assertOutcome("Nothing Happened", in: app)
        XCTAssertEqual(app.buttons["list.recordTransaction"].label, "Record Transaction")
        relaunchToLists(in: app)
        assertRow(recordedName, outcome: "Nothing Happened", in: app)
        assertRow(untouchedName, outcome: "No status", in: app)
        openList(recordedName, in: app)
        assertOutcome("Nothing Happened", in: app)

        // Clearing the outcome retains the saved list and restores the original
        // unmarked state, which is distinct from explicit Nothing Happened.
        tapListOptions(in: app)
        let identifiedClear = app.buttons["list.clearOutcome"]
        let clear = identifiedClear.waitForExistence(timeout: 1)
            ? identifiedClear : app.buttons["Clear List Outcome"].firstMatch
        XCTAssertTrue(clear.waitForExistence(timeout: 5), "List options must open Clear List Outcome.")
        _ = UITestInteraction.tap(clear, in: app)
        assertOutcome("No status", in: app)
        relaunchToLists(in: app)
        assertRow(recordedName, outcome: "No status", in: app)
        assertRow(untouchedName, outcome: "No status", in: app)
        openList(recordedName, in: app)
        assertOutcome("No status", in: app)
        XCTAssertEqual(app.buttons["list.recordTransaction"].label, "Record Transaction")
    }

    private func openLists(in app: XCUIApplication) {
        let open = app.tabBars.buttons["Lists"]
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        _ = UITestInteraction.tapToolbar(open, in: app)
        XCTAssertTrue(app.navigationBars["My Lists"].waitForExistence(timeout: 5))
    }

    private func createList(_ name: String, in app: XCUIApplication) {
        _ = UITestInteraction.tapToolbar(app.buttons["savedLists.newList"], in: app)
        let input = app.textFields["savedLists.newName"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        _ = UITestInteraction.tap(input, in: app); input.typeText(name + "\n")
        _ = UITestInteraction.tapToolbar(app.buttons["savedLists.create"], in: app)
        XCTAssertTrue(row(name, in: app).waitForExistence(timeout: 5))
    }

    private func row(_ name: String, in app: XCUIApplication) -> XCUIElement {
        app.cells.containing(.staticText, identifier: name).firstMatch
    }

    private func openList(_ name: String, in app: XCUIApplication) {
        let saved = row(name, in: app)
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        _ = UITestInteraction.tap(saved, in: app, identifier: "savedList.row")
        XCTAssertTrue(app.staticTexts["list.quantity"].waitForExistence(timeout: 5))
    }

    private func assertRow(_ name: String, outcome: String, in app: XCUIApplication) {
        let saved = row(name, in: app)
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        if outcome == "No status" {
            XCTAssertFalse(saved.staticTexts[outcome].exists)
            XCTAssertFalse(saved.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", "savedList.outcome.")).firstMatch.exists)
        } else {
            XCTAssertTrue(saved.staticTexts[outcome].exists, "Saved list \(name) must show \(outcome)")
        }
    }

    private func assertOutcome(_ expected: String, in app: XCUIApplication) {
        let value = app.staticTexts["list.outcomeValue"]
        if expected == "No status" {
            XCTAssertTrue(app.staticTexts["list.quantity"].waitForExistence(timeout: 5))
            let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: value)
            XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 5), .completed)
            XCTAssertFalse(app.staticTexts["list.outcomeRecordedAt"].exists)
            return
        }
        XCTAssertTrue(value.waitForExistence(timeout: 5))
        let label = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", expected), object: value)
        XCTAssertEqual(XCTWaiter.wait(for: [label], timeout: 5), .completed,
                       "Expected explicit list outcome \(expected); actual: \(value.label)")
        XCTAssertTrue(app.staticTexts["list.outcomeRecordedAt"].exists)
    }

    private func tapListOptions(in app: XCUIApplication,
                                file: StaticString = #filePath, line: UInt = #line) {
        let options = app.navigationBars.buttons["list.options"]
        XCTAssertTrue(options.waitForExistence(timeout: 5), file: file, line: line)
        guard options.exists else { return }
        XCTAssertEqual(app.state, .runningForeground, file: file, line: line)
        XCTAssertFalse(app.alerts.firstMatch.exists, file: file, line: line)
        XCTAssertFalse(XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch.exists,
                       file: file, line: line)
        let bounds = options.frame, window = app.windows.firstMatch.frame
        XCTAssertTrue(bounds.width >= 44 && bounds.height >= 44 && window.contains(bounds),
                      "List options must remain a fully visible 44-point target; frame: \(bounds), window: \(window)",
                      file: file, line: line)
        _ = UITestInteraction.tapToolbar(options, in: app, file: file, line: line)
    }

    private func relaunchToLists(in app: XCUIApplication) {
        app.terminate(); app.launch(); openLists(in: app)
    }
}
