import XCTest

@MainActor final class ReviewWorkflowUITests: XCTestCase {
    func testStandaloneSetupAndScanHome() {
        let app = reviewLaunch(["-defaultGame", "Pokémon", "-scannerCaptureMode", "photo", "--uitest-price-tag-name"])
        XCTAssertTrue(app.buttons["betaSetup.standalone"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["betaSetup.connect"].exists)
        XCTAssertTrue(app.images["betaSetup.badge"].exists)
        XCTAssertTrue(app.buttons["betaSetup.standalone"].label.contains("Use this iPhone"))
        reviewCapture(app, "01-setup", "Choose how to use the app")

        UITestInteraction.tap(app.buttons["betaSetup.standalone"], in: app)
        XCTAssertTrue(app.staticTexts["Set up your scanner"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["betaSetup.downloads"].exists)
        XCTAssertFalse(app.buttons["betaSetup.signIn"].exists)
        XCTAssertTrue(app.staticTexts["betaSetup.offline"].label.contains("Pokémon"))
        reviewCapture(app, "02-setup-scanner", "Set up the scanner without a website account")

        UITestInteraction.tap(app.buttons["betaSetup.next"], in: app)
        XCTAssertTrue(app.staticTexts["Ready to scan"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["betaSetup.localInventories"].firstMatch.exists)
        let starting = app.descendants(matching: .any)["betaSetup.localInventories"].firstMatch
        XCTAssertTrue(starting.label.contains("Unassigned") || (starting.value as? String) == "Unassigned"
                      || app.staticTexts["Unassigned"].exists)
        reviewCapture(app, "03-setup-ready", "Review local inventories")

        UITestInteraction.tap(app.buttons["betaSetup.finish"], in: app)
        let name = app.textFields["priceTagName.field"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["priceTagName.save"].exists)
        XCTAssertFalse(app.buttons["priceTagName.save"].isEnabled)
        reviewCapture(app, "04-setup-seller", "Choose the seller name for printed price tags")
        UITestInteraction.tap(name, in: app)
        name.typeText("Will")
        XCTAssertTrue(app.buttons["priceTagName.save"].isEnabled)
        UITestInteraction.tap(app.buttons["priceTagName.save"], in: app)
        XCTAssertTrue(app.buttons["home.scanInventory"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.tabBars.buttons["Scan"].isSelected)
        XCTAssertTrue(app.buttons["home.startNewScan"].exists)
        XCTAssertEqual(app.buttons["home.scanInventoryLocation"].value as? String, "Unassigned")
        XCTAssertTrue(app.buttons["home.scanInventory"].label.contains("Unassigned"))
        XCTAssertFalse(app.buttons["home.startNewScan"].label.contains("Unassigned"))
        XCTAssertLessThan(app.buttons["home.scanInventory"].frame.midY, app.buttons["home.startNewScan"].frame.midY)
        reviewCapture(app, "10-scan-home", "Scan into a list or inventory")
    }

    func testPhotoMatchAndReturnToCamera() throws {
        let app = launchPhotoScanner(singlePhotoReplay: try singlePhotoFixture())
        let preview = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Single card preview")).firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["scanner.camera.rear"].isSelected)
        XCTAssertFalse(app.buttons["scanner.camera.front"].isSelected)
        XCTAssertEqual(app.buttons["scanner.finishSession"].label, "Finish List")
        let shutter = app.buttons["photoScan.capture"]
        let shutterPosition = shutter.frame
        let initialDock = app.buttons["scanner.detailsToggle"].frame.minY
        XCTAssertEqual(shutterPosition.midX, app.windows.firstMatch.frame.midX, accuracy: 2)
        func assertUnobstructedCard() {
            // Inspect the actual replay image on every device in the report,
            // especially the short screen where the controls take more space.
            let frame = preview.frame
            let window = app.windows.firstMatch.frame
            let lens = app.buttons["scanner.camera.rear"].frame
            let dock = app.buttons["scanner.detailsToggle"].frame
            XCTAssertTrue(window.contains(frame))
            XCTAssertGreaterThan(frame.height, window.height * 0.30)
            XCTAssertGreaterThan(frame.width, window.width * 0.40)
            XCTAssertGreaterThanOrEqual(frame.minY, lens.maxY + 8)
            XCTAssertLessThanOrEqual(frame.maxY, dock.minY - 8)
        }
        assertUnobstructedCard()
        XCTAssertEqual(app.staticTexts["photoScan.framingHint"].label, "Keep all four corners visible")
        XCTAssertLessThanOrEqual(app.buttons["photoScan.captureBinderPage"].frame.maxX, shutterPosition.minX)
        XCTAssertGreaterThanOrEqual(app.buttons["scanner.manualSearch"].frame.minX, shutterPosition.maxX)
        reviewCapture(app, "11-camera", "Frame Pikachu ex in Photo Scan")

        tapOverlay("photoScan.capture", in: app)
        let add = app.buttons["scanReview.add.p:88030"]
        XCTAssertTrue(add.waitForExistence(timeout: 8))
        XCTAssertTrue(app.navigationBars["Choose the Card"].exists)
        XCTAssertTrue(app.images["Captured card"].waitForExistence(timeout: 5))
        XCTAssertTrue(add.label.contains("Pikachu ex"))
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'scanReview.add.'")).count, 1)
        XCTAssertFalse(app.staticTexts["scanReview.binderProgress"].exists)
        XCTAssertFalse(app.buttons["scanReview.binderSkip"].exists)
        XCTAssertTrue(app.staticTexts["scanReview.matchName"].label.contains("Pikachu ex"))
        XCTAssertGreaterThan(add.frame.width, app.windows.firstMatch.frame.width * 0.75)
        XCTAssertLessThanOrEqual(add.frame.maxY, app.buttons["scanReview.manualSearch"].frame.minY)
        reviewCapture(app, "12-confirm-match", "Compare the captured photo with the Pikachu ex match")
        tapRow("scanReview.add.p:88030", above: app.buttons["scanReview.manualSearch"], in: app)
        expectOneCardAndCamera(in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        let latest = app.descendants(matching: .any)["scanner.lastAdded"].firstMatch
        XCTAssertTrue(latest.waitForExistence(timeout: 5) && latest.label.contains("Pikachu ex"))
        XCTAssertTrue(app.buttons["scanner.finishSession"].isEnabled)
        XCTAssertEqual(shutter.frame.midY, shutterPosition.midY, accuracy: 2)
        XCTAssertEqual(app.buttons["scanner.detailsToggle"].frame.minY, initialDock, accuracy: 2)
        assertUnobstructedCard()
        XCTAssertEqual(preview.frame.midX, shutter.frame.midX, accuracy: 2)
        XCTAssertTrue(app.buttons["scanner.undoLastAdd"].exists && app.buttons["scanner.addAnotherCopy"].exists)
        reviewCapture(app, "13-camera-return", "Return to the camera with one Pikachu ex added")
    }

    func testBinderPageAndSkip() {
        guard let page = binderFixture(), let last = page.slots.last else { return }
        let app = launchPhotoScanner(binderReplay: page.json)
        tapOverlay("photoScan.captureBinderPage", in: app)
        let progress = app.staticTexts["scanReview.binderProgress"]
        expectLabel("Card 1 of \(last)", on: progress)
        XCTAssertTrue(app.images["scanReview.binderCapturedCard"].waitForExistence(timeout: 5))
        let first = app.buttons["scanReview.pocket.1"]
        XCTAssertTrue(first.isSelected)
        XCTAssertTrue(first.label.contains(", \(page.name),"))
        XCTAssertTrue(app.buttons["scanReview.pocket.2"].exists)
        if last == 9 && page.slots.count == 6 {
            for slot in [5, 7, 8] { XCTAssertFalse(app.buttons["scanReview.pocket.\(slot)"].exists) }
            for slot in [6, 9] { XCTAssertTrue(app.buttons["scanReview.pocket.\(slot)"].exists) }
        }
        XCTAssertTrue(app.buttons["scanReview.condition"].exists)
        XCTAssertTrue(app.buttons["scanReview.fullPage"].exists)
        reviewCapture(app, "14-binder-page", "Check the first pocket on a binder page")

        tapRow("scanReview.add." + page.ref, above: app.buttons["scanReview.manualSearch"], in: app)
        expectLabel("Card 2 of \(last)", on: progress)
        XCTAssertTrue(app.buttons["scanReview.pocket.2"].isSelected)
        XCTAssertTrue(app.buttons["scanReview.pocket.1"].label.contains("Added"))
        XCTAssertTrue(app.buttons["scanReview.binderSkip"].exists)
        XCTAssertTrue(app.buttons["scanReview.condition"].exists)
        reviewCapture(app, "15-binder-next", "Advance to the second pocket")
        for slot in page.slots.dropFirst() {
            expectLabel("Card \(slot) of \(last)", on: progress)
            tapOverlay("scanReview.binderSkip", in: app)
        }
        expectOneCardAndCamera(in: app)
    }

    func testMissAndRetake() throws {
        let app = launchPhotoScanner(singlePhotoReplay: try singlePhotoFixture(), noMatch: true)
        let total = app.staticTexts["scanner.totals"]
        XCTAssertTrue(total.waitForExistence(timeout: 5))
        let original = total.label
        tapOverlay("photoScan.capture", in: app)
        let retry = app.buttons["photoScan.retake"]
        expectEnabled(retry)
        XCTAssertEqual(retry.label, "Retake Photo")
        expectLabel("No confident match. Retake or search manually.", on: app.staticTexts["photoScan.status"])
        XCTAssertFalse(app.navigationBars["Choose the Card"].exists)
        XCTAssertEqual(total.label, original)
        reviewCapture(app, "16-photo-miss", "Recover from a missed single card")

        tapOverlay("photoScan.psaFallback", in: app)
        let close = app.buttons["photoScan.psaDone"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["psa.certificate"].exists)
        reviewCapture(app, "191-photo-psa", "Look up a slab after a missed photo")
        UITestInteraction.tapToolbar(close, in: app)
        expectClosed(close)
        tapOverlay("photoScan.retake", in: app)
        expectEnabled(app.buttons["photoScan.capture"])
        XCTAssertFalse(retry.exists)
        XCTAssertEqual(total.label, original)
        tapOverlay("photoScan.capture", in: app)
        let add = app.buttons["scanReview.add.p:88030"]
        XCTAssertTrue(add.waitForExistence(timeout: 8) && add.label.contains("Pikachu ex"))
        XCTAssertFalse(app.buttons["scanReview.binderSkip"].exists)
        reviewCapture(app, "160-retake-match", "Confirm Pikachu ex after a missed scan")
        tapRow("scanReview.add.p:88030", above: app.buttons["scanReview.manualSearch"], in: app)
        expectOneCardAndCamera(in: app)
    }

    func testEditOneOfTwoCopies() {
        let app = reviewLaunch(["--uitest-scanner-recents", "--scanner-recents-duplicate-copy",
                                "-scannerDetailsCollapsed", "NO"])
        tapOverlay("scanner.viewList", in: app)
        let total = app.staticTexts["list.quantity"]
        expectLabel("3 cards", on: total)
        let first = app.buttons["list.cardQuantity.20000000-0000-0000-0000-000000000001"]
        let second = app.buttons["list.cardQuantity.20000000-0000-0000-0000-000000000002"]
        XCTAssertTrue(UITestInteraction.tap(second, in: app))
        let sheet = app.navigationBars["Edit Quantity"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertTrue(UITestInteraction.tap(app.buttons["list.quantityIncrease"], in: app))
        XCTAssertEqual(app.textFields["list.quantityInput"].value as? String, "2")
        let save = app.buttons["list.quantitySave"]
        expectEnabled(save)
        reviewCapture(app, "190-copy-quantity", "Edit one copy without merging identical scans")
        XCTAssertTrue(UITestInteraction.tapToolbar(save, in: app))
        expectClosed(sheet)
        expectLabel("4 cards", on: total)
        XCTAssertEqual(first.value as? String, "1")
        XCTAssertEqual(second.value as? String, "2")
        XCTAssertTrue(app.staticTexts["$60.00 market"].exists)
    }

    func testSavedBinderChecklist() {
        guard let page = binderFixture(), let last = page.slots.last else { return }
        let app = launchPhotoScanner(binderReplay: page.json)
        tapOverlay("photoScan.captureBinderPage", in: app)
        let progress = app.staticTexts["scanReview.binderProgress"]
        let add = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "scanReview.add.")).firstMatch
        // Save two separated copies. Skipping the middle pocket must not renumber the third.
        for slot in [1, 2, 3] {
            expectLabel("Card \(slot) of \(last)", on: progress)
            if slot == 2 {
                tapOverlay("scanReview.binderSkip", in: app)
            } else {
                XCTAssertTrue(add.waitForExistence(timeout: 5))
                tapRow(add.identifier, above: app.buttons["scanReview.manualSearch"], in: app)
            }
        }
        expectLabel("Card 4 of \(last)", on: progress)
        UITestInteraction.tap(app.buttons["scanReview.binderEnd"], in: app)
        let end = app.buttons["scanReview.binderEndConfirm"]
        UITestInteraction.tap(end.waitForExistence(timeout: 2) ? end : app.sheets.buttons["End Binder Scan"].firstMatch, in: app)
        expectClosed(progress)
        expectEnabled(app.buttons["photoScan.capture"])
        XCTAssertTrue(app.staticTexts["scanner.totals"].label.hasPrefix("2 cards"))
        tapOverlay("scanner.options", in: app)
        let entry = app.buttons["scanner.binderPages"]
        let pages = entry.waitForExistence(timeout: 2) ? entry : app.descendants(matching: .any).matching(identifier: "Binder Pages").firstMatch
        XCTAssertTrue(pages.waitForExistence(timeout: 3))
        pages.tap()
        let first = app.buttons["binder.slot.1"], third = app.buttons["binder.slot.3"]
        XCTAssertTrue(first.waitForExistence(timeout: 5) && first.label.contains(page.name))
        XCTAssertTrue(third.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["binder.slot.2"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["binder.empty.2"].firstMatch.exists)
        UITestInteraction.tap(first, in: app)
        XCTAssertEqual(first.value as? String, "Checked")
        XCTAssertEqual(third.value as? String, "Unchecked")
        reviewCapture(app, "17-binder-checklist", "Check one saved copy while keeping an empty pocket")
        UITestInteraction.tapToolbar(app.navigationBars["Binder Pages"].buttons["Done"], in: app)
        expectClosed(first)
        expectEnabled(app.buttons["photoScan.capture"])
    }

    func testHostedPhotoPreviewAndResult() throws {
        // The scanner layout flag and cloud flag together install NSPFixtureClient.
        let app = reviewLaunch(["--uitest-scanner-recents", "--scanner-photo-layout-fixture",
                                "--uitest-nsp-cloud", "-scannerCaptureMode", "photo",
                                "-scannerDetailsCollapsed", "YES", "-scannerTextRecognitionEnabled", "NO"],
                               singlePhotoReplay: try singlePhotoFixture())
        tapOverlay("photoScan.capture", in: app)
        let preview = app.navigationBars["Check with NSP"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        let upload = app.buttons["nsp.uploadPhoto"]
        let use = app.buttons["nsp.reviewResults"]
        expectEnabled(upload)
        XCTAssertFalse(use.exists)
        let photo = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Photo for New Scan Plus")).firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 5))
        reviewCapture(app, "18-nsp-preview", "Review the photo before checking with New Scan Plus")
        UITestInteraction.tap(upload, in: app)
        XCTAssertTrue(use.waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["nsp.psaFallback"].exists)
        reviewCapture(app, "19-nsp-results", "Review a simulated New Scan Plus result")
        UITestInteraction.tap(use, in: app)
        XCTAssertTrue(app.navigationBars["Choose the Card"].waitForExistence(timeout: 5))
        let add = app.buttons["scanReview.add.p:88030"]
        XCTAssertTrue(add.waitForExistence(timeout: 5) && add.label.contains("Pikachu ex"))
        UITestInteraction.tap(add, in: app)
        expectOneCardAndCamera(in: app)
    }

    private func binderFixture() -> (json: String, slots: [Int], ref: String, name: String)? {
        guard let folder = Bundle(for: ReviewWorkflowUITests.self).resourceURL?.appendingPathComponent("Fixtures/BinderPhotos") else {
            XCTFail("Missing UI test resources")
            return nil
        }
        let id = ProcessInfo.processInfo.environment["POKEDEN_BINDER_PAGE"] ?? "gaps"
        let slots: [Int]
        switch id {
        case "gaps": slots = [1, 2, 3, 4, 6, 9]
        case "sleeves": slots = Array(1...6)
        case "duplicates", "vintage", "mixed": slots = Array(1...9)
        default: XCTFail("Unknown POKEDEN_BINDER_PAGE"); return nil
        }
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(id + ".replay.json")),
              data.count <= 95_000, let json = String(data: data, encoding: .utf8),
              let page = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              page["kind"] as? String == "binderPage",
              let cards = page["cards"] as? [[String: Any]], cards.count == slots.count,
              let candidates = cards.first?["candidates"] as? [[String: Any]],
              let ref = candidates.first?["ref"] as? String, !ref.isEmpty,
              let name = candidates.first?["name"] as? String, !name.isEmpty else {
            XCTFail("Missing or invalid binder replay for \(id)")
            return nil
        }
        return (json, slots, ref, name)
    }

    func testReviewSavedPostShowCount() {
        let app = launchShow(["--show-inventory-source-price-fixture", "--show-inventory-replacement-summary-fixture",
                              "-defaultGame", "Pokémon"])
        UITestInteraction.tap(app.buttons["show.postShowCount"], in: app)
        XCTAssertTrue(app.buttons["postShow.resume"].waitForExistence(timeout: 8))
        let resume = app.buttons["postShow.resume"], review = app.buttons["postShow.reviewSaved"]
        XCTAssertTrue(resume.isHittable && review.isHittable)
        XCTAssertLessThan(resume.frame.midY, review.frame.midY)
        for (id, expected) in [("postShow.counted", "1"), ("postShow.inStock", "3")] {
            let metric = app.descendants(matching: .any)[id].firstMatch
            XCTAssertTrue(metric.label.contains(expected), metric.label)
        }
        reviewCapture(app, "70-count-start", "Resume or review a saved post-show count")

        tapOverlay("postShow.reviewSaved", in: app)
        // Review Count opens a sheet over the resumed full-screen scanner.
        XCTAssertTrue(app.navigationBars["Review Count"].waitForExistence(timeout: 12))
        guard let add = countAction("postShow.add", label: "Add to Inventory", in: app),
              let replace = countAction("postShow.apply", label: "Replace Inventory", in: app) else { return }
        // Three existing copies and one newly counted copy. Leave both actions uncommitted.
        XCTAssertEqual(add.value as? String, "4 total in Toploaders")
        XCTAssertEqual(replace.value as? String, "1 total in Toploaders")
        reviewCapture(app, "71-count-review", "Compare adding and replacing inventory")

        tapRow("postShow.differences", above: add, in: app)
        let resolve = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "postShow.resolve.")).firstMatch
        XCTAssertTrue(UITestInteraction.reveal(resolve, in: app))
        XCTAssertTrue(app.navigationBars["Review Differences"].exists)
        reviewCapture(app, "72-count-differences", "Review missing copies before changing inventory")
    }

    func testPickListByGameAndLocation() {
        let app = launchShow(["--show-pick-list-fixture", "--show-pick-list-guided-fixture"])
        UITestInteraction.tap(app.buttons["show.pickLists"], in: app)
        UITestInteraction.tap(app.buttons["pickLists.new"], in: app)
        XCTAssertTrue(app.buttons["showPickList.builder.game"].waitForExistence(timeout: 8))
        UITestInteraction.tap(app.buttons["showPickList.builder.game"], in: app)
        let pokemon = app.buttons["Pokémon"]
        XCTAssertTrue(pokemon.waitForExistence(timeout: 5))
        pokemon.tap()
        let preview = app.buttons["showPickList.builder.preview"]
        expectEnabled(preview)
        XCTAssertTrue(preview.isHittable)
        let minimum = app.textFields["showPickList.builder.minimumPrice"]
        let maximum = app.textFields["showPickList.builder.maximumPrice"]
        XCTAssertTrue(minimum.isHittable && maximum.isHittable)
        XCTAssertLessThan(app.buttons["showPickList.builder.game"].frame.midY, minimum.frame.midY)
        XCTAssertLessThan(maximum.frame.midY, preview.frame.minY)
        reviewCapture(app, "75-pick-builder", "Filter a pick list by game")

        UITestInteraction.tap(app.buttons["showPickList.builder.preview"], in: app)
        let selection = app.staticTexts["showPickList.builder.selection"]
        expectLabel("0 copies selected in 0 stock rows", on: selection)
        let matches = app.staticTexts["showPickList.builder.matches"]
        XCTAssertTrue(UITestInteraction.reveal(matches, in: app))
        expectLabel("5 copies in 2 stock rows across 2 locations", on: matches)
        tapRow("showPickList.builder.selectAll", above: selection, in: app)
        expectLabel("5 copies selected in 2 stock rows", on: selection)
        tapOverlay("showPickList.builder.reviewSelection", in: app)
        UITestInteraction.tap(app.buttons["showPickList.builder.destination"], in: app)
        // The scroll helper can report a zero-height viewport while this sheet is open.
        // Wait for the row in the presented picker without dragging the list underneath.
        let picker = app.navigationBars["Choose Show Destination"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        let destination = app.buttons["showPickList.builder.chooseDestination.8404"]
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), object: destination)
        guard XCTWaiter.wait(for: [ready], timeout: 5) == .completed, picker.exists,
              app.windows.firstMatch.frame.contains(destination.frame) else {
            XCTFail("Show destination #8404 must be visible and enabled in the destination picker")
            return
        }
        destination.tap()
        expectClosed(picker)
        let create = app.buttons["showPickList.builder.create"]
        expectEnabled(create)
        expectLabel("5 copies to pick", on: app.staticTexts["showPickList.builder.confirmQuantity"])
        reviewCapture(app, "76-pick-review", "Confirm copies and the show destination")

        UITestInteraction.tap(create, in: app)
        UITestInteraction.tap(app.buttons["showPickList.start"], in: app)
        let location = app.staticTexts["showPickList.run.location"]
        expectLabel("Cabinet A", on: location)
        reviewCapture(app, "77-pick-location", "Pick cards by location")
        UITestInteraction.tap(app.buttons["showPickList.run.pick"], in: app)
        expectLabel("Reserve B", on: location)
    }

    func testMarketAndGradedResearch() {
        let app = reviewLaunch(["--uitest-card-research", "-researchAccessMethod", "direct"])
        let modes = app.segmentedControls["cardResearch.section"]
        expectLabel("$12.50", on: app.staticTexts["marketDetails.marketPrice"])
        XCTAssertTrue(modes.buttons["Market"].isSelected)
        expectLabel("Near Mint", on: app.staticTexts["cardResearch.quoteCondition"])
        XCTAssertTrue(app.buttons["cardResearch.refresh"].isHittable)
        XCTAssertFalse(app.buttons["cardResearch.connection"].exists)
        reviewCapture(app, "80-research-market", "Market price for an ungraded card")

        UITestInteraction.tap(modes.buttons["Graded"], in: app)
        let price = app.staticTexts["research.gradePrice"]
        let source = app.staticTexts["research.gradePriceSource"]
        expectLabel("$12.00", on: price)
        XCTAssertEqual(source.label, "Research market value")
        let grade = app.buttons["research.grade"]
        XCTAssertTrue(grade.isHittable)
        XCTAssertTrue([grade.label, grade.value as? String ?? ""].contains { $0.contains("PSA 9") })
        XCTAssertTrue(app.staticTexts["cardResearch.updated"].label.contains("Experimental"))
        reviewCapture(app, "81-research-graded", "PSA 9 with a graded market value")

        UITestInteraction.tap(app.buttons["research.grade"], in: app)
        let psa8 = app.buttons["PSA 8"]
        XCTAssertTrue(psa8.waitForExistence(timeout: 5))
        psa8.tap()
        guard UITestInteraction.reveal(price, in: app, towardTopWhenMissing: true),
              UITestInteraction.reveal(source, in: app, towardTopWhenMissing: true) else { return }
        expectLabel("$9.50", on: price)
        XCTAssertEqual(source.label, "Guide estimate")
        XCTAssertTrue([grade.label, grade.value as? String ?? ""].contains { $0.contains("PSA 8") })
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "research.gradedTag").firstMatch.isHittable)
        reviewCapture(app, "82-research-guide", "PSA 8 with only a guide estimate")
    }

