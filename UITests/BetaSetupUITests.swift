import XCTest

@MainActor final class BetaSetupUITests: XCTestCase {
    func testSetupCanReachScanWithoutCredentialsAndReopenFeatureAccess() {
        continueAfterFailure = false
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        app.launchArguments = ["--uitest-beta-setup", "-autoDatabaseUpdates", "NO", "-betaAutomaticIPAllowlist", "NO"]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["betaSetup.signIn"].waitForExistence(timeout: 10))
        for expected in ["Show locations", "Set up your scanner", "Optional services", "Ready to scan"] {
            UITestInteraction.tap(app.buttons["betaSetup.next"], in: app)
            XCTAssertTrue(app.staticTexts[expected].waitForExistence(timeout: 4))
        }
        UITestInteraction.tap(app.buttons["betaSetup.finish"], in: app)
        let settings = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        XCTAssertTrue(app.tabBars.buttons["Scan"].isSelected)
        settings.tap()
        UITestInteraction.tap(app.buttons["settings.access"], in: app)
        XCTAssertTrue(app.navigationBars["Feature Access"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Public market prices"].exists)
        XCTAssertFalse(app.secureTextFields.firstMatch.exists)
    }
}
