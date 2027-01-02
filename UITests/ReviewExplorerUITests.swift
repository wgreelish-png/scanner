import XCTest

/// Walk the same views a seller sees. Keep account, download, feedback and
/// printer actions at their review boundaries inside the isolated test profile.
@MainActor final class ReviewExplorerUITests: XCTestCase {
    func testConnectedSetupGuide() {
        let app = reviewLaunch(["-defaultGame", "Pokémon"])
        XCTAssertTrue(app.buttons["betaSetup.connect"].waitForExistence(timeout: 10))
        UITestInteraction.tap(app.buttons["betaSetup.connect"], in: app)
        XCTAssertTrue(app.staticTexts["Your account"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["betaSetup.signIn"].exists)
        reviewCapture(app, "05-setup-connect", "Account setup before signing in")
        UITestInteraction.tap(app.buttons["betaSetup.back"], in: app)
        XCTAssertTrue(app.buttons["betaSetup.standalone"].waitForExistence(timeout: 5))
    }

    func testDownloadSize() {
        let app = reviewLaunch(["--uitest-download-preview"])
        XCTAssertTrue(app.staticTexts["downloadPreview.title"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["downloadPreview.downloadBytes"].firstMatch.exists)
        let cancel = app.buttons["downloadPreview.cancel"]
        let approve = app.buttons["downloadPreview.continue"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5) && cancel.isHittable,
                      "The size preview must expose a tappable downloadPreview.cancel button")
        XCTAssertTrue(approve.exists && approve.isHittable,
                      "The size preview must expose a tappable downloadPreview.continue button")
        XCTAssertEqual(approve.label, "Download & Continue")
        XCTAssertFalse(app.staticTexts["downloadPreview.fixtureOutcome"].exists)
        reviewCapture(app, "06-download-size", "Compare network transfer and free storage")
        UITestInteraction.tap(cancel, in: app)
        let outcome = app.staticTexts["downloadPreview.fixtureOutcome"]
        XCTAssertTrue(outcome.waitForExistence(timeout: 5))
        XCTAssertEqual(outcome.label, "Download cancelled")
    }

    func testUnavailableDownloadSize() {
        let app = reviewLaunch(["--uitest-download-preview", "--uitest-download-preview-unavailable"])
        let notice = app.descendants(matching: .any)["downloadPreview.unavailable"].firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["downloadPreview.retry"].exists,
                      "The unavailable-size notice must keep the Retry Size Check button accessible")
        let approve = app.buttons["downloadPreview.continue"]
        XCTAssertTrue(approve.waitForExistence(timeout: 5) && approve.isHittable,
                      "An unavailable estimate must still expose downloadPreview.continue")
        XCTAssertEqual(approve.label, "Continue Without Estimate")
        XCTAssertTrue(app.buttons["downloadPreview.cancel"].isHittable,
                      "An unavailable estimate must still allow cancellation")
        let outcome = app.staticTexts["downloadPreview.fixtureOutcome"]
        XCTAssertFalse(outcome.exists)
        reviewCapture(app, "07-download-unknown", "Decide whether to continue without a size estimate")
        UITestInteraction.tap(approve, in: app)
        XCTAssertTrue(outcome.waitForExistence(timeout: 5))
        XCTAssertEqual(outcome.label, "Download approved")
    }

    func testCompareMatches() {
        let app = matchingScanner()
        let first = app.buttons["scanReview.add.mock:compare:1"]
        let second = app.buttons["scanReview.add.mock:compare:2"]
        XCTAssertTrue(first.waitForExistence(timeout: 5) && second.exists)
        XCTAssertTrue(first.label.contains("Alpha Set") && second.label.contains("Beta Set"))
        XCTAssertLessThan(first.frame.midX, second.frame.midX)
        reviewCapture(app, "161-match-choice", "Compare two matches and their printings")
        let other = app.buttons["scanReview.add.mock:compare:3"]
        guard UITestInteraction.reveal(other, in: app) else { return }
        XCTAssertTrue(other.label.contains("Gamma Set"))
        reviewCapture(app, "162-match-alternatives", "Review the remaining match before adding anything")
    }

