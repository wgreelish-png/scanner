import XCTest

@MainActor final class LeftoverStockFlowTests: XCTestCase {
    func testChoosesWebsiteLocationAndExplicitlyRestartsWithAnotherBaseline() {
        continueAfterFailure = false
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        app.launchArguments = ["-autoDatabaseUpdates", "NO", "-betaAutomaticIPAllowlist", "NO",
                               "--uitest-leftover-stock", "--leftover-location-fixture"]
        app.launch(); defer { app.terminate() }
        let cabinet = app.buttons["leftoverStock.start.website:9002"]
        XCTAssertTrue(cabinet.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["leftoverStock.start.website:9003"].exists)
        UITestInteraction.tap(cabinet, in: app)

        let location = app.staticTexts["leftoverStock.websiteLocation"]
        XCTAssertTrue(location.waitForExistence(timeout: 5))
        XCTAssertEqual(location.label, "Glass Cabinet")
        XCTAssertFalse(cabinet.exists)

        UITestInteraction.tapToolbar(app.buttons["leftoverStock.options"], in: app)
        let restart = app.buttons["leftoverStock.restart"]
        XCTAssertTrue(restart.waitForExistence(timeout: 5))
        restart.tap()
        let annex = app.buttons["leftoverStock.restart.website:9003"]
        XCTAssertTrue(annex.waitForExistence(timeout: 5))
        annex.tap()

        let newBaseline = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Annex Shelves"), object: location)
        XCTAssertEqual(XCTWaiter.wait(for: [newBaseline], timeout: 5), .completed)
        XCTAssertTrue(app.buttons["leftoverStock.finish"].exists)
        XCTAssertFalse(app.buttons["leftoverStock.exportReplacement"].exists)
    }

    func testCompletedCountExportsOnlyPositiveAbsoluteStockWithoutChangingInventory() {
        continueAfterFailure = false
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        app.launchArguments = ["-autoDatabaseUpdates", "NO", "-betaAutomaticIPAllowlist", "NO", "--uitest-leftover-stock"]
        app.launch(); defer { app.terminate() }
        XCTAssertTrue(app.navigationBars["TCGTracking Comparison"].waitForExistence(timeout: 10))
        let export = app.buttons["leftoverStock.exportReplacement"]
        XCTAssertFalse(export.exists && export.isEnabled, "Counting must be explicitly completed before export")
        let finish = app.buttons["leftoverStock.finish"]
        UITestInteraction.tap(finish, in: app, identifier: "leftoverStock.finish")
        let confirm = app.buttons["leftoverStock.confirmFinish"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        UITestInteraction.tap(confirm, in: app, identifier: "leftoverStock.confirmFinish")
        XCTAssertTrue(export.isEnabled)
        UITestInteraction.tap(app.buttons["leftoverFixture.verifyExport"], in: app, identifier: "leftoverFixture.verifyExport")
        XCTAssertTrue(app.staticTexts["2 export rows · 3 cards · Inventory unchanged"].waitForExistence(timeout: 5))
    }
}
