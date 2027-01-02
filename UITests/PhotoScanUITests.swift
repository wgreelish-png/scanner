import XCTest

@MainActor final class PhotoScanUITests: XCTestCase {
    func testQuickFeedbackPreservesCameraAndMatchReview() {
        continueAfterFailure = false
        let app = launchPhotoLayoutFixture()
        defer { app.terminate() }
        let context = app.staticTexts["quickFeedback.context"]
        let cancel = app.buttons["quickFeedback.cancel"]
        let note = app.descendants(matching: .any)["quickFeedback.note"].firstMatch
        let review = app.navigationBars["Choose the Card"]
        let add = app.buttons["scanReview.add.mock:photo-layout"]

        assertFullPhotoPreview(in: app)
        let open = app.buttons["quickFeedback.open"]
        XCTAssertTrue(open.waitForExistence(timeout: 5) && open.isEnabled)
        XCTAssertGreaterThan(open.frame.midX, app.windows.firstMatch.frame.midX)
        XCTAssertFalse(open.frame.intersects(app.buttons["scanner.options"].frame))
        // The camera controls sit over WebKit, just like the shutter.
        open.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(context.waitForExistence(timeout: 5))
        XCTAssertTrue(context.label.contains("Scanner"))
        UITestInteraction.tapToolbar(cancel, in: app)
        waitToClose(cancel)
        assertFullPhotoPreview(in: app)

        tapShutter(app.buttons["photoScan.capture"])
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        UITestInteraction.tapToolbar(review.buttons["quickFeedback.open"], in: app)
        XCTAssertTrue(context.waitForExistence(timeout: 5))
        XCTAssertTrue(context.label.contains("Match review"))
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        note.tap()
        note.typeText("Wrong match")
        UITestInteraction.tapToolbar(cancel, in: app)
        let discard = app.buttons["Discard Draft"].firstMatch
        XCTAssertTrue(discard.waitForExistence(timeout: 5), "Cancel must protect a nonempty report")
        discard.tap()
        waitToClose(cancel)
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        UITestInteraction.tap(add, in: app)
        waitToClose(review)
        assertFullPhotoPreview(in: app)
        XCTAssertTrue(app.staticTexts["scanner.totals"].label.hasPrefix("1 card •"))
    }