    func testPatternPicker() {
        let app = matchingScanner(["--scanner-white-flare-fixture"])
        let picker = app.segmentedControls["scanReview.patternVersion"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        XCTAssertTrue(picker.buttons["Regular"].isSelected)
        UITestInteraction.tap(picker.buttons["Poké Ball"], in: app)
        let pattern = app.buttons["scanReview.add.p:642406"]
        XCTAssertTrue(pattern.waitForExistence(timeout: 5))
        XCTAssertTrue(picker.buttons["Poké Ball"].isSelected)
        XCTAssertTrue(pattern.label.contains("Mienfoo (Poke Ball Pattern)"))
        reviewCapture(app, "163-pattern-match", "Choose a pattern variant of the same card")
    }

    func testRecentScansAndEditor() {
        let app = reviewLaunch(["--uitest-scanner-recents", "-scannerDetailsCollapsed", "NO"])
        let newest = app.buttons["scanner.recentCard.20000000-0000-0000-0000-000000000003"]
        let second = app.buttons["scanner.recentCard.20000000-0000-0000-0000-000000000002"]
        XCTAssertTrue(newest.waitForExistence(timeout: 10))
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        XCTAssertLessThan(newest.frame.minY, second.frame.minY)
        XCTAssertTrue(app.buttons["scanner.finishSession"].isEnabled)
        reviewCapture(app, "164-scanner-drawer", "Review recent scans with the camera controls visible")
        // The recent cards are fixed camera overlays. Asking XCTest to scroll
        // them into view can move the drawer instead of opening the editor.
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND hittable == true"), object: newest)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(newest.frame))
        newest.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.navigationBars["Card Details"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["cardEditor.name"].label, "Synthetic scan 3")
        reviewCapture(app, "165-recent-editor", "Edit the newest copy from the scanner")
    }

    func testAccessibilityScanner() {
        let app = reviewLaunch(["--uitest-scanner-recents", "-scannerDetailsCollapsed", "NO",
                                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        XCTAssertTrue(app.buttons["scanner.detailsToggle"].waitForExistence(timeout: 10))
        for name in ["scanner.manualSearch", "scanner.viewList", "scanner.finishSession", "scanner.options"] {
            let action = app.buttons[name]
            XCTAssertTrue(action.waitForExistence(timeout: 5))
            XCTAssertTrue(!action.frame.isEmpty && app.windows.firstMatch.frame.contains(action.frame), name)
        }
        reviewCapture(app, "166-scanner-large-type", "Check scanner controls at the largest Dynamic Type size")
    }

    func testResearchHubAndPSA() {
        let app = openTab("Research")
        XCTAssertTrue(app.navigationBars["Research"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["researchHub.search"].exists)
        XCTAssertTrue(app.buttons["researchHub.scan"].exists)
        reviewCapture(app, "83-research-hub", "Find a card by name, number, set or photo")
        UITestInteraction.tap(app.buttons["home.psaResearch"], in: app)
        XCTAssertTrue(app.navigationBars["Research a PSA Slab"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["psa.certificate"].exists)
        XCTAssertTrue(app.textFields["psa.catalogSearch"].exists)
        XCTAssertFalse(app.navigationBars["Scan PSA Certification"].exists)
        reviewCapture(app, "84-psa-lookup", "Enter a PSA certificate or search the catalog")
    }

    func testMarketActivity() {
        let app = reviewLaunch(["--uitest-card-research", "-researchAccessMethod", "direct"])
        XCTAssertTrue(app.navigationBars["Card Research"].waitForExistence(timeout: 10))
        let period = app.segmentedControls["marketDetails.period"]
        guard UITestInteraction.reveal(period, in: app) else { return }
        XCTAssertTrue(period.buttons["30D"].isSelected)
        guard showChart("marketActivity.priceChart", in: app) else { return }
        reviewCapture(app, "85-market-activity", "Inspect recent market activity")
        guard showChart("marketActivity.volumeChart", in: app) else { return }
        reviewCapture(app, "86-market-volume", "Compare reported sales volume")
    }

    func testMarketEvidence() {
        let app = reviewLaunch(["--uitest-market-evidence"])
        XCTAssertTrue(app.navigationBars["Market Details"].waitForExistence(timeout: 10))
        guard showChart("marketEvidence.priceChart", in: app) else { return }
        reviewCapture(app, "87-market-evidence", "Review price history with market data")
        let period = app.segmentedControls["marketEvidence.volumeWindow"]
        UITestInteraction.tap(period.buttons["365 days"], in: app)
        let unavailable = app.staticTexts["marketEvidence.mpQuantity"]
        guard UITestInteraction.reveal(unavailable, in: app) else { return }
        XCTAssertTrue(period.buttons["365 days"].isSelected)
        let updated = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND (label CONTAINS %@ OR value CONTAINS %@)",
                                   "Unavailable", "Unavailable"), object: unavailable)
        XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 5), .completed)
        reviewCapture(app, "88-missing-volume", "Distinguish unavailable volume from zero sales")
    }

    func testResearchHistory() {
        let app = reviewLaunch(["--uitest-research-evidence"])
        XCTAssertTrue(app.navigationBars["Research & Demand"].waitForExistence(timeout: 10))
        let period = app.segmentedControls["research.historyPeriod"]
        UITestInteraction.tap(period.buttons["All"], in: app)
        XCTAssertTrue(period.buttons["All"].isSelected)
        guard showChart("research.historyChart", in: app) else { return }
        reviewCapture(app, "89-research-history", "Inspect the full price history")
        guard showChart("research.salesHistoryChart", in: app) else { return }
        reviewCapture(app, "170-research-demand", "Check the separate sales history")
    }

    func testProfileAndPreferences() {
        let app = openTab("Settings")
        openSetting("profiles", "Inventory Profiles", in: app)
        let create = app.buttons["profiles.create"]
        guard showElement(create, in: app) else { return }
        XCTAssertFalse(create.isEnabled)
        reviewCapture(app, "93-profiles", "Review profiles and the blank add-account form")
        backFrom("Inventory Profiles", in: app)
        openSetting("offerDefaults", "Offer Defaults", in: app)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        reviewCapture(app, "94-offer-defaults", "Review default cash, trade and maximum buy rates")
    }

    func testScannerAndAPISettings() {
        let app = openTab("Settings")
        openSetting("nsp", "New Scan Plus", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["nsp.mode"].firstMatch.exists)
        reviewCapture(app, "95-nsp-settings", "Check recognition modes before adding a key")
        backFrom("New Scan Plus", in: app)
        openSetting("researchConnection", "TCGTracking API Connection", in: app)
        XCTAssertTrue(app.textFields["researchConnection.shipperID"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.secureTextFields["researchConnection.apiKey"].exists)
        reviewCapture(app, "96-research-connection", "Review the API connection form without signing in")
    }

    func testPrinterAndDatabase() {
        let app = openTab("Settings")
        openSetting("labelPrinter", "Label Printer", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["labelPrinter.connection"].firstMatch.waitForExistence(timeout: 5))
        reviewCapture(app, "97-printer", "Set up a label printer while disconnected")
        backFrom("Label Printer", in: app)
        openSetting("scannerDatabase", "Scanner Database", in: app)
        XCTAssertTrue(app.buttons["settings.refreshDatabaseGames"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["settings.autoDatabaseUpdates"].firstMatch.exists)
        reviewCapture(app, "98-scanner-database", "Check scanner data and update controls")
    }

    func testHelpAndPrivacy() {
        let app = openTab("Settings", arguments: ["--uitest-failure-reports", "--uitest-failure-id=" + UUID().uuidString])
        openSetting("diagnostics", "Diagnostics", in: app)
        let recording = app.switches["settings.recordDiagnostics"].firstMatch
        let sharing = app.switches["settings.shareFailureLogs"].firstMatch
        XCTAssertTrue(recording.waitForExistence(timeout: 5))
        if recording.value as? String == "0" {
            guard UITestInteraction.tapSwitch(recording, to: true, in: app) else { return }
        }
        XCTAssertEqual(recording.value as? String, "1")
        XCTAssertTrue(sharing.waitForExistence(timeout: 5))
        XCTAssertTrue(sharing.isEnabled)
        XCTAssertEqual(sharing.value as? String, "0")
        XCTAssertTrue(app.buttons["settings.markIssue"].isEnabled)
        reviewCapture(app, "99-diagnostics", "Review local recording and optional failure logs")

        // A simulated service keeps this opt-in exercise offline.
        guard UITestInteraction.tapSwitch(sharing, to: true, in: app) else { return }
        XCTAssertEqual(sharing.value as? String, "1")
        app.terminate()
        app.launch()
        selectTab("Settings", in: app)
        openSetting("diagnostics", "Diagnostics", in: app)
        XCTAssertTrue(sharing.waitForExistence(timeout: 5))
        XCTAssertEqual(sharing.value as? String, "1")
        guard UITestInteraction.tapSwitch(recording, to: false, in: app) else { return }
        XCTAssertFalse(sharing.isEnabled)
        XCTAssertEqual(sharing.value as? String, "0")
        guard UITestInteraction.tapSwitch(recording, to: true, in: app) else { return }
        XCTAssertTrue(sharing.isEnabled)
        XCTAssertEqual(sharing.value as? String, "0")
        guard UITestInteraction.tapSwitch(sharing, to: true, in: app) else { return }
        XCTAssertEqual(sharing.value as? String, "1")
        guard UITestInteraction.tapSwitch(sharing, to: false, in: app) else { return }
        XCTAssertEqual(sharing.value as? String, "0")
        backFrom("Diagnostics", in: app)
        openSetting("about", "About & Privacy", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["settings.appBuild"].firstMatch.waitForExistence(timeout: 5))
        let privacy = app.staticTexts["settings.failureSharingPrivacy"]
        guard showElement(privacy, in: app) else { return }
        XCTAssertTrue(privacy.label.contains("30 minutes of active use"))
        UITestInteraction.scrollToTop(in: app)
        reviewCapture(app, "171-about", "Check the build and privacy information")

        app.terminate()
        app.launchArguments.removeAll { $0 == "--uitest-failure-reports" }
        app.launchArguments.append("--uitest-no-failure-reports")
        app.launch()
        selectTab("Settings", in: app)
        openSetting("diagnostics", "Diagnostics", in: app)
        XCTAssertTrue(sharing.waitForExistence(timeout: 5))
        XCTAssertEqual(recording.value as? String, "1")
        XCTAssertFalse(sharing.isEnabled)
        XCTAssertEqual(sharing.value as? String, "0")
        XCTAssertTrue(app.descendants(matching: .any)["settings.failureSharingUnavailable"].firstMatch.exists)
    }

    func testFeedbackPreview() {
        let app = openTab("Settings")
        openSetting("feedback", "Beta Feedback", in: app)
        let field = app.descendants(matching: .any)["betaFeedback.observed"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        let preview = app.buttons["betaFeedback.preview"]
        guard showElement(preview, in: app) else { return }
        XCTAssertFalse(preview.isEnabled)
        UITestInteraction.scrollToTop(in: app)
        reviewCapture(app, "172-feedback-form", "Describe an issue before previewing a report")
        UITestInteraction.tap(field, in: app)
        field.typeText("The price is difficult to read on the smaller phone.")
        if app.keyboards.firstMatch.exists {
            UITestInteraction.tapToolbar(app.buttons["Done"].firstMatch, in: app)
        }
        UITestInteraction.tap(preview, in: app)
        XCTAssertTrue(app.navigationBars["Preview Feedback"].waitForExistence(timeout: 5))
        let summary = app.descendants(matching: .any)["betaFeedback.summary"].firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["betaFeedback.logPreview"].exists)
        reviewCapture(app, "173-feedback-preview", "Check a sample report without sharing or sending it")
    }

    func testFeedbackHistory() {
        let app = openTab("Settings")
        openSetting("feedbackHistory", "My Feedback", in: app)
        XCTAssertFalse(app.buttons["quickFeedback.retry"].exists)
        reviewCapture(app, "174-feedback-history", "Check feedback history on a new profile")
    }

    func testWebsiteInventoryLocations() {
        // The provider, selected locations and budget all belong to this fixture.
        let app = openTab("Settings", websiteLocationsFixture: UUID().uuidString)
        openSetting("websiteInventoryLocations", "Website Inventory Locations", in: app)
        let firstBox = app.switches["websiteLocations.include.5102"].firstMatch
        let secondBox = app.switches["websiteLocations.include.5103"].firstMatch
        for (box, identifier) in [(firstBox, "5102"), (secondBox, "5103")] {
            XCTAssertTrue(box.waitForExistence(timeout: 5))
            XCTAssertTrue(box.label.contains("Trade box") && box.label.contains(identifier))
            XCTAssertEqual(box.value as? String, "0")
        }
        guard UITestInteraction.tapSwitch(firstBox, to: true, in: app) else { return }
        XCTAssertEqual(firstBox.value as? String, "1")
        XCTAssertEqual(secondBox.value as? String, "0")
        reviewCapture(app, "185-website-locations", "Distinguish two Trade box locations by website ID")

        let batch = app.buttons["websiteLocations.folder.BATCH"]
        let pokemon = app.buttons["websiteLocations.folder.BATCH_PKMN"]
        let firstBatch = app.switches["websiteLocations.include.5105"].firstMatch
        let secondBatch = app.switches["websiteLocations.include.5106"].firstMatch
        XCTAssertFalse(firstBatch.exists)
        UITestInteraction.tap(batch, in: app)
        UITestInteraction.tap(pokemon, in: app)
        guard UITestInteraction.tapSwitch(firstBatch, to: true, in: app) else { return }
        XCTAssertEqual(firstBatch.value as? String, "1")
        XCTAssertTrue(secondBatch.waitForExistence(timeout: 5))
        XCTAssertEqual(secondBatch.value as? String, "0")
        reviewCapture(app, "186-website-folder", "Choose inventory within a nested website folder")

        let parent = app.buttons["websiteLocations.parentFolder"]
        UITestInteraction.tap(parent, in: app)
        XCTAssertTrue(pokemon.waitForExistence(timeout: 5))
        UITestInteraction.tap(parent, in: app)
        XCTAssertTrue(batch.waitForExistence(timeout: 5))
        backFrom("Website Inventory Locations", in: app)
        openSetting("websiteInventoryLocations", "Website Inventory Locations", in: app)
        let search = app.searchFields["Search locations or folders"].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("BATCH_PKMN_010")
        XCTAssertTrue(secondBatch.waitForExistence(timeout: 5))
        XCTAssertFalse(firstBatch.exists)
        XCTAssertTrue(secondBatch.label.contains("BATCH_PKMN_010"))
        reviewCapture(app, "187-website-search", "Locate one inventory by its full folder path")

        // The same fixture now rejects its first refresh. Never open sign-in.
        app.terminate()
        app.launchEnvironment["SCANNER_WEBSITE_LOCATIONS_SIGN_IN"] = "1"
        app.launch()
        selectTab("Settings", in: app)
        openSetting("websiteInventoryLocations", "Website Inventory Locations", in: app)
        let signIn = app.buttons["websiteLocations.signIn"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 5))
        XCTAssertTrue(firstBox.waitForExistence(timeout: 5))
        XCTAssertEqual(firstBox.value as? String, "1")
        reviewCapture(app, "188-website-signin", "Check saved locations when the website requests sign-in")

        UITestInteraction.tap(app.buttons["websiteLocations.refresh"], in: app)
        XCTAssertTrue(secondBox.waitForExistence(timeout: 5))
        XCTAssertEqual(secondBox.value as? String, "0")
        XCTAssertFalse(signIn.exists)
    }

    func testPrinterTransferSettings() {
        let app = openTab("Settings")
        openSetting("diagnostics", "Diagnostics", in: app)
        let reset = app.buttons["settings.printerTransfer.reset"]
        guard UITestInteraction.reveal(reset, in: app) else { return }
        for setting in ["frames", "bytes", "pacing"] {
            let stepper = app.descendants(matching: .any).matching(
                identifier: "settings.printerTransfer." + setting).firstMatch
            XCTAssertTrue(stepper.waitForExistence(timeout: 5), setting)
        }
        XCTAssertTrue(reset.isEnabled)
        reviewCapture(app, "189-printer-transfer", "Review printer transfer limits without changing them")
    }

    private func openTab(_ name: String, websiteLocationsFixture: String? = nil,
                         arguments: [String] = []) -> XCUIApplication {
        let app = reviewLaunch(["-defaultGame", "Pokémon", "-researchAccessMethod", "direct", "--review-offline-catalog"] + arguments,
                               websiteLocationsFixture: websiteLocationsFixture)
        let skip = app.buttons["betaSetup.skip"]
        XCTAssertTrue(skip.waitForExistence(timeout: 10))
        UITestInteraction.tapToolbar(skip, in: app)
        selectTab(name, in: app)
        return app
    }

    private func selectTab(_ name: String, in app: XCUIApplication) {
        let tab = app.tabBars.buttons[name]
        XCTAssertTrue(tab.waitForExistence(timeout: 8))
        UITestInteraction.tapToolbar(tab, in: app)
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 6))
    }