    func testSettingsAndFeatureAccess() {
        let app = reviewLaunch(["-defaultGame", "Pokémon"])
        XCTAssertTrue(app.buttons["betaSetup.skip"].waitForExistence(timeout: 10))
        UITestInteraction.tapToolbar(app.buttons["betaSetup.skip"], in: app)
        UITestInteraction.tapToolbar(app.tabBars.buttons["Settings"], in: app)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["settings.imageDetail"].exists)
        reviewCapture(app, "90-settings", "Scan preferences and connections")

        UITestInteraction.tap(app.buttons["settings.access"], in: app)
        XCTAssertTrue(app.navigationBars["Feature Access"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Public market prices"].exists)
        XCTAssertFalse(app.secureTextFields.firstMatch.exists)
        XCTAssertTrue(app.buttons["featureAccess.signIn"].exists)
        XCTAssertTrue(app.staticTexts["Fresh prices need internet access."].exists)
        reviewCapture(app, "91-feature-access", "Account requirements for optional features")
    }

    func testQuickFeedbackReturnsToScannerWithoutSending() {
        let app = launchPhotoScanner()
        tapOverlay("quickFeedback.open", in: app)
        let context = app.staticTexts["quickFeedback.context"]
        XCTAssertTrue(context.waitForExistence(timeout: 5))
        XCTAssertTrue(context.label.contains("Scanner"))
        let screen = app.buttons["quickFeedback.screenshot"]
        let diagnostics = app.buttons["quickFeedback.diagnostics"]
        XCTAssertTrue(screen.exists && diagnostics.exists)
        XCTAssertGreaterThanOrEqual(screen.frame.height, 44)
        XCTAssertGreaterThanOrEqual(diagnostics.frame.height, 44)
        XCTAssertLessThanOrEqual(screen.frame.maxY, diagnostics.frame.minY + 1)
        let save = app.buttons["quickFeedback.submit"]
        XCTAssertEqual(save.label, "Save on iPhone")
        XCTAssertFalse(save.isEnabled)
        reviewCapture(app, "92-quick-feedback", "Report a scanner issue without leaving the camera")
        UITestInteraction.tapToolbar(app.buttons["quickFeedback.cancel"], in: app)
        expectClosed(context)
        expectEnabled(app.buttons["photoScan.capture"])
    }

    private func countAction(_ identifier: String, label: String, in app: XCUIApplication,
                             file: StaticString = #filePath, line: UInt = #line) -> XCUIElement? {
        let identified = app.buttons.matching(identifier: identifier)
        let labeled = app.buttons.matching(NSPredicate(format: "label == %@", label))
        if !identified.firstMatch.waitForExistence(timeout: 2) {
            _ = labeled.firstMatch.waitForExistence(timeout: 8)
        }
        // Prefer the identifier even if its button is disabled. A label must be unique.
        let useLabel = identified.count == 0
        let matches = useLabel ? labeled : identified
        guard matches.count == 1 else {
            let buttons = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ OR label == %@", "postShow.", label))
            let states = buttons.allElementsBoundByIndex.map { "\($0.identifier) enabled=\($0.isEnabled)" }
            XCTFail("Review Count expected one \(identifier) button. ID matches=\(identified.count), " +
                    "exact '\(label)' matches=\(labeled.count), buttons=\(states)", file: file, line: line)
            return nil
        }
        let button = matches.element
        if useLabel { print("Review Count matched \(identifier) by '\(label)' with id='\(button.identifier)'") }
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                               object: button)
        guard XCTWaiter.wait(for: [ready], timeout: 10) == .completed else {
            let state = button.exists ? "id='\(button.identifier)' enabled=\(button.isEnabled)" : "missing"
            XCTFail("Review Count expected \(identifier) to be enabled, found \(state)", file: file, line: line)
            return nil
        }
        return button
    }

