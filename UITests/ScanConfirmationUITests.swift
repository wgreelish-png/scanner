import XCTest

/// Follows the normal testing menu; no camera, account or network result is required.
@MainActor final class ScanConfirmationUITests: XCTestCase {
    func testFinishOpensExactListFromNewAndResumedScans() {
        continueAfterFailure = false
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        app.launchArguments = ["--uitest-persistent-navigation", "-tcgTrackingConnectionIntroduced", "YES",
                               "-autoDatabaseUpdates", "NO", "-defaultGame", "Pokémon",
                               "-scannerDetailsCollapsed", "NO"]
        app.launch()
        defer { app.terminate() }

        let listsTab = app.tabBars.buttons["Lists"], scanTab = app.tabBars.buttons["Scan"]
        let start = app.buttons["home.startNewScan"], finish = app.buttons["scanner.finishSession"]
        let resumeList = app.buttons["list.continueScanning"]
        func finishAndCheck(_ rowID: String) {
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                                   object: finish)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed)
            XCTAssertEqual(finish.label, "Finish List")
            XCTAssertEqual(app.buttons["scanner.close"].label, "Save and Close")
            tapFixedControl(finish, in: app)
            XCTAssertTrue(app.navigationBars["Review & Offer"].waitForExistence(timeout: 8))
            XCTAssertTrue(app.buttons["list.card." + rowID].waitForExistence(timeout: 5))
            XCTAssertEqual(app.staticTexts["list.quantity"].label, "1 cards")
            XCTAssertTrue(app.segmentedControls["list.section"].buttons["Cards"].isSelected)
            XCTAssertTrue(listsTab.isSelected)
            XCTAssertFalse(app.buttons["scanner.pause"].exists)
        }
        func continueFromList() {
            tapFixedControl(resumeList, in: app)
            let confirm = app.buttons["list.confirmContinueScanning"]
            tapFixedControl(confirm.waitForExistence(timeout: 2) ? confirm : app.sheets.buttons["Continue Scanning"].firstMatch, in: app)
            XCTAssertTrue(finish.waitForExistence(timeout: 5))
        }

        func startAndAdd(_ match: Int) -> String {
            tapFixedControl(start, in: app)
            XCTAssertTrue(finish.waitForExistence(timeout: 5))
            XCTAssertEqual(finish.label, "Finish List")
            XCTAssertFalse(finish.isEnabled, "A new draft needs its first confirmed card before it can finish")
            tapFixedControl(app.buttons["scanner.pause"], in: app)
            tapFixedControl(app.buttons["scanReview.add.mock:compare:\(match)"], in: app)
            let prefix = "scanner.recentCard."
            let recent = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).firstMatch
            XCTAssertTrue(recent.waitForExistence(timeout: 8))
            let id = String(recent.identifier.dropFirst(prefix.count))
            XCTAssertNotNil(UUID(uuidString: id))
            return id
        }
        let rowID = startAndAdd(1)
        finishAndCheck(rowID)

        // Continuing from the list must reuse that screen when finished.
        continueFromList()
        finishAndCheck(rowID)
        XCTAssertTrue(UITestInteraction.tapToolbar(app.navigationBars["Review & Offer"].buttons.element(boundBy: 0), in: app))
        XCTAssertTrue(app.staticTexts["savedLists.count"].waitForExistence(timeout: 5))

        // Start another active session and leave with Close, then resume it
        // from the Scan tab. The first list must not be selected again.
        tapFixedControl(scanTab, in: app)
        let secondID = startAndAdd(2)
        XCTAssertNotEqual(secondID, rowID)
        tapFixedControl(app.buttons["scanner.close"], in: app)
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        let resumeScan = app.buttons["home.continueScan"]
        XCTAssertTrue(UITestInteraction.reveal(resumeScan, in: app))
        tapFixedControl(resumeScan, in: app)
        finishAndCheck(secondID)
        XCTAssertFalse(app.buttons["list.card." + rowID].exists)
        tapFixedControl(scanTab, in: app)
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        XCTAssertFalse(resumeScan.exists)
        XCTAssertFalse(app.buttons["scanner.pause"].exists)
    }

    func testVisibleDropdownsEditBeforeConfirmationAndSavedListCanExport() async throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        // Launch-domain defaults acknowledge the optional connection step and
        // isolate the footer preference from earlier test runs.
        // Mock recognition is still selected explicitly through the normal UI.
        app.launchArguments = ["-tcgTrackingConnectionIntroduced", "YES", "-defaultGame", "Pokémon",
                               "-scannerDetailsCollapsed", "NO"]
        addUIInterruptionMonitor(withDescription: "Camera permission") { alert in
            let text = ([alert.label] + alert.staticTexts.allElementsBoundByIndex.map(\.label)).joined(separator: " ").lowercased()
            guard text.contains("camera") else { return false }
            for title in ["Allow", "OK", "Allow Access"] where alert.buttons[title].exists {
                alert.buttons[title].tap(); return true
            }
            return false
        }
        app.launch()
        defer { app.terminate() }

        let listsTab = app.tabBars.buttons["Lists"], scanTab = app.tabBars.buttons["Scan"]
        XCTAssertTrue(listsTab.waitForExistence(timeout: 10)); listsTab.tap()
        let savedCount = app.staticTexts["savedLists.count"]
        XCTAssertTrue(savedCount.waitForExistence(timeout: 5))
        let initialListCount = savedCount.label
        scanTab.tap()
        let hadActiveScan = app.buttons["home.continueScan"].exists
        let start = app.buttons["home.startNewScan"]
        XCTAssertTrue(start.waitForExistence(timeout: 10)); start.tap()
        acceptInitialCameraPermission()
        // Handle the actual first-use screen too if the launch acknowledgment
        // has not been reflected when this scanner is presented.
        let connectionReturn = app.buttons.matching(NSPredicate(format:
            "label == %@ OR label == %@", "Continue to Scanner", "Return to Scanner")).firstMatch
        if connectionReturn.waitForExistence(timeout: 3) {
            tapFixedControl(connectionReturn, in: app)
        }
        // Close is the only exit for a new, empty draft. It must leave the
        // previous session and saved lists intact.
        let pendingList = app.buttons["scanner.viewList"]
        let finish = app.buttons["scanner.finishSession"]
        assertOverlayVisible(pendingList, in: app)
        XCTAssertFalse(pendingList.isEnabled, "An uncommitted scan has no saved list to review")
        assertOverlayVisible(finish, in: app)
        XCTAssertEqual(finish.label, "Finish List")
        XCTAssertFalse(finish.isEnabled)
        tapFixedControl(app.buttons["scanner.close"], in: app)
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["home.continueScan"].exists, hadActiveScan)
        listsTab.tap()
        XCTAssertTrue(savedCount.waitForExistence(timeout: 5))
        XCTAssertEqual(savedCount.label, initialListCount, "Closing a zero-card scan must not save a list")
        scanTab.tap(); start.tap()
        // Exercise the live footer before starting Mock's six-second timer.
        let totals = app.staticTexts["scanner.totals"]
        let manualSearch = app.buttons["scanner.manualSearch"]
        let viewList = app.buttons["scanner.viewList"]
        let details = app.buttons["scanner.detailsToggle"]
        let camera = app.descendants(matching: .any)["scanner.cameraSurface"].firstMatch
        XCTAssertTrue(camera.waitForExistence(timeout: 5))
        let cameraFrame = camera.frame
        let header = app.descendants(matching: .any)["scanner.header"].firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 5))
        XCTAssertLessThan(header.frame.height, 90, "Scanner information stays in a compact top strip")
        XCTAssertTrue(app.statusBars.firstMatch.exists, "The scanner keeps the real system status bar")
        assertOverlayVisible(totals, in: app)
        assertOverlayVisible(manualSearch, in: app)
        XCTAssertTrue(waitForValue("Expanded", of: details))
        tapFixedControl(details, in: app)
        XCTAssertTrue(waitForValue("Collapsed", of: details))
        XCTAssertEqual(camera.frame, cameraFrame, "Collapsing the scanned list cannot resize the camera")
        assertOverlayVisible(totals, in: app)
        assertOverlayVisible(manualSearch, in: app)
        assertOverlayVisible(viewList, in: app)
        tapFixedControl(details, in: app)
        XCTAssertTrue(waitForValue("Expanded", of: details))
        XCTAssertEqual(camera.frame, cameraFrame)
        let options = app.buttons["scanner.options"]
        tapCameraOptions(options, in: app)
        tapMenuItem("Developer Testing", in: app)
        let mock = menuItem("Mock — sample cards", in: app)
        if !mock.waitForExistence(timeout: 2) { tapMenuItem("Scanner source", in: app) }
        tapMenuItem("Mock — sample cards", in: app)

        let confirmation = app.navigationBars["Choose the Card"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 10))
        let fallback = app.buttons["scanReview.manualSearch"]
        assertOverlayVisible(fallback, in: app)
        tapFixedControl(fallback, in: app)
        let search = app.navigationBars["Search & Add"]
        XCTAssertTrue(search.waitForExistence(timeout: 5), "A missing candidate can be searched without saving a wrong match")
        let query = app.textFields["catalog.query"]
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "Scanner manual search focuses the keyboard immediately")
        query.typeText("scanner search draft")
        _ = UITestInteraction.tap(app.buttons["catalog.keyboardDone"], in: app)
        let keyboardDismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.keyboards.firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [keyboardDismissed], timeout: 5), .completed)
        XCTAssertEqual(query.value as? String, "scanner search draft", "Keyboard Done keeps the search text")
        _ = UITestInteraction.tapToolbar(search.buttons["Done"], in: app)
        XCTAssertTrue(confirmation.waitForExistence(timeout: 10), "Closing catalog search returns to scanning new matches")
        let firstAdd = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "scanReview.add.")).firstMatch
        XCTAssertTrue(firstAdd.waitForExistence(timeout: 5))
        let firstProduct = String(firstAdd.identifier.dropFirst("scanReview.add.".count))
        let condition = app.buttons["scanReview.condition"]
        let printing = app.buttons["scanReview.printing." + firstProduct]
        XCTAssertTrue(condition.waitForExistence(timeout: 5)); XCTAssertTrue(condition.isHittable)
        XCTAssertTrue(printing.waitForExistence(timeout: 5)); XCTAssertTrue(printing.isHittable)
        XCTAssertEqual(condition.value as? String, "Near Mint")
        XCTAssertEqual(printing.value as? String, "Normal")

        tapFixedControl(condition, in: app); tapMenuItem("Lightly Played", in: app)
        XCTAssertTrue(waitForValue("Lightly Played", of: condition))
        XCTAssertTrue(confirmation.exists, "Changing condition must not confirm the card")
        printing.tap(); tapMenuItem("Holofoil", in: app)
        XCTAssertTrue(waitForValue("Holofoil", of: printing))
        XCTAssertTrue(waitForValue("Lightly Played", of: condition))
        XCTAssertTrue(confirmation.exists, "Changing printing must not confirm the card")
        XCTAssertFalse(app.buttons["scanner.addAnotherCopy"].exists)

        let add = app.buttons["scanReview.add." + firstProduct]
        XCTAssertTrue(add.waitForExistence(timeout: 5)); add.tap()
        let recent = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "scanner.recentCard.")).firstMatch
        XCTAssertTrue(recent.waitForExistence(timeout: 10), "Explicit confirmation returns to the newest scanned card")
        XCTAssertTrue(recent.label.contains("Holofoil")); XCTAssertTrue(recent.label.contains("Lightly Played"))
        XCTAssertTrue(app.staticTexts["scanner.totals"].label.hasPrefix("1 card •"), "The discarded candidate was never added")
        XCTAssertTrue(app.buttons["scanner.undoLastAdd"].exists)
        XCTAssertTrue(app.buttons["scanner.addAnotherCopy"].exists)
        XCTAssertFalse(app.buttons["scanner.scanNext"].exists, "The next card must not require a Next button")
        // Mock intentionally emits another sample every six seconds. Stop that
        // timer by relaunching before the separate saved-inventory export check;
        // a fresh sample sheet must not race navigation to the already saved list.
        // Reopening also verifies confirmation persisted this physical row.
        app.terminate(); app.launch()
        let open = app.tabBars.buttons["Lists"]
        XCTAssertTrue(open.waitForExistence(timeout: 10)); open.tap()
        let saved = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "1 cards • ")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 5), "The confirmed one-card inventory must survive relaunch")
        saved.tap()
        XCTAssertTrue(app.navigationBars["Review & Offer"].waitForExistence(timeout: 5))
        let exportOptions = app.buttons["list.options"]
        _ = UITestInteraction.tapToolbar(exportOptions, in: app)
        let export = app.buttons["list.exportCSV"], share = app.buttons["list.shareCSV"]
        XCTAssertTrue(export.waitForExistence(timeout: 5)); XCTAssertTrue(export.isHittable); XCTAssertTrue(export.isEnabled)
        XCTAssertTrue(share.waitForExistence(timeout: 5)); XCTAssertTrue(share.isHittable); XCTAssertTrue(share.isEnabled)
    }

    func testTopVisualMatchesShowBothVariantsAndConfirmSecond() {
        continueAfterFailure = false
        let app = launchRecentCardsFixture(compareMatches: true)
        defer { app.terminate() }

        let first = app.buttons["scanReview.add.mock:compare:1"]
        let second = app.buttons["scanReview.add.mock:compare:2"]
        for (match, rank, set, number) in [(first, "Closest match", "Alpha Set", "101/200"),
                                         (second, "Second match", "Beta Set", "201/250")] {
            XCTAssertTrue(match.waitForExistence(timeout: 5))
            XCTAssertTrue(match.isHittable)
            for detail in [rank, set, number, "Normal"] { XCTAssertTrue(match.label.contains(detail), match.label) }
        }
        XCTAssertLessThan(first.frame.midX, second.frame.midX)

        let condition = app.buttons["scanReview.condition"]
        tapFixedControl(condition, in: app); tapMenuItem("Lightly Played", in: app)
        let firstPrinting = app.buttons["scanReview.printing.mock:compare:1"]
        let secondPrinting = app.buttons["scanReview.printing.mock:compare:2"]
        tapFixedControl(firstPrinting, in: app); tapMenuItem("Holofoil", in: app)
        tapFixedControl(secondPrinting, in: app); tapMenuItem("Reverse Holofoil", in: app)
        XCTAssertTrue(waitForValue("Holofoil", of: firstPrinting))
        XCTAssertTrue(waitForValue("Reverse Holofoil", of: secondPrinting))
        XCTAssertTrue(waitForValue("Lightly Played", of: condition))

        let other = app.buttons["scanReview.add.mock:compare:3"]
        XCTAssertTrue(UITestInteraction.reveal(other, in: app))
        XCTAssertTrue(other.label.contains("Gamma Set"))
        XCTAssertTrue(UITestInteraction.reveal(second, in: app, towardTopWhenMissing: true))
        tapFixedControl(second, in: app)

        let recent = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "scanner.recentCard.")).firstMatch
        XCTAssertTrue(recent.waitForExistence(timeout: 8))
        for detail in ["Beta Set", "201/250", "Reverse Holofoil", "Lightly Played", "$7.00"] {
            XCTAssertTrue(recent.label.contains(detail), recent.label)
        }
        XCTAssertTrue(app.staticTexts["scanner.totals"].label.hasPrefix("1 card •"), "Only the selected match is saved")
    }

    func testWhiteFlarePatternSelectionSavesTheChosenProduct() {
        continueAfterFailure = false
        let app = launchRecentCardsFixture(whiteFlare: true)
        defer { app.terminate() }

        let picker = app.segmentedControls["scanReview.patternVersion"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        XCTAssertTrue(picker.buttons["Regular"].isSelected)
        XCTAssertTrue(picker.buttons["Master Ball"].exists)
        XCTAssertTrue(app.buttons["scanReview.add.p:642164"].exists)
        UITestInteraction.tap(picker.buttons["Poké Ball"], in: app)

        let chosen = app.buttons["scanReview.add.p:642406"]
        XCTAssertTrue(chosen.waitForExistence(timeout: 5))
        XCTAssertTrue(picker.buttons["Poké Ball"].isSelected)
        XCTAssertTrue(chosen.label.contains("Mienfoo (Poke Ball Pattern)"), chosen.label)
        UITestInteraction.tap(chosen, in: app)

        let recent = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "scanner.recentCard.")).firstMatch
        XCTAssertTrue(recent.waitForExistence(timeout: 8))
        for detail in ["Mienfoo (Poke Ball Pattern)", "SV: White Flare", "052/086", "Holofoil"] {
            XCTAssertTrue(recent.label.contains(detail), recent.label)
        }
        XCTAssertTrue(app.staticTexts["scanner.totals"].label.hasPrefix("1 card •"))
    }

    func testPreferredScanConditionSurvivesOneCardOverrideAndSavesBothGrades() {
        continueAfterFailure = false
        let app = launchRecentCardsFixture(preferredConditionFlow: true)
        defer { app.terminate() }

        let details = app.buttons["scanner.detailsToggle"]
        XCTAssertTrue(waitForValue("Collapsed", of: details))
        let preferred = app.buttons["scanner.preferredCondition"]
        XCTAssertTrue(waitForValue("Near Mint", of: preferred))
        tapFixedControl(preferred, in: app)
        tapMenuItem("Lightly Played", in: app)
        XCTAssertTrue(waitForValue("Lightly Played", of: preferred))

        let pause = app.buttons["scanner.pause"]
        let reviewed = app.buttons["scanReview.condition"]
        tapFixedControl(pause, in: app)
        XCTAssertTrue(app.navigationBars["Choose the Card"].waitForExistence(timeout: 5))
        XCTAssertTrue(waitForValue("Lightly Played", of: reviewed))
        tapFixedControl(reviewed, in: app)
        tapMenuItem("Moderately Played", in: app)
        XCTAssertTrue(waitForValue("Moderately Played", of: reviewed))
        tapFixedControl(app.buttons["scanReview.add.mock:compare:2"], in: app)

        // Resume the deterministic fixture for the next camera result only
        // after the previous review has saved and released the scanner.
        XCTAssertTrue(waitForValue("Lightly Played", of: preferred))
        tapFixedControl(pause, in: app)
        let paused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Resume camera"), object: pause)
        XCTAssertEqual(XCTWaiter.wait(for: [paused], timeout: 5), .completed)
        tapFixedControl(pause, in: app)
        XCTAssertTrue(app.navigationBars["Choose the Card"].waitForExistence(timeout: 5))
        XCTAssertTrue(waitForValue("Lightly Played", of: reviewed))
        tapFixedControl(app.buttons["scanReview.add.mock:compare:1"], in: app)

        tapFixedControl(app.buttons["scanner.viewList"], in: app)
        XCTAssertTrue(app.navigationBars["Review & Offer"].waitForExistence(timeout: 5))
        let quantity = app.staticTexts["list.quantity"]
        XCTAssertTrue(quantity.waitForExistence(timeout: 5))
        XCTAssertEqual(quantity.label, "2 cards")
        let cards = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "list.card."))
        for (set, grade) in [("Beta Set", "Moderately Played"), ("Alpha Set", "Lightly Played")] {
            let row = cards.matching(NSPredicate(format: "label CONTAINS %@", set)).firstMatch
            XCTAssertTrue(UITestInteraction.reveal(row, in: app))
            let recorded = ([row.label] + row.staticTexts.allElementsBoundByIndex.map(\.label)).joined(separator: " ")
            XCTAssertTrue(recorded.contains(grade), "\(set) must store \(grade), received \(recorded)")
        }
    }

    func testMixedScanDestinationsSurviveRelaunchAndAddToTheirInventories() {
        continueAfterFailure = false
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        app.launchArguments = ["--uitest-scanner-recents", "--scanner-destination-fixture-id=" + UUID().uuidString,
                               "-scannerDetailsCollapsed", "YES", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryM"]
        app.launch()
        defer { app.terminate() }
        let destination = app.buttons["scanner.inventoryLocation"]
        func choose(_ title: String) {
            tapFixedControl(destination, in: app)
            tapMenuItem(title, in: app)
            XCTAssertTrue(waitForValue(title, of: destination))
        }
        func displayed(_ element: XCUIElement) -> String {
            ([element.label, element.value as? String ?? ""] + element.staticTexts.allElementsBoundByIndex.map(\.label)).joined(separator: " ")
        }
        func scan(_ number: Int, into location: String) {
            let pause = app.buttons["scanner.pause"]
            XCTAssertTrue(pause.waitForExistence(timeout: 5))
            if pause.label != "Resume camera" {
                tapFixedControl(pause, in: app)
                let paused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Resume camera"), object: pause)
                XCTAssertEqual(XCTWaiter.wait(for: [paused], timeout: 5), .completed)
            }
            tapFixedControl(pause, in: app)
            XCTAssertTrue(app.navigationBars["Choose the Card"].waitForExistence(timeout: 5))
            let reviewLocation = app.descendants(matching: .any).matching(identifier: "scanReview.inventoryLocation").firstMatch
            XCTAssertTrue(reviewLocation.waitForExistence(timeout: 5))
            XCTAssertTrue(displayed(reviewLocation).contains(location))
            let add = app.buttons["scanReview.add.mock:compare:" + String(number)]
            XCTAssertTrue(UITestInteraction.tap(add, in: app))
            let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                                   object: app.navigationBars["Choose the Card"])
            XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 8), .completed)
            XCTAssertTrue(waitForValue(location, of: destination))
        }
        XCTAssertTrue(waitForValue("Unassigned", of: destination))
        choose("Toploaders")
        scan(1, into: "Toploaders")
        scan(2, into: "Toploaders")
        choose("Binder")
        app.terminate()
        app.launch()
        XCTAssertTrue(waitForValue("Binder", of: destination))
        scan(3, into: "Binder")
        tapFixedControl(app.buttons["scanner.viewList"], in: app)
        let count = app.staticTexts["list.quantity"]
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        XCTAssertEqual(count.label, "3 cards")

        // Reopen the saved SwiftData list using this run's empty Show ledger.
        app.terminate()
        app.launchArguments.append("--scanner-destinations-open-list")
        app.launch()
        XCTAssertTrue(count.waitForExistence(timeout: 10))
        XCTAssertEqual(count.label, "3 cards")
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "list.card."))
        for (set, place) in [("Alpha Set", "Toploaders"), ("Beta Set", "Toploaders"), ("Gamma Set", "Binder")] {
            let row = rows.matching(NSPredicate(format: "label CONTAINS %@", set)).firstMatch
            XCTAssertTrue(UITestInteraction.reveal(row, in: app))
            XCTAssertTrue(displayed(row).contains(place), "Expected \(set) in \(place). Received \(displayed(row))")
        }
        XCTAssertTrue(UITestInteraction.tap(app.buttons["list.addOwnedInventory"], in: app))
        for (location, quantity) in [("topLoaders", "2"), ("binder", "1")] {
            let subtotal = app.descendants(matching: .any).matching(identifier: "list.addDestination." + location).firstMatch
            XCTAssertTrue(subtotal.waitForExistence(timeout: 5))
            XCTAssertTrue(displayed(subtotal).contains(quantity))
        }
        XCTAssertFalse(app.descendants(matching: .any)["list.ownedInventoryLocation"].exists)
        XCTAssertTrue(UITestInteraction.tap(app.buttons["list.confirmAddOwnedInventory"], in: app))
        let added = app.staticTexts["list.inventoryAdded"]
        XCTAssertTrue(added.waitForExistence(timeout: 5))
        XCTAssertTrue(added.label.contains("3 cards added"))
        XCTAssertTrue(UITestInteraction.tap(app.buttons["list.recordTransaction"], in: app))
        let binderChoice = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@",
                                                            "list.viewInventory.binder", "Binder · 1")).firstMatch
        XCTAssertTrue(UITestInteraction.tap(binderChoice, in: app))
        let scope = app.buttons["showInventory.chooseLocation"]
        let quantity = app.staticTexts["showInventory.quantity"]
        XCTAssertTrue(waitForValue("Binder", of: scope))
        XCTAssertTrue(quantity.waitForExistence(timeout: 5))
        XCTAssertTrue(quantity.label.hasPrefix("1 "))
        XCTAssertTrue(UITestInteraction.selectInventoryScope("topLoaders", in: app))
        XCTAssertTrue(waitForValue("Toploaders", of: scope))
        XCTAssertTrue(quantity.label.hasPrefix("2 "))
    }

    func testScannerSelectsAndRemembersArbitraryWebsiteDestination() {
        continueAfterFailure = false
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        app.launchArguments = ["--uitest-scanner-recents", "--scanner-destination-fixture-id=" + UUID().uuidString,
                               "--scanner-arbitrary-destination", "-scannerDetailsCollapsed", "YES",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryM"]
        app.launch(); defer { app.terminate() }
        let location = app.buttons["scanner.inventoryLocation"]
        tapFixedControl(location, in: app)
        for name in ["Cabinet", "Trading Table", "Display Wall"] {
            XCTAssertTrue(menuItem(name, in: app).waitForExistence(timeout: 5))
        }
        tapMenuItem("Display Wall", in: app)
        XCTAssertTrue(waitForValue("Display Wall", of: location))

        app.terminate(); app.launch()
        XCTAssertTrue(waitForValue("Display Wall", of: location))
        tapFixedControl(app.buttons["scanner.pause"], in: app)
        XCTAssertTrue(app.navigationBars["Choose the Card"].waitForExistence(timeout: 5))
        let selected = app.descendants(matching: .any)["scanReview.inventoryLocation"].firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 5))
        let labels = ([selected.label, selected.value as? String ?? ""] + selected.staticTexts.allElementsBoundByIndex.map(\.label))
        XCTAssertTrue(labels.joined(separator: " ").contains("Display Wall"))
        XCTAssertTrue(UITestInteraction.tap(app.buttons["scanReview.add.mock:compare:1"], in: app))
        let total = app.staticTexts["scanner.totals"]
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label CONTAINS %@", "1 card •"), object: total)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 5), .completed)
    }

    func testRecentCardsShowNewestFirstAndOpenTheExistingCardEditor() {
        continueAfterFailure = false
        let app = launchRecentCardsFixture()
        defer { app.terminate() }
        let newestID = "scanner.recentCard.20000000-0000-0000-0000-000000000003"
        let middleID = "scanner.recentCard.20000000-0000-0000-0000-000000000002"
        let newest = app.buttons[newestID], middle = app.buttons[middleID]
        XCTAssertTrue(newest.waitForExistence(timeout: 5))
        XCTAssertTrue(middle.waitForExistence(timeout: 5))
        let recent = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "scanner.recentCard."))
        XCTAssertEqual(recent.firstMatch.identifier, newestID)
        XCTAssertLessThan(newest.frame.minY, middle.frame.minY)
        assertFixedScanActions(in: app)
        tapFixedControl(newest, in: app)
        XCTAssertTrue(app.navigationBars["Card Details"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["cardEditor.name"].label, "Synthetic scan 3")
        let quantity = app.steppers["cardEditor.quantity"]
        _ = UITestInteraction.tap(quantity.buttons["cardEditor.quantity-Increment"], in: app,
                                  identifier: "cardEditor.quantity-Increment")
        _ = UITestInteraction.tapToolbar(app.buttons["cardEditor.save"], in: app)
        XCTAssertTrue(newest.waitForExistence(timeout: 5))
        XCTAssertTrue(newest.label.contains("Qty 2"), "Quick edits update the same scanned row")
        XCTAssertEqual(recent.firstMatch.identifier, newestID, "Editing a quantity does not reorder scan history")
        XCTAssertTrue(app.staticTexts["scanner.totals"].label.contains("4 cards"))
        XCTAssertTrue(app.staticTexts["scanner.mode"].label.contains("Paused"), "Closing an editor respects a paused camera")
        assertFixedScanActions(in: app)
        tapFixedControl(middle, in: app)
        XCTAssertTrue(app.navigationBars["Card Details"].waitForExistence(timeout: 5), "Another recent card remains editable after a warm return")
        XCTAssertEqual(app.staticTexts["cardEditor.name"].label, "Synthetic scan 2")
        _ = UITestInteraction.tapToolbar(app.buttons["cardEditor.cancel"], in: app)
        assertFixedScanActions(in: app)
    }

    func testSwipeDeletesOneScannedCopyFromThePreviewAndSavedList() {
        continueAfterFailure = false
        let app = launchRecentCardsFixture(duplicateCopy: true)
        defer { app.terminate() }
        let survivorID = "20000000-0000-0000-0000-000000000001"
        let deletingID = "20000000-0000-0000-0000-000000000002"
        let deleting = app.buttons["scanner.recentCard." + deletingID]
        let totals = app.staticTexts["scanner.totals"]
        XCTAssertTrue(totals.waitForExistence(timeout: 5))
        XCTAssertTrue(totals.label.contains("3 cards"))
        XCTAssertTrue(deleting.waitForExistence(timeout: 5))
        XCTAssertTrue(deleting.label.contains("Synthetic scan 1"))
        XCTAssertTrue(deleting.isHittable)
        deleting.swipeLeft()
        let remove = app.buttons["scanner.deleteRecentCard." + deletingID]
        tapFixedControl(remove, in: app)

        let updated = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "2 cards"), object: totals)
        XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 5), .completed)
        XCTAssertFalse(deleting.exists)
        let survivor = app.buttons["scanner.recentCard." + survivorID]
        XCTAssertTrue(survivor.waitForExistence(timeout: 5))
        XCTAssertTrue(survivor.label.contains("Synthetic scan 1"))
        XCTAssertTrue(app.staticTexts["scanner.mode"].label.contains("Paused"))
        assertFixedScanActions(in: app)

        tapFixedControl(app.buttons["scanner.viewList"], in: app)
        XCTAssertTrue(app.navigationBars["Review & Offer"].waitForExistence(timeout: 5))
        let savedCount = app.staticTexts["list.quantity"]
        XCTAssertTrue(savedCount.waitForExistence(timeout: 5))
        XCTAssertEqual(savedCount.label, "2 cards")
        XCTAssertTrue(app.buttons["list.card." + survivorID].exists)
        XCTAssertFalse(app.buttons["list.card." + deletingID].exists)
    }

    func testListQuantityEditsKeepDuplicateRowsIndependentAndCancelDraft() {
        continueAfterFailure = false
        let app = launchRecentCardsFixture(duplicateCopy: true)
        defer { app.terminate() }

        let viewList = app.buttons["scanner.viewList"]
        tapFixedControl(viewList, in: app)
        let list = app.navigationBars["Review & Offer"]
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        let total = app.staticTexts["list.quantity"]
        XCTAssertEqual(total.label, "3 cards")
        XCTAssertTrue(app.staticTexts["$50.00 market"].exists)

        let first = "20000000-0000-0000-0000-000000000001"
        let second = "20000000-0000-0000-0000-000000000002"
        let firstQuantity = app.buttons["list.cardQuantity." + first]
        let secondQuantity = app.buttons["list.cardQuantity." + second]
        for id in [first, second] {
            let card = app.buttons["list.card." + id]
            XCTAssertTrue(UITestInteraction.reveal(card, in: app))
            XCTAssertTrue(card.label.contains("Synthetic scan 1"), "The fixture rows must be the same card")
        }
        XCTAssertTrue(waitForValue("1", of: firstQuantity))
        XCTAssertTrue(waitForValue("1", of: secondQuantity))

        XCTAssertTrue(UITestInteraction.tap(secondQuantity, in: app))
        let edit = app.navigationBars["Edit Quantity"]
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        let input = app.textFields["list.quantityInput"]
        XCTAssertTrue(waitForValue("1", of: input))
        XCTAssertTrue(UITestInteraction.tap(app.buttons["list.quantityIncrease"], in: app))
        XCTAssertTrue(waitForValue("2", of: input))
        XCTAssertTrue(UITestInteraction.tap(app.buttons["list.quantityDecrease"], in: app))
        XCTAssertTrue(waitForValue("1", of: input))

        XCTAssertTrue(UITestInteraction.tap(input, in: app))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        let save = app.buttons["list.quantitySave"]
        input.typeText(XCUIKeyboardKey.delete.rawValue + "3")
        XCTAssertTrue(waitForValue("3", of: input))
        XCTAssertTrue(save.isEnabled)
        input.typeText(XCUIKeyboardKey.delete.rawValue + "0")
        XCTAssertTrue(waitForValue("0", of: input))
        XCTAssertFalse(save.isEnabled, "Zero cannot be saved as a row quantity")
        input.typeText(XCUIKeyboardKey.delete.rawValue + "3")
        XCTAssertTrue(waitForValue("3", of: input))
        XCTAssertTrue(UITestInteraction.tapToolbar(save, in: app))
        XCTAssertTrue(waitForValue("3", of: secondQuantity))
        XCTAssertTrue(waitForValue("1", of: firstQuantity))
        XCTAssertEqual(total.label, "5 cards")
        XCTAssertTrue(app.staticTexts["$70.00 market"].exists)

        XCTAssertTrue(UITestInteraction.tap(firstQuantity, in: app))
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        XCTAssertTrue(waitForValue("1", of: input))
        XCTAssertTrue(UITestInteraction.tap(app.buttons["list.quantityIncrease"], in: app))
        XCTAssertTrue(waitForValue("2", of: input))
        XCTAssertTrue(UITestInteraction.tap(app.buttons["list.quantityCancel"], in: app))
        let canceled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: edit)
        XCTAssertEqual(XCTWaiter.wait(for: [canceled], timeout: 5), .completed)
        XCTAssertTrue(waitForValue("1", of: firstQuantity))
        XCTAssertTrue(waitForValue("3", of: secondQuantity))

        XCTAssertTrue(UITestInteraction.tapToolbar(list.buttons.element(boundBy: 0), in: app))
        let scannerTotal = app.staticTexts["scanner.totals"]
        XCTAssertTrue(scannerTotal.waitForExistence(timeout: 5))
        XCTAssertTrue(scannerTotal.label.contains("5 cards"))
        tapFixedControl(viewList, in: app)
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        XCTAssertTrue(waitForValue("1", of: firstQuantity))
        XCTAssertTrue(waitForValue("3", of: secondQuantity))
        XCTAssertEqual(total.label, "5 cards")
        XCTAssertTrue(app.staticTexts["$70.00 market"].exists)
    }

    func testRecentCardDrawerKeepsActionsOnScreenAtAccessibilityTextSize() {
        continueAfterFailure = false
        let app = launchRecentCardsFixture(largeText: true)
        defer { app.terminate() }
        let details = app.buttons["scanner.detailsToggle"]
        XCTAssertTrue(waitForValue("Expanded", of: details))
        assertFixedScanActions(in: app)
        tapFixedControl(details, in: app)
        XCTAssertTrue(waitForValue("Collapsed", of: details))
        assertFixedScanActions(in: app)
        tapFixedControl(details, in: app)
        XCTAssertTrue(waitForValue("Expanded", of: details))
        assertFixedScanActions(in: app)
    }

    private func launchRecentCardsFixture(largeText: Bool = false, duplicateCopy: Bool = false,
                                          compareMatches: Bool = false, preferredConditionFlow: Bool = false,
                                          whiteFlare: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        // A launch-argument default stays in force while the fixture is running.
        app.launchArguments = ["--uitest-scanner-recents", "-scannerDetailsCollapsed", preferredConditionFlow ? "YES" : "NO"]
        if duplicateCopy { app.launchArguments.append("--scanner-recents-duplicate-copy") }
        let startsInReview = compareMatches || whiteFlare
        if startsInReview || preferredConditionFlow {
            app.launchArguments += ["--scanner-top-matches-fixture", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryM"]
        }
        if whiteFlare { app.launchArguments.append("--scanner-white-flare-fixture") }
        if preferredConditionFlow { app.launchArguments.append("--scanner-preferred-condition-fixture") }
        if largeText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()
        if startsInReview {
            XCTAssertTrue(app.navigationBars["Choose the Card"].waitForExistence(timeout: 10))
        } else {
            XCTAssertTrue(app.buttons["scanner.detailsToggle"].waitForExistence(timeout: 10))
        }
        return app
    }

    private func assertFixedScanActions(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        for identifier in ["scanner.manualSearch", "scanner.viewList", "scanner.finishSession", "scanner.options"] {
            assertOverlayVisible(app.buttons[identifier], in: app, file: file, line: line)
        }
    }

    private func assertOverlayVisible(_ element: XCUIElement, in app: XCUIApplication,
                                      file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), file: file, line: line)
        // Live WebKit video can report false AX hit-testing for native overlays.
        // Check actual bounds, as the fixed overlay interaction helpers do.
        let bounds = element.frame
        XCTAssertTrue(bounds.width > 0 && bounds.height > 0 && app.windows.firstMatch.frame.contains(bounds),
                      "Scanner control must remain on screen: \(element.identifier)", file: file, line: line)
    }

    private func menuItem(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: title).firstMatch
    }
    private func tapMenuItem(_ title: String, in app: XCUIApplication) {
        let item = menuItem(title, in: app)
        XCTAssertTrue(item.waitForExistence(timeout: 5), "Missing menu item: \(title)")
        item.tap()
    }
    private func acceptInitialCameraPermission() {
        // A fresh simulator asks asynchronously after loading the local camera
        // page. Wait on SpringBoard before taking app/WebKit AX snapshots; those
        // snapshots can finish only after consent and otherwise miss its arrival.
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        guard alert.waitForExistence(timeout: 45) else { return } // Already authorized is valid too.
        let text = ([alert.label] + alert.staticTexts.allElementsBoundByIndex.map(\.label)).joined(separator: " ").lowercased()
        guard text.contains("camera") else { return }
        let allow = alert.buttons["Allow"]
        XCTAssertTrue(allow.waitForExistence(timeout: 5), "Camera consent has no Allow button: " + alert.debugDescription)
        allow.tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: alert)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 5), .completed, "Camera consent must close before testing scanner controls")
    }
    private func tapCameraOptions(_ element: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(element.waitForExistence(timeout: 10))
        // A cold database load can finish after the initial permission wait.
        // Handle the actual camera prompt at the point of interaction as well.
        dismissCameraPermission(in: app)
        XCTAssertEqual(app.state, .runningForeground)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let noSystemAlert = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: springboard.alerts.firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [noSystemAlert], timeout: 5), .completed,
                       "System consent must close before opening Options. " + failureContext(in: app))
        XCTAssertFalse(app.alerts.firstMatch.exists, "An app alert must not cover Options. " + failureContext(in: app))
        XCTAssertTrue(element.isEnabled)
        let bounds = element.frame, window = app.windows.firstMatch.frame
        let onScreen = bounds.width >= 44 && bounds.height >= 44 && window.contains(bounds)
        XCTAssertTrue(onScreen, "Camera Options must be entirely on screen: \(bounds), window: \(window)")
        guard onScreen else { return }
        // WebKit's active video yields unreliable AX hit-testing for this fixed
        // overlay. Tap its verified screen position; the following Developer
        // Testing assertion requires the actual menu to open before proceeding.
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }
    private func tapFixedControl(_ element: XCUIElement, in app: XCUIApplication) {
        let exists = element.waitForExistence(timeout: 10)
        XCTAssertTrue(exists, "Fixed control is missing: \(element.identifier). " + failureContext(in: app))
        guard exists else { return }
        // The first live camera can present native consent after its overlay
        // already exists. Waiting alone never triggers an interruption monitor.
        // Check both owners of the real permission alert while it arrives.
        var hittable = false
        for _ in 0..<5 {
            dismissCameraPermission(in: app)
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND hittable == true"), object: element)
            if XCTWaiter.wait(for: [ready], timeout: 2) == .completed { hittable = true; break }
        }
        XCTAssertTrue(hittable, "Fixed control did not become hittable: \(element.identifier). " + failureContext(in: app))
        guard hittable else { return }
        // XCTest's element.tap() attempts AXScrollToVisible even for a fixed
        // camera overlay. Its validated center is already on screen.
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }
    private func dismissCameraPermission(in app: XCUIApplication) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for owner in [springboard, app] {
            for alert in owner.alerts.allElementsBoundByIndex where alert.exists {
                let text = ([alert.label] + alert.staticTexts.allElementsBoundByIndex.map(\.label)).joined(separator: " ").lowercased()
                guard text.contains("camera") else { continue }
                // Interruption monitors run only on an attempted app interaction.
                // Consent correctly makes the underlying Options non-hittable;
                // waiting for it cannot invoke the monitor. The known modal
                // intercepts this interaction before the ordinary camera UI.
                app.tap()
                guard alert.exists else { return }
                for title in ["Allow", "OK", "Allow Access"] {
                    let button = alert.buttons[title]
                    // SpringBoard can report a permission button as non-hittable
                    // even while its actual modal is visible. Use its normal tap;
                    // app controls still require the visibility assertion above.
                    guard button.exists else { continue }
                    button.tap()
                    return
                }
            }
        }
    }
    private func failureContext(in app: XCUIApplication) -> String {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alerts = springboard.alerts.allElementsBoundByIndex.filter(\.exists).map { alert in
            ([alert.label] + alert.staticTexts.allElementsBoundByIndex.map(\.label)
                + alert.buttons.allElementsBoundByIndex.map { "button=" + $0.label }).joined(separator: " ")
        }.joined(separator: " | ")
        let tree = app.debugDescription.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let system = alerts.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return "SpringBoard alerts: " + String(system.prefix(800)) + ". App UI: " + String(tree.prefix(2000))
    }
    private func waitForValue(_ expected: String, of element: XCUIElement) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: 5) == .completed
    }
}