    private func openSetting(_ id: String, _ title: String, in app: XCUIApplication) {
        UITestInteraction.tap(app.buttons["settings." + id], in: app)
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 6), title)
    }

    private func backFrom(_ title: String, in app: XCUIApplication) {
        UITestInteraction.tapToolbar(app.navigationBars[title].buttons.element(boundBy: 0), in: app)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    }

    private func matchingScanner(_ extra: [String] = []) -> XCUIApplication {
        let app = reviewLaunch(["--uitest-scanner-recents", "--scanner-top-matches-fixture",
                                "-scannerDetailsCollapsed", "NO", "-UIPreferredContentSizeCategoryName",
                                "UICTContentSizeCategoryM"] + extra)
        XCTAssertTrue(app.navigationBars["Choose the Card"].waitForExistence(timeout: 10))
        return app
    }

    private func showChart(_ id: String, in app: XCUIApplication) -> Bool {
        let chart = app.descendants(matching: .any).matching(identifier: id).firstMatch
        return showElement(chart, in: app)
    }

    // Charts and intentionally disabled buttons only need to be visible. The
    // general tap helper also requires a hit target, which these may not have.
    private func showElement(_ element: XCUIElement, in app: XCUIApplication,
                             file: StaticString = #filePath, line: UInt = #line) -> Bool {
        for _ in 0..<12 {
            if element.exists {
                let frame = element.frame
                let area = frame.intersection(app.windows.firstMatch.frame.insetBy(dx: 0, dy: 100))
                if !area.isNull, area.width >= min(120, frame.width), area.height >= min(90, frame.height),
                   frame.width > 0, frame.height > 0 { return true }
            }
            guard UITestInteraction.scrollContent(in: app, towardTop: false) else { return false }
        }
        XCTFail("Element did not scroll into view: \(element)", file: file, line: line)
        return false
    }
}