    private func launchShow(_ fixture: [String]) -> XCUIApplication {
        let app = reviewLaunch(["--show-transactions-ui-fixture",
                                "--show-transactions-fixture-id=" + UUID().uuidString] + fixture)
        XCTAssertTrue(app.navigationBars["Show"].waitForExistence(timeout: 10))
        return app
    }

    private func launchPhotoScanner(binderReplay: String? = nil, singlePhotoReplay: String? = nil,
                                    noMatch: Bool = false) -> XCUIApplication {
        let app = reviewLaunch(["--uitest-scanner-recents", "--scanner-photo-layout-fixture",
                                "-scannerCaptureMode", "photo", "-scannerDetailsCollapsed", "YES",
                                "-scannerTextRecognitionEnabled", "NO"] + (noMatch ? ["--uitest-photo-no-match"] : []),
                               binderReplay: binderReplay, singlePhotoReplay: singlePhotoReplay)
        expectEnabled(app.buttons["photoScan.capture"])
        return app
    }

    private func expectOneCardAndCamera(in app: XCUIApplication) {
        expectClosed(app.navigationBars["Choose the Card"])
        expectEnabled(app.buttons["photoScan.capture"])
        XCTAssertTrue(app.staticTexts["scanner.totals"].label.hasPrefix("1 card •"))
        let surface = app.descendants(matching: .any)["scanner.cameraSurface"].firstMatch
        XCTAssertTrue(surface.waitForExistence(timeout: 5))
        let window = app.windows.firstMatch.frame
        let visible = window.intersection(surface.frame)
        XCTAssertEqual(visible.width, window.width, accuracy: 2)
        XCTAssertEqual(visible.height, window.height, accuracy: 2)
    }

