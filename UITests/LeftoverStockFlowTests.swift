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
        let binder = app.buttons["leftoverStock.start.binder"]
        XCTAssertTrue(binder.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["leftoverStock.start.topLoaders"].exists)
        UITestInteraction.tap(binder, in: app)

        let location = app.staticTexts["leftoverStock.websiteLocation"]
        XCTAssertTrue(location.waitForExistence(timeout: 5))
        XCTAssertEqual(location.label, "Card Show - Binder")
        XCTAssertFalse(binder.exists)

        UITestInteraction.tapToolbar(app.buttons["leftoverStock.options"], in: app)
        let restart = app.buttons["leftoverStock.restart"]
        XCTAssertTrue(restart.waitForExistence(timeout: 5))
        restart.tap()
        let topLoaders = app.buttons["leftoverStock.restart.topLoaders"]
        XCTAssertTrue(topLoaders.waitForExistence(timeout: 5))
        topLoaders.tap()

        let newBaseline = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Card Show - Toploaders"), object: location)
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
        XCTAssertTrue(app.navigationBars["Leftover Stock"].waitForExistence(timeout: 10))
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