    func testQuickFeedbackIsAvailableOnEveryHomeTab() {
        continueAfterFailure = false
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        app.launchArguments = ["--uitest-persistent-navigation", "-tcgTrackingConnectionIntroduced", "YES",
                               "-autoDatabaseUpdates", "NO", "-betaAutomaticIPAllowlist", "NO"]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.tabBars.buttons["Scan"].waitForExistence(timeout: 10))
        for title in ["Scan", "Lists", "Show", "Research", "Settings"] {
            let tab = app.tabBars.buttons[title]
            if !tab.isSelected { UITestInteraction.tapToolbar(tab, in: app) }
            let bar = app.navigationBars[title == "Lists" ? "My Lists" : title]
            XCTAssertTrue(bar.waitForExistence(timeout: 5))
            UITestInteraction.tapToolbar(bar.buttons["quickFeedback.open"], in: app)
            XCTAssertTrue(app.staticTexts["quickFeedback.context"].waitForExistence(timeout: 5))
            let cancel = app.buttons["quickFeedback.cancel"]
            UITestInteraction.tapToolbar(cancel, in: app)
            waitToClose(cancel)
            XCTAssertTrue(bar.waitForExistence(timeout: 5))
            XCTAssertTrue(tab.isSelected, "Closing feedback should stay in \(title)")
        }
    }

    func testCloudPreviewRequiresConfirmationAndASeparateSave() {
        continueAfterFailure = false
        let app = launchPhotoLayoutFixture(extra: ["--uitest-nsp-cloud"])
        defer { app.terminate() }
        let shutter = app.buttons["photoScan.capture"]
        let review = app.navigationBars["Choose the Card"]
        let preview = app.navigationBars["Check with NSP"]
        let upload = app.buttons["nsp.uploadPhoto"]
        let use = app.buttons["nsp.reviewResults"]
        let psa = app.buttons["nsp.psaFallback"]
        assertFullPhotoPreview(in: app)
        tapShutter(shutter)
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        XCTAssertFalse(use.exists)
        UITestInteraction.tapToolbar(preview.buttons["Close"], in: app)
        waitToClose(preview)
        assertFullPhotoPreview(in: app)
        tapShutter(shutter)
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        UITestInteraction.tap(upload, in: app)
        XCTAssertTrue(use.waitForExistence(timeout: 5))
        XCTAssertFalse(psa.exists, "A match stays in the normal card review")
        UITestInteraction.tap(use, in: app)
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        let add = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "scanReview.add.")).firstMatch
        UITestInteraction.tap(add, in: app)
        waitToClose(review)
        assertFullPhotoPreview(in: app)
        XCTAssertTrue(app.staticTexts["scanner.totals"].label.hasPrefix("1 card •"))

        app.terminate()
        app.launchArguments.append("--uitest-nsp-no-match")
        app.launch()
        assertFullPhotoPreview(in: app)
        let totals = app.staticTexts["scanner.totals"]
        XCTAssertTrue(totals.waitForExistence(timeout: 5))
        let before = totals.label
        tapShutter(shutter)
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        XCTAssertFalse(psa.exists)
        UITestInteraction.tap(upload, in: app)
        XCTAssertTrue(psa.waitForExistence(timeout: 5))
        XCTAssertFalse(use.exists)
        UITestInteraction.tap(psa, in: app)
        let research = app.navigationBars["Research a PSA Slab"]
        XCTAssertTrue(research.waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["psa.certificate"].exists)
        UITestInteraction.tapToolbar(research.buttons.element(boundBy: 0), in: app)
        let results = app.navigationBars["NSP Results"]
        XCTAssertTrue(results.waitForExistence(timeout: 5))
        XCTAssertFalse(upload.exists, "Returning to a completed miss must not offer a duplicate upload")
        UITestInteraction.tapToolbar(results.buttons["Close"], in: app)
        waitToClose(results)
        assertFullPhotoPreview(in: app)
        XCTAssertEqual(totals.label, before)

        tapShutter(app.buttons["photoScan.captureBinderPage"])
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        UITestInteraction.tap(upload, in: app)
        XCTAssertTrue(results.waitForExistence(timeout: 5))
        XCTAssertFalse(psa.exists, "A binder page miss is not a single slab")
        UITestInteraction.tapToolbar(results.buttons["Close"], in: app)
        waitToClose(results)
        assertFullPhotoPreview(in: app)
        XCTAssertEqual(totals.label, before)
    }

    func testHybridCancellationKeepsTheLocalMatch() {
        continueAfterFailure = false
        let app = launchPhotoLayoutFixture(extra: ["--uitest-nsp-hybrid"])
        defer { app.terminate() }
        assertFullPhotoPreview(in: app)
        tapShutter(app.buttons["photoScan.capture"])
        let review = app.navigationBars["Choose the Card"]
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        UITestInteraction.tap(app.buttons["nsp.checkLocal"], in: app)
        let preview = app.navigationBars["Check with NSP"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        UITestInteraction.tapToolbar(preview.buttons["Close"], in: app)
        waitToClose(preview)
        UITestInteraction.tap(app.buttons["scanReview.add.mock:photo-layout"], in: app)
        waitToClose(review)
        assertFullPhotoPreview(in: app)
        XCTAssertTrue(app.staticTexts["scanner.totals"].label.hasPrefix("1 card •"))
    }

    func testBinderPageReviewsOneCardAtATimeAndReturnsToPhotoPreview() {
        continueAfterFailure = false
        let app = launchPhotoLayoutFixture()
        defer { app.terminate() }

        let binderShutter = app.buttons["photoScan.captureBinderPage"]
        let review = app.navigationBars["Choose the Card"]
        let progress = app.staticTexts["scanReview.binderProgress"]
        let skip = app.buttons["scanReview.binderSkip"]
        let capturedCard = app.images["scanReview.binderCapturedCard"]
        func expectCard(_ index: Int) {
            let expectedPosition = NSPredicate(format: "exists == true AND label == %@", "Card \(index) of 2")
            let position = XCTNSPredicateExpectation(predicate: expectedPosition, object: progress)
            XCTAssertEqual(XCTWaiter.wait(for: [position], timeout: 5), .completed)
            XCTAssertTrue(review.exists)
            XCTAssertTrue(capturedCard.waitForExistence(timeout: 5))
            let visibleImage = capturedCard.frame.intersection(app.windows.firstMatch.frame)
            XCTAssertGreaterThan(visibleImage.height, 100, "Each card opens at its captured image")
        }
        func captureBinderPage() {
            assertFullPhotoPreview(in: app)
            XCTAssertTrue(binderShutter.waitForExistence(timeout: 5) && binderShutter.isEnabled)
            XCTAssertTrue(app.windows.firstMatch.frame.contains(binderShutter.frame))
            tapShutter(binderShutter)
            expectCard(1)
        }

        captureBinderPage()
        UITestInteraction.tap(app.buttons["scanReview.pocket.2"], in: app)
        expectCard(2)
        UITestInteraction.tap(app.buttons["scanReview.pocket.1"], in: app)
        expectCard(1)
        let firstMatch = app.buttons["scanReview.add.p:88001"]
        XCTAssertTrue(firstMatch.label.contains("Add and go to pocket 2"))
        XCTAssertEqual(app.staticTexts["scanReview.matchName"].label, "Binder card 1")
        let expand = app.buttons["scanReview.fullPage"]
        UITestInteraction.tap(expand, in: app)
        XCTAssertTrue(app.images["scanReview.binderFullPage"].waitForExistence(timeout: 5))
        UITestInteraction.tap(expand, in: app)
        waitToClose(app.images["scanReview.binderFullPage"])
        UITestInteraction.tap(firstMatch, in: app)
        expectCard(2)
        XCTAssertEqual(app.staticTexts["scanReview.matchName"].label, "Binder card 2")
        XCTAssertTrue(app.buttons["scanReview.pocket.1"].label.contains("Added"))
        XCTAssertTrue(app.buttons["scanReview.add.p:88002"].label.contains("Add and finish page"))
        UITestInteraction.tap(skip, in: app)
        waitToClose(review)
        XCTAssertTrue(app.staticTexts["scanner.totals"].label.hasPrefix("1 card •"))

        captureBinderPage()
        UITestInteraction.tap(app.buttons["scanReview.manualSearch"], in: app)
        let search = app.navigationBars["Search & Add"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        UITestInteraction.tapToolbar(search.buttons["Done"], in: app)
        waitToClose(search)
        expectCard(1)
        UITestInteraction.tap(skip, in: app)
        expectCard(2)
        UITestInteraction.tap(skip, in: app)
        waitToClose(review)

        captureBinderPage()
        UITestInteraction.tap(app.buttons["scanReview.binderEnd"], in: app)
        let confirmEnd = app.buttons["scanReview.binderEndConfirm"]
        UITestInteraction.tap(confirmEnd.waitForExistence(timeout: 2) ? confirmEnd : app.sheets.buttons["End Binder Scan"].firstMatch,
                              in: app)
        waitToClose(review)
        assertFullPhotoPreview(in: app)
        XCTAssertTrue(app.staticTexts["scanner.totals"].label.hasPrefix("1 card •"), "Skipping and ending a page add no copies")
    }

    func testPhotoPreviewFillsWindowAfterMatchAndManualSearch() {
        continueAfterFailure = false
        let app = launchPhotoLayoutFixture()
        defer { app.terminate() }

        let capture = app.buttons["photoScan.capture"]
        let review = app.navigationBars["Choose the Card"]
        assertFullPhotoPreview(in: app)
        XCTAssertEqual(app.staticTexts["scanner.mode"].label, "Photo Scan")
        XCTAssertFalse(app.staticTexts["scanner.cameraStatus"].exists, "A ready camera should not repeat Photo Scan in the header")
        let finish = app.buttons["scanner.finishSession"]
        let list = app.buttons["scanner.viewList"]
        let manual = app.buttons["scanner.manualSearch"]
        let rear = app.buttons["scanner.camera.rear"]
        let front = app.buttons["scanner.camera.front"]
        let focus = app.buttons["scanner.camera.focus"]
        let totals = app.staticTexts["scanner.totals"]
        let initialShutter = capture.frame
        let initialSummaryTop = app.buttons["scanner.detailsToggle"].frame.minY
        func assertCameraActions(frontSelected: Bool) {
            let window = app.windows.firstMatch.frame
            for button in [finish, list, manual, rear, front, focus] {
                XCTAssertTrue(button.exists)
                XCTAssertTrue(window.contains(button.frame), button.identifier)
                XCTAssertGreaterThanOrEqual(button.frame.width, 44, button.identifier)
                XCTAssertGreaterThanOrEqual(button.frame.height, 44, button.identifier)
            }
            XCTAssertEqual(front.isSelected, frontSelected)
            XCTAssertEqual(rear.isSelected, !frontSelected)
            XCTAssertTrue(rear.isEnabled && front.isEnabled, "The selected camera must also be available to retry")
            let rearFrame = rear.frame, frontFrame = front.frame
            XCTAssertTrue(focus.isEnabled)
            XCTAssertTrue(focus.frame.intersection(rearFrame).isEmpty)
            XCTAssertTrue(focus.frame.intersection(frontFrame).isEmpty)
            XCTAssertTrue(rearFrame.intersection(frontFrame).isEmpty)
            let controls = [app.buttons["scanner.close"], app.buttons["scanner.pause"],
                            app.buttons["scanner.options"], app.buttons["quickFeedback.open"],
                            app.buttons["scanner.detailsToggle"], capture, app.buttons["photoScan.captureBinderPage"]]
            for other in controls where other.exists {
                let frame = other.frame
                XCTAssertTrue(rearFrame.intersection(frame).isEmpty && frontFrame.intersection(frame).isEmpty && focus.frame.intersection(frame).isEmpty,
                              "The camera switch overlaps \(other.identifier)")
            }
            XCTAssertEqual(finish.label, "Finish List")
            let binder = app.buttons["photoScan.captureBinderPage"]
            XCTAssertLessThanOrEqual(list.frame.maxX, finish.frame.minX)
            XCTAssertLessThanOrEqual(finish.frame.maxY, capture.frame.minY)
            XCTAssertLessThanOrEqual(binder.frame.maxX, capture.frame.minX)
            XCTAssertLessThanOrEqual(capture.frame.maxX, manual.frame.minX)
            XCTAssertEqual(capture.frame.midX, window.midX, accuracy: 2)
            XCTAssertEqual(capture.frame.midY, initialShutter.midY, accuracy: 2)
            XCTAssertEqual(app.buttons["scanner.detailsToggle"].frame.minY, initialSummaryTop, accuracy: 2)
            XCTAssertEqual(app.staticTexts["photoScan.framingHint"].label, "Keep all four corners visible")
        }
        func selectCamera(_ button: XCUIElement) {
            let before = totals.label
            // The fixture exercises the real overlay over WebKit, without camera hardware.
            button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            let selected = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == true AND selected == true AND enabled == true"), object: button)
            XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed, button.identifier)
            assertFullPhotoPreview(in: app)
            XCTAssertEqual(totals.label, before, "Switching cameras must keep the current batch")
        }
        assertCameraActions(frontSelected: false)
        focus.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(capture.isEnabled)
        selectCamera(front)
        XCTAssertFalse(rear.isSelected)

        tapShutter(capture)
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        UITestInteraction.tap(app.buttons["scanReview.add.mock:photo-layout"], in: app)
        waitToClose(review)
        assertFullPhotoPreview(in: app)
        XCTAssertTrue(totals.label.hasPrefix("1 card •"))
        assertCameraActions(frontSelected: true)
        XCTAssertTrue(finish.isEnabled)
        let initialTotal = totals.label
        for (id, count) in [("scanner.addAnotherCopy", "2 cards"), ("scanner.undoLastAdd", "1 card")] {
            let action = app.buttons[id]
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: action)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
            tapShutter(action)
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label BEGINSWITH %@", count), object: totals)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
            assertCameraActions(frontSelected: true)
        }
        XCTAssertEqual(totals.label, initialTotal)

        tapShutter(capture)
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        UITestInteraction.tap(app.buttons["scanReview.manualSearch"], in: app)
        let search = app.navigationBars["Search & Add"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "The search keyboard exercises the resized presentation")
        UITestInteraction.tapToolbar(search.buttons["Done"], in: app)
        waitToClose(search)
        waitToClose(app.keyboards.firstMatch)
        assertFullPhotoPreview(in: app)
        assertCameraActions(frontSelected: true)
        selectCamera(rear)
        XCTAssertFalse(front.isSelected)
        selectCamera(rear)
        XCTAssertTrue(rear.isSelected)
        XCTAssertTrue(totals.label.hasPrefix("1 card •"))
        XCTAssertTrue(finish.isEnabled)
    }

    func testUnmatchedPhotoOffersRetakeAndRemembersMode() {
        continueAfterFailure = false
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        let args = ["-autoDatabaseUpdates", "NO", "-betaAutomaticIPAllowlist", "NO",
                    "--uitest-photo-scan", "--photo-fixture-id=" + UUID().uuidString]
        app.launchArguments = args + ["--photo-fixture-reset"]
        app.launch(); defer { app.terminate() }
        let picker = app.segmentedControls["photoScan.modePicker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        XCTAssertTrue(picker.buttons["Live Scan"].isSelected)
        UITestInteraction.tap(picker.buttons["Photo Scan"], in: app)
        let capture = app.buttons["photoScan.capture"]
        let psa = app.buttons["photoScan.psaFallback"]
        XCTAssertTrue(capture.waitForExistence(timeout: 5)); XCTAssertTrue(capture.isEnabled)
        XCTAssertFalse(psa.exists)
        UITestInteraction.tap(capture, in: app)
        let retake = app.buttons["photoScan.retake"]
        XCTAssertTrue(retake.waitForExistence(timeout: 5))
        XCTAssertEqual(retake.label, "Retake Photo")
        XCTAssertTrue(retake.isHittable && retake.isEnabled, "Retake is the primary photo action after a miss")
        XCTAssertFalse(capture.exists, "A photo with no match stays available until retaken")
        XCTAssertTrue(app.staticTexts["No confident match. Retake or search manually."].exists)
        XCTAssertTrue(psa.waitForExistence(timeout: 5))
        UITestInteraction.tap(psa, in: app)
        let done = app.buttons["photoScan.psaDone"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["psa.scan"].exists)
        XCTAssertTrue(app.textFields["psa.certificate"].exists)
        XCTAssertTrue(app.textFields["psa.catalogSearch"].exists)
        XCTAssertFalse(app.navigationBars["Scan PSA Certification"].exists, "Only start the camera on request")
        XCTAssertFalse(app.staticTexts["Looking up certificate…"].exists)
        UITestInteraction.tap(done, in: app)
        waitToClose(done)
        XCTAssertTrue(retake.waitForExistence(timeout: 5), "Closing research keeps the same miss available")
        UITestInteraction.tap(retake, in: app)
        XCTAssertTrue(capture.waitForExistence(timeout: 5)); XCTAssertTrue(capture.isEnabled)
        XCTAssertFalse(psa.exists)
        app.terminate(); app.launchArguments = args; app.launch()
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        XCTAssertTrue(picker.buttons["Photo Scan"].isSelected, "Photo mode preference survives reopening")
    }

    private func launchPhotoLayoutFixture(extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        app.launchArguments = ["--uitest-scanner-recents", "--scanner-photo-layout-fixture",
                               "-scannerCaptureMode", "photo", "-scannerDetailsCollapsed", "YES",
                               "-scannerTextRecognitionEnabled", "NO",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryM",
                               "-autoDatabaseUpdates", "NO", "-betaAutomaticIPAllowlist", "NO"] + extra
        app.launch()
        return app
    }

    private func assertFullPhotoPreview(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let shutter = app.buttons["photoScan.capture"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: shutter)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, "The next photo is ready", file: file, line: line)

        let camera = app.descendants(matching: .any)["scanner.cameraSurface"].firstMatch
        let window = app.windows.firstMatch
        XCTAssertTrue(camera.waitForExistence(timeout: 5) && window.exists, file: file, line: line)
        let bounds = window.frame
        let visible = camera.frame.intersection(bounds)
        XCTAssertGreaterThan(bounds.width, 0, file: file, line: line)
        XCTAssertGreaterThan(bounds.height, 0, file: file, line: line)
        XCTAssertFalse(visible.isNull, file: file, line: line)
        XCTAssertEqual(visible.width, bounds.width, accuracy: 2,
                       "The preview fills the window's width", file: file, line: line)
        XCTAssertEqual(visible.height, bounds.height, accuracy: 2,
                       "The preview fills the window's height", file: file, line: line)
        XCTAssertTrue(bounds.contains(shutter.frame), "The shutter remains on screen", file: file, line: line)
    }

    private func tapShutter(_ shutter: XCUIElement) {
        // Native controls over WebKit can report false AX hit-testing.
        shutter.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func waitToClose(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let didClose = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [didClose], timeout: 5), .completed, file: file, line: line)
    }
}