    // SwiftUI reports partly visible rows behind safe-area buttons as hittable.
    // Move the row above the pinned controls before tapping its center.
    private func tapRow(_ identifier: String, above footer: XCUIElement, in app: XCUIApplication,
                        file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons[identifier].firstMatch
        XCTAssertTrue(footer.waitForExistence(timeout: 5), file: file, line: line)
        guard UITestInteraction.reveal(button, in: app, file: file, line: line) else { return }
        expectEnabled(button, file: file, line: line)
        if button.frame.midY >= footer.frame.minY - 10 {
            guard UITestInteraction.scrollContent(in: app, towardTop: false, file: file, line: line),
                  UITestInteraction.reveal(button, in: app, file: file, line: line) else { return }
        }
        XCTAssertLessThan(button.frame.midY, footer.frame.minY, identifier, file: file, line: line)
        button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    // Use the centers of fixed controls without asking XCTest to scroll them.
    private func tapOverlay(_ identifier: String, in app: XCUIApplication) {
        let button = app.buttons[identifier]
        expectEnabled(button)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(button.frame), identifier)
        button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func expectLabel(_ label: String, on element: XCUIElement,
                             file: StaticString = #filePath, line: UInt = #line) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == %@", label),
                                               object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, label, file: file, line: line)
    }

    private func expectEnabled(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                               object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, file: file, line: line)
    }

    private func expectClosed(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed, file: file, line: line)
    }
}
