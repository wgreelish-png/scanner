import XCTest

@MainActor final class BetaSetupUITests: XCTestCase {
    private func launch(arguments: [String] = ["--uitest-beta-setup"]) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["SCANNER_SETUP_TEST_PROFILE"] = UUID().uuidString
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        app.launchArguments = ["-autoDatabaseUpdates", "NO", "-betaAutomaticIPAllowlist", "NO"] + arguments
        app.launch()
        return app
    }

    private func choose(_ identifier: String, expecting title: String, in app: XCUIApplication,
                        file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons["betaSetup." + identifier]
        XCTAssertTrue(button.waitForExistence(timeout: 10), file: file, line: line)
        UITestInteraction.tap(button, in: app, file: file, line: line)
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5), file: file, line: line)
    }

    func testSetupCanReachScanWithoutCredentialsAndReopenFeatureAccess() {
        let app = launch()
        defer { app.terminate() }
        choose("standalone", expecting: "Set up your scanner", in: app)
        XCTAssertTrue(app.buttons["betaSetup.downloads"].exists)
        XCTAssertFalse(app.buttons["betaSetup.signIn"].exists)
        choose("next", expecting: "Ready to scan", in: app)
        XCTAssertFalse(app.buttons["betaSetup.research"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["betaSetup.localInventories"].exists)
        UITestInteraction.tap(app.buttons["betaSetup.finish"], in: app)
        let settings = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        XCTAssertTrue(app.tabBars.buttons["Scan"].isSelected)
        XCTAssertTrue(app.buttons["home.scanInventory"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["home.leftoverStock"].exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["home.scanInventory"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["betaSetup.standalone"].exists)
        UITestInteraction.tap(app.tabBars.buttons["Settings"], in: app)
        UITestInteraction.tap(app.buttons["settings.access"], in: app)
        XCTAssertTrue(app.navigationBars["Feature Access"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Public market prices"].exists)
        XCTAssertFalse(app.secureTextFields.firstMatch.exists)
    }

    func testStandaloneCanSourceLocalInventoryWithoutOpeningSignInOrCamera() {
        let app = launch()
        defer { app.terminate() }
        choose("standalone", expecting: "Set up your scanner", in: app)
        choose("next", expecting: "Ready to scan", in: app)
        UITestInteraction.tap(app.buttons["betaSetup.finish"], in: app)
        let show = app.tabBars.buttons["Show"]
        XCTAssertTrue(show.waitForExistence(timeout: 5))
        show.tap()
        UITestInteraction.tap(app.buttons["show.inventory"], in: app)
        XCTAssertTrue(app.navigationBars["Show Inventory"].waitForExistence(timeout: 5))
        let scope = app.buttons["showInventory.chooseLocation"]
        XCTAssertTrue(scope.waitForExistence(timeout: 5))
        if scope.value as? String != "All Inventory" {
            UITestInteraction.selectInventoryScope("all", in: app)
        }
        UITestInteraction.openInventorySettings(in: app)
        for action in ["scanMore", "addCards"] {
            let button = app.buttons["showInventory." + action]
            XCTAssertTrue(UITestInteraction.reveal(button, in: app))
            XCTAssertTrue(button.isEnabled)
        }
        UITestInteraction.tap(app.buttons["showInventory.fromList"], in: app)
        XCTAssertTrue(app.buttons["showInventory.location.topLoaders"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["showInventory.location.unassigned"].exists)
        UITestInteraction.tap(app.buttons["showInventory.location.binder"], in: app)
        XCTAssertTrue(app.navigationBars["Source from List"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.secureTextFields.firstMatch.exists)
    }

    func testAddingLocalLocationMakesItAvailableToTheScannerAfterRelaunch() {
        let app = launch()
        defer { app.terminate() }
        choose("standalone", expecting: "Set up your scanner", in: app)
        choose("next", expecting: "Ready to scan", in: app)
        UITestInteraction.tap(app.buttons["betaSetup.finish"], in: app)
        UITestInteraction.tap(app.tabBars.buttons["Show"], in: app)
        UITestInteraction.tap(app.buttons["show.inventory"], in: app)
        UITestInteraction.openInventorySettings(in: app)
        UITestInteraction.tap(app.buttons["showInventory.addLocalLocation"], in: app)
        let name = app.textFields["showInventory.localName"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("Slabs")
        UITestInteraction.tap(app.buttons["showInventory.saveLocalLocation"], in: app)
        XCTAssertTrue(app.descendants(matching: .any)["showInventory.localLocationAdded"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["home.scanInventoryLocation"].waitForExistence(timeout: 10))
        UITestInteraction.tap(app.buttons["home.scanInventoryLocation"], in: app)
        XCTAssertTrue(app.buttons["Slabs"].waitForExistence(timeout: 5))
    }

    func testStandaloneScanGoesOnlyToBinderAndSurvivesRestart() {
        assertStandaloneScan(to: "binder")
    }

    func testStandaloneScanDefaultsToUnassignedAndSurvivesRestart() {
        assertStandaloneScan(to: "unassigned")
    }

    private func assertStandaloneScan(to destination: String) {
        let app = launch(arguments: ["--uitest-beta-setup", "--show-inventory-source-price-fixture",
                                     "-defaultGame", "Pokémon", "-scannerDetailsCollapsed", "NO"])
        defer { app.terminate() }
        choose("standalone", expecting: "Set up your scanner", in: app)
        choose("next", expecting: "Ready to scan", in: app)
        UITestInteraction.tap(app.buttons["betaSetup.finish"], in: app)
        if destination == "binder" {
            UITestInteraction.tap(app.buttons["home.scanInventoryLocation"], in: app)
            let binder = app.buttons["Binder"]
            XCTAssertTrue(binder.waitForExistence(timeout: 5))
            binder.tap()
        } else {
            UITestInteraction.tap(app.buttons["home.scanInventory"], in: app)
        }
        XCTAssertTrue(app.navigationBars["Choose the Card"].waitForExistence(timeout: 10))
        UITestInteraction.tap(app.buttons["scanReview.add.mock:Appended Show Card"], in: app)
        let add = app.buttons["scanner.addToInventory"]
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: add)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 8), .completed)
        XCTAssertFalse(app.buttons["scanner.finishRescan"].exists)
        UITestInteraction.tap(add, in: app)
        XCTAssertTrue(app.navigationBars["Finished Scan"].waitForExistence(timeout: 8))
        UITestInteraction.tap(app.buttons["priceTags.finishedScanSummary.close"], in: app)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["Show"].waitForExistence(timeout: 10))
        app.tabBars.buttons["Show"].tap()
        UITestInteraction.tap(app.buttons["show.inventory"], in: app)
        UITestInteraction.selectInventoryScope(destination, in: app)
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@",
                                                     "showInventory.item.", "Appended Show Card")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        UITestInteraction.selectInventoryScope("topLoaders", in: app)
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: row)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 5), .completed)
    }

    func testConnectGuideCanGoBackToStandaloneAndReopenFromSettings() {
        let app = launch()
        defer { app.terminate() }
        choose("connect", expecting: "Your account", in: app)
        XCTAssertTrue(app.buttons["betaSetup.signIn"].exists)
        UITestInteraction.tap(app.buttons["betaSetup.back"], in: app)
        choose("standalone", expecting: "Set up your scanner", in: app)
        choose("next", expecting: "Ready to scan", in: app)
        choose("back", expecting: "Set up your scanner", in: app)
        choose("next", expecting: "Ready to scan", in: app)
        UITestInteraction.tap(app.buttons["betaSetup.finish"], in: app)

        let settings = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        UITestInteraction.tap(app.buttons["settings.setup"], in: app)
        choose("connect", expecting: "Your account", in: app)
        choose("next", expecting: "Show locations", in: app)
        XCTAssertTrue(app.buttons["betaSetup.locations"].exists)
        choose("next", expecting: "Set up your scanner", in: app)
        choose("next", expecting: "Optional services", in: app)
        choose("next", expecting: "Ready to scan", in: app)
        UITestInteraction.tap(app.buttons["betaSetup.finish"], in: app)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        XCTAssertTrue(settings.isSelected)
        app.tabBars.buttons["Show"].tap()
        XCTAssertTrue(app.buttons["show.pickLists"].waitForExistence(timeout: 5))
    }

    func testSkipSetupRemainsAvailableWithoutSigningIn() {
        let app = launch()
        defer { app.terminate() }
        choose("connect", expecting: "Your account", in: app)
        UITestInteraction.tap(app.buttons["betaSetup.skip"], in: app)
        XCTAssertTrue(app.buttons["home.startNewScan"].waitForExistence(timeout: 5))
    }

    func testLocalListAddsOneCopyAndCannotBePostedTwiceAfterRelaunch() {
        // The isolated fixture supplies three cards on hand and one on a saved list.
        let app = launch(arguments: ["--show-transactions-ui-fixture", "--show-offer-checkout-fixture",
                                     "--show-transactions-fixture-id=" + UUID().uuidString])
        defer { app.terminate() }
        func assertStock(_ count: Int) {
            let inventory = app.buttons["show.inventory"]
            XCTAssertTrue(inventory.waitForExistence(timeout: 10))
            let text = ([inventory.label, inventory.value as? String ?? ""] +
                        inventory.staticTexts.allElementsBoundByIndex.map(\.label)).joined(separator: " ")
            XCTAssertTrue(text.contains("\(count) cards in local stock"), text)
        }
        assertStock(3)
        UITestInteraction.tap(app.buttons["showFixture.reviewOffer"], in: app)
        UITestInteraction.tap(app.buttons["list.addOwnedInventory"], in: app)
        UITestInteraction.tap(app.buttons["list.confirmAddOwnedInventory"], in: app)
        XCTAssertTrue(app.staticTexts["list.inventoryAdded"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        assertStock(4)
        UITestInteraction.tap(app.buttons["showFixture.reviewOffer"], in: app)
        XCTAssertTrue(app.buttons["list.recordTransaction"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["list.addOwnedInventory"].exists)
    }
}
