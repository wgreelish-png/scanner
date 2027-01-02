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

    func testPriceTagNameSurvivesRelaunchAndCanBeRemovedInSettings() {
        let app = launch(arguments: ["--uitest-beta-setup", "--uitest-price-tag-name"])
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["betaSetup.skip"].waitForExistence(timeout: 10))
        UITestInteraction.tapToolbar(app.buttons["betaSetup.skip"], in: app)
        let field = app.textFields["priceTagName.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["priceTagName.save"].isEnabled)
        field.tap()
        field.typeText("Will")
        UITestInteraction.tap(app.buttons["priceTagName.save"], in: app)
        XCTAssertTrue(app.tabBars.buttons["Scan"].waitForExistence(timeout: 5))

        app.terminate()
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["Settings"].waitForExistence(timeout: 10))
        XCTAssertFalse(field.exists)
        UITestInteraction.tapToolbar(app.tabBars.buttons["Settings"], in: app)
        UITestInteraction.tap(app.buttons["settings.priceTagName"], in: app)
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual((field.value as? String)?.uppercased(), "WILL")
        UITestInteraction.tap(app.buttons["priceTagName.hide"], in: app)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["Scan"].waitForExistence(timeout: 10))
        XCTAssertFalse(field.exists)
    }

    func testQuickFeedbackSavesLocallyWithoutSending() {
        let app = launch()
        defer { app.terminate() }
        UITestInteraction.tapToolbar(app.buttons["betaSetup.skip"], in: app)
        UITestInteraction.tapToolbar(app.tabBars.buttons["Settings"], in: app)
        UITestInteraction.tapToolbar(app.buttons["quickFeedback.open"], in: app)
        let note = app.descendants(matching: .any)["quickFeedback.note"].firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        let save = app.buttons["quickFeedback.submit"]
        XCTAssertFalse(save.isEnabled)
        note.tap()
        note.typeText("Local test report")
        XCTAssertTrue(save.isEnabled)
        UITestInteraction.tap(save, in: app)
        XCTAssertTrue(app.staticTexts["Saved on this iPhone"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["quickFeedback.retry"].exists)
        UITestInteraction.tapToolbar(app.navigationBars["Quick Feedback"].buttons["Done"], in: app)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    }

    func testPriceTagNameCanBeDeclinedOnce() {
        let app = launch(arguments: ["--uitest-beta-setup", "--uitest-price-tag-name"])
        defer { app.terminate() }
        choose("standalone", expecting: "Set up your scanner", in: app)
        choose("next", expecting: "Ready to scan", in: app)
        UITestInteraction.tap(app.buttons["betaSetup.finish"], in: app)
        XCTAssertTrue(app.buttons["priceTagName.hide"].waitForExistence(timeout: 5))
        UITestInteraction.tap(app.buttons["priceTagName.hide"], in: app)
        XCTAssertTrue(app.tabBars.buttons["Scan"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["Scan"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.textFields["priceTagName.field"].exists)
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
        UITestInteraction.tap(app.buttons["betaSetup.server"], in: app)
        XCTAssertTrue(app.textFields["researchConnection.address"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["researchConnection.shipperID"].exists)
        UITestInteraction.tapToolbar(app.navigationBars.buttons.element(boundBy: 0), in: app)
        UITestInteraction.tap(app.buttons["betaSetup.research"], in: app)
        XCTAssertTrue(app.textFields["researchConnection.shipperID"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["researchConnection.address"].exists)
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

    func testScanHomeResumesPausedBinderScanAndAddsBothCopies() {
        assertStandaloneScan(to: "binder", flow: .resume)
    }

    func testInventoryAddButtonTracksCopiesAfterEditingOneScan() {
        assertStandaloneScan(to: "unassigned", flow: .editQuantity)
    }

    func testHomeResumesPostShowAsACountAndOffersBothOutcomes() {
        let app = launch(arguments: ["--uitest-beta-setup", "--show-inventory-source-price-fixture",
                                     "-defaultGame", "Pokémon", "-scannerDetailsCollapsed", "NO"])
        defer { app.terminate() }
        choose("standalone", expecting: "Set up your scanner", in: app)
        choose("next", expecting: "Ready to scan", in: app)
        UITestInteraction.tap(app.buttons["betaSetup.finish"], in: app)
        UITestInteraction.tap(app.tabBars.buttons["Show"], in: app)
        UITestInteraction.tap(app.buttons["show.postShowCount"], in: app)
        UITestInteraction.tap(app.buttons["postShow.location"], in: app)
        UITestInteraction.tap(app.buttons["showInventory.location.binder"], in: app)
        UITestInteraction.tap(app.buttons["postShow.start"], in: app)
        func confirmCard() {
            XCTAssertTrue(app.navigationBars["Choose the Card"].waitForExistence(timeout: 10))
            UITestInteraction.tap(app.buttons["scanReview.add.mock:Appended Show Card"], in: app)
            let review = app.buttons["scanner.finishRescan"]
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                                   object: review)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed)
            XCTAssertEqual(review.label, "Review Count")
            XCTAssertEqual(app.buttons["scanner.close"].label, "Save and Close")
            XCTAssertFalse(app.buttons["scanner.addToInventory"].exists)
        }
        confirmCard()
        UITestInteraction.tap(app.buttons["scanner.close"], in: app)
        XCTAssertTrue(app.buttons["postShow.resume"].waitForExistence(timeout: 8))
        app.terminate()
        app.launch()
        let resume = app.buttons["home.resumeCount.binder"]
        XCTAssertTrue(resume.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["home.resumeInventory.binder"].exists)
        XCTAssertEqual(app.buttons["home.scanInventoryLocation"].value as? String, "Unassigned")
        selectHomeOption("Binder", menu: "home.scanInventoryLocation", in: app)
        XCTAssertFalse(app.buttons["home.scanInventory"].isEnabled)
        UITestInteraction.tap(resume, in: app)
        confirmCard()
        UITestInteraction.tap(app.buttons["scanner.finishRescan"], in: app)
        XCTAssertTrue(app.buttons["postShow.add"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["postShow.apply"].exists)
        UITestInteraction.tap(app.buttons["postShow.save"], in: app)
        XCTAssertTrue(resume.waitForExistence(timeout: 8))
        XCTAssertTrue(resume.label.contains("2 cards"))
    }

    private func selectHomeOption(_ title: String, menu: String, in app: XCUIApplication,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let control = app.buttons[menu]
        UITestInteraction.tap(control, in: app, file: file, line: line)
        let option = app.buttons[title]
        XCTAssertTrue(option.waitForExistence(timeout: 5), file: file, line: line)
        option.tap()
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", title), object: control)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed, file: file, line: line)
    }

    func testScanHomeRemembersGameCameraConditionAndLocationAfterRelaunch() throws {
        let app = launch()
        defer { app.terminate() }
        choose("standalone", expecting: "Set up your scanner", in: app)
        choose("next", expecting: "Ready to scan", in: app)
        UITestInteraction.tap(app.buttons["betaSetup.finish"], in: app)
        XCTAssertTrue(app.buttons["home.game"].waitForExistence(timeout: 5))

        // These three settings are device-wide. Change each from its current
        // value without launch argument overrides, then restore it after testing.
        let options = [("home.game", "Magic: The Gathering", "Pokémon"),
                       ("home.camera", "Photo Scan", "Live Scan"),
                       ("home.condition", "Lightly Played", "Near Mint")]
        var changes: [(menu: String, original: String, selected: String)] = []
        for (menu, preferred, alternate) in options {
            let original = try XCTUnwrap(app.buttons[menu].value as? String)
            let selected = original == preferred ? alternate : preferred
            selectHomeOption(selected, menu: menu, in: app)
            changes.append((menu, original, selected))
        }
        selectHomeOption("Binder", menu: "home.scanInventoryLocation", in: app)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["home.scanInventoryLocation"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["home.scanInventoryLocation"].value as? String, "Binder")
        for change in changes {
            XCTAssertEqual(app.buttons[change.menu].value as? String, change.selected, change.menu)
        }
        for change in changes {
            selectHomeOption(change.original, menu: change.menu, in: app)
        }
    }

    private enum StandaloneScanFlow { case single, resume, editQuantity }

    private func assertStandaloneScan(to destination: String, flow: StandaloneScanFlow = .single) {
        let app = launch(arguments: ["--uitest-beta-setup", "--show-inventory-source-price-fixture",
                                     "-defaultGame", "Pokémon", "-scannerDetailsCollapsed", "NO"])
        defer { app.terminate() }
        choose("standalone", expecting: "Set up your scanner", in: app)
        choose("next", expecting: "Ready to scan", in: app)
        UITestInteraction.tap(app.buttons["betaSetup.finish"], in: app)
        if destination == "binder" {
            selectHomeOption("Binder", menu: "home.scanInventoryLocation", in: app)
        }
        UITestInteraction.tap(app.buttons["home.scanInventory"], in: app)
        let add = app.buttons["scanner.addToInventory"]
        let resume = app.buttons["home.resumeInventory." + destination]
        func assertPending(_ title: String) {
            let saved = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == true AND enabled == true AND label == %@", title), object: add)
            XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 8), .completed, title)
            XCTAssertEqual(app.buttons["scanner.close"].label, "Save and Close")
            XCTAssertFalse(app.buttons["scanner.finishRescan"].exists)
        }
        func confirmCard() {
            XCTAssertTrue(app.navigationBars["Choose the Card"].waitForExistence(timeout: 10))
            UITestInteraction.tap(app.buttons["scanReview.add.mock:Appended Show Card"], in: app)
        }
        confirmCard()
        assertPending("Add 1 Card")
        switch flow {
        case .single: break
        case .resume:
            UITestInteraction.tap(app.buttons["scanner.close"], in: app)
            XCTAssertTrue(resume.waitForExistence(timeout: 8))
            app.terminate()
            app.launch()
            XCTAssertTrue(resume.waitForExistence(timeout: 10))
            UITestInteraction.tap(resume, in: app)
            confirmCard()
            assertPending("Add 2 Cards")
            XCTAssertEqual(app.buttons["scanner.inventoryLocation"].value as? String, "Binder")
        case .editQuantity:
            // The fixture emits a new match on every camera restart. Pause
            // during the edit so both copies must come from this one row.
            UITestInteraction.tap(app.buttons["scanner.pause"], in: app)
            let recent = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "scanner.recentCard."))
            UITestInteraction.tap(recent.firstMatch, in: app)
            XCTAssertTrue(app.navigationBars["Card Details"].waitForExistence(timeout: 5))
            let quantity = app.steppers["cardEditor.quantity"]
            UITestInteraction.tap(quantity.buttons["cardEditor.quantity-Increment"], in: app,
                                  identifier: "cardEditor.quantity-Increment")
            UITestInteraction.tapToolbar(app.buttons["cardEditor.save"], in: app)
            assertPending("Add 2 Cards")
            XCTAssertEqual(recent.count, 1)
        }
        UITestInteraction.tap(add, in: app)
        XCTAssertTrue(app.navigationBars["Finished Scan"].waitForExistence(timeout: 8))
        UITestInteraction.tap(app.buttons["priceTags.finishedScanSummary.close"], in: app)
        XCTAssertTrue(app.buttons["home.startNewScan"].waitForExistence(timeout: 8))
        XCTAssertFalse(resume.exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["Show"].waitForExistence(timeout: 10))
        app.tabBars.buttons["Show"].tap()
        UITestInteraction.tap(app.buttons["show.inventory"], in: app)
        UITestInteraction.selectInventoryScope(destination, in: app)
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@",
                                                     "showInventory.item.", "Appended Show Card")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        let expected = flow == .single ? "1 copy available" : "2 copies available"
        XCTAssertTrue(app.staticTexts["showInventory.quantity"].label.contains(expected))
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
        app.tabBars.buttons["Scan"].tap()
        XCTAssertTrue(app.buttons["home.scanInventory"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["home.scanInventory"].isEnabled)
    }

    func testSkipSetupRemainsAvailableWithoutSigningIn() {
        let app = launch()
        defer { app.terminate() }
        choose("connect", expecting: "Your account", in: app)
        UITestInteraction.tap(app.buttons["betaSetup.skip"], in: app)
        XCTAssertTrue(app.buttons["home.startNewScan"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["home.scanInventory"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["home.scanInventory"].isEnabled)
        XCTAssertEqual(app.buttons["home.scanInventoryLocation"].value as? String, "Unassigned")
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
            XCTAssertTrue(text.contains("\(count) copies in local stock"), text)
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
