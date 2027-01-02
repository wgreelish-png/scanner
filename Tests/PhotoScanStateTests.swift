import XCTest
import WebKit
@testable import CardShowScanner

final class PhotoScanStateTests: XCTestCase {
    func testFramingGuideUsesTheFreePreviewAndSuppressesTinyTargets() throws {
        // Caller measures the space between the lens selector and camera dock,
        // independently of the full WebKit video surface.
        for size in [CGSize(width: 375, height: 335), CGSize(width: 393, height: 380),
                     CGSize(width: 440, height: 452), CGSize(width: 320, height: 218)] {
            let bounds = try XCTUnwrap(ScannerFramingGuide.bounds(in: size))
            XCTAssertEqual(bounds.midX, size.width / 2)
            XCTAssertEqual(bounds.midY, size.height / 2)
            XCTAssertGreaterThan(bounds.width, size.width * 0.90)
            XCTAssertGreaterThan(bounds.height, size.height * 0.90)
            XCTAssertTrue(CGRect(origin: .zero, size: size).contains(bounds))
        }
        XCTAssertNil(ScannerFramingGuide.bounds(in: CGSize(width: 375, height: 86)))
        XCTAssertNil(ScannerFramingGuide.bounds(in: .zero))
    }

    func testCameraDiscoveryKeepsOnlyUnambiguousLocalizedNamesOnEachSide() {
        let labels = ScannerPhotoCameraPreference.distinctLabels(
            rear: ["", "Hauptkamera", "Hauptkamera", "Gemeinsam", "Ultraweitwinkel"],
            front: ["Gemeinsam", "前面カメラ", "", "前面カメラ"])
        XCTAssertEqual(labels[.rear], ["Hauptkamera", "Ultraweitwinkel"])
        XCTAssertEqual(labels[.front], ["前面カメラ"])
    }

    func testPhotoLensPreferenceUsesMacroOnlyWhenItCanFocusMateriallyCloserThanThePrimaryLens() {
        typealias Camera = ScannerPhotoCameraPreference
        let wideLabel = "Appareil photo « Grand-angle »"
        let ultraLabel = "極超広角"
        func lens(_ name: String, _ distance: Int, _ focus: Camera.Focus = .continuous) -> Camera.Lens {
            Camera.Lens(label: name, focus: focus, minimumFocusDistanceMM: distance)
        }
        let cases: [(String, Camera.Lens?, Camera.Lens?, String?)] = [
            ("camera unavailable", nil, nil, nil),
            ("regular wide only", lens(wideLabel, 100), nil, wideLabel),
            ("wide focuses at card distance", lens(wideLabel, 150), lens(ultraLabel, 20), wideLabel),
            ("unknown wide distance", lens(wideLabel, -1), lens(ultraLabel, 20), wideLabel),
            ("unknown ultra-wide distance", lens(wideLabel, 220), lens(ultraLabel, -1), wideLabel),
            ("zero reported distance", lens(wideLabel, 220), lens(ultraLabel, 0), wideLabel),
            ("fixed-focus ultra-wide", lens(wideLabel, 210), lens(ultraLabel, 20, .fixed), wideLabel),
            ("single-focus ultra-wide", lens(wideLabel, 210), lens(ultraLabel, 20, .auto), wideLabel),
            ("both too far away", lens(wideLabel, 300), lens(ultraLabel, 180), wideLabel),
            ("nearly equal distances", lens(wideLabel, 155), lens(ultraLabel, 145), wideLabel),
            ("long-focus wide and macro", lens(wideLabel, 220), lens(ultraLabel, 20), ultraLabel),
            ("qualified macro boundary", lens(wideLabel, 200), lens(ultraLabel, 150), ultraLabel),
            ("wide single autofocus", lens(wideLabel, -1, .auto), nil, wideLabel),
            ("only fixed-focus cameras", lens(wideLabel, -1, .fixed), lens(ultraLabel, -1, .fixed), nil),
            ("empty WebKit hint", lens("", 100), nil, nil),
            ("unmatchable macro", lens(wideLabel, 210), lens("", 20), wideLabel)
        ]
        for (scenario, wide, ultraWide, expected) in cases {
            XCTAssertEqual(Camera.preferredLabel(wide: wide, ultraWide: ultraWide), expected, scenario)
        }
    }

    private func wire(_ state: Any, kind: String = "photoState") throws -> TCGBridgeEnvelope {
        try JSONDecoder().decode(TCGBridgeEnvelope.self, from: JSONSerialization.data(withJSONObject: [
            "nonce": "photo-test", "kind": kind, "photoState": state,
            "message": "PRIVATE_CARD_NAME", "capturedImageBase64": "PRIVATE_IMAGE"
        ]))
    }

    func testPhotoStateDecodesOnlyTypedScalarStatesFromItsOwnChannel() throws {
        for state in PhotoScanState.allCases {
            let envelope = try wire(state.rawValue)
            XCTAssertEqual(PhotoScanState.validated(envelope), state)
            XCTAssertNil(ScannerDiagnosticRecord.validated(envelope), "Photo UI messages cannot become arbitrary log fields")
            XCTAssertNil(PhotoScanState.validated(try wire(state.rawValue, kind: "status")))
            XCTAssertNil(PhotoScanState.validated(try wire(state.rawValue, kind: "scan")))
        }
        for invalid in ["PRIVATE_CARD", "capturing", "READY", "", " ready "] {
            XCTAssertNil(PhotoScanState.validated(try wire(invalid)))
        }
        XCTAssertThrowsError(try wire(7))
        XCTAssertThrowsError(try wire(["state": "ready"]))
    }

    func testCaptureRequiresAcknowledgedFramingAndRetakeRequiresACompletedOrFailedPhoto() {
        for state in PhotoScanState.allCases {
            XCTAssertEqual(allowed(state), state == .framing)
            XCTAssertEqual(allowed(state, retake: true), [.ready, .noMatch, .failed].contains(state))
        }
        XCTAssertFalse(allowed(.framing, mode: .live))
        XCTAssertFalse(allowed(.ready, retake: true, mode: .live))
    }

    func testInactiveManualBackgroundCriticalAndUnreadyDocumentEachBlockPhotoCommands() {
        for retake in [false, true] {
            let state: PhotoScanState = retake ? .ready : .framing
            XCTAssertTrue(allowed(state, retake: retake))
            XCTAssertFalse(allowed(state, retake: retake, active: false))
            XCTAssertFalse(allowed(state, retake: retake, foreground: false))
            XCTAssertFalse(allowed(state, retake: retake, manual: true))
            XCTAssertFalse(allowed(state, retake: retake, cooling: true))
            XCTAssertFalse(allowed(state, retake: retake, documentReady: false))
        }
    }

    private func allowed(_ state: PhotoScanState, retake: Bool = false, mode: ScannerCaptureMode = .photo,
                         active: Bool = true, foreground: Bool = true, manual: Bool = false,
                         cooling: Bool = false, documentReady: Bool = true) -> Bool {
        ScannerPhotoCommandPolicy.allows(mode: mode, state: state, retake: retake,
            active: active, foreground: foreground, manual: manual, cooling: cooling, documentReady: documentReady)
    }
}

@MainActor final class PhotoScanProviderPreferenceTests: XCTestCase {
    #if DEBUG
    func testFailureFollowsCurrentCameraUntilRetryAndIgnoresOtherSideOrMode() throws {
        let provider = TCGTrackingScannerProvider()
        provider.usesPhotoLayoutFixture = true
        defer { provider.stop() }
        XCTAssertTrue(provider.setCaptureMode(.photo))
        provider.start(game: "Pokémon")
        func fail(_ reason: String, side: String = "environment", mode: String = "photo") throws {
            let data = try JSONSerialization.data(withJSONObject: [
                "nonce": "test", "kind": "cameraEvent", "cameraAction": "unavailable",
                "requestedFacing": side, "detectedFacing": "unknown", "captureMode": mode, "cameraFailure": reason])
            provider.receivePreviewEvent(try JSONDecoder().decode(TCGBridgeEnvelope.self, from: data))
        }
        try fail("constraints")
        XCTAssertEqual(provider.cameraFailure, .constraints)
        try fail("busy", side: "user")
        try fail("not_found", mode: "live")
        XCTAssertEqual(provider.cameraFailure, .constraints)
        try fail("private lens name")
        XCTAssertEqual(provider.cameraFailure, .unknown)
        XCTAssertTrue(provider.selectCamera(.rear) { provider.stop() })
        XCTAssertNil(provider.cameraFailure)
    }

    func testPreviewHintsAreAdvisoryAndRetireWithTheCamera() throws {
        let provider = TCGTrackingScannerProvider()
        provider.usesPhotoLayoutFixture = true
        defer { provider.stop() }
        provider.setCaptureMode(.photo)
        provider.start(game: "Pokémon")
        func send(_ quality: String) throws {
            let data = try JSONSerialization.data(withJSONObject: [
                "nonce": "test", "kind": "preview", "quality": quality])
            provider.receivePreviewEvent(try JSONDecoder().decode(TCGBridgeEnvelope.self, from: data))
        }
        XCTAssertTrue(provider.canRefocus)
        try send("steady")
        XCTAssertEqual(provider.previewQuality, .steady)
        XCTAssertTrue(provider.canCapturePhoto)
        try send("unsupported_quality")
        XCTAssertEqual(provider.previewQuality, .steady)
        try send("clear")
        XCTAssertEqual(provider.previewQuality, .clear)
        provider.refocusCamera()
        XCTAssertNotNil(provider.focusNotice)
        XCTAssertTrue(provider.canCapturePhoto)
        provider.suspendForManualSearch()
        try send("clear")
        XCTAssertEqual(provider.previewQuality, .unknown)
        XCTAssertNil(provider.focusNotice)
        XCTAssertFalse(provider.canRefocus)
        provider.resumeAfterManualSearch()
        XCTAssertTrue(provider.canRefocus)
        provider.synchronizePhotoState(.processing)
        try send("clear")
        XCTAssertFalse(provider.canRefocus)
        XCTAssertEqual(provider.previewQuality, .unknown)
    }

    func testCameraSelectionIsLocalToOneScannerAndCannotInterruptPhotoReview() {
        let provider = TCGTrackingScannerProvider()
        provider.usesPhotoLayoutFixture = true
        defer { provider.stop() }
        XCTAssertEqual(provider.cameraFacing, .rear)
        XCTAssertFalse(provider.selectCamera(.front) { XCTFail("Stopped scanner must not restart") })
        XCTAssertTrue(provider.setCaptureMode(.photo))
        provider.start(game: "Pokémon")
        func restart() {
            provider.stop()
            provider.preparePhotoRetry()
            provider.start(game: "Pokémon")
        }
        XCTAssertTrue(provider.selectCamera(.front, restart: restart))
        XCTAssertEqual(provider.cameraFacing, .front)
        XCTAssertEqual(provider.photoState, .framing)
        provider.suspendForManualSearch()
        XCTAssertFalse(provider.selectCamera(.rear, restart: restart))
        provider.resumeAfterManualSearch()
        XCTAssertTrue(provider.canSelectCamera)
        provider.synchronizePhotoState(.processing)
        XCTAssertFalse(provider.selectCamera(.rear, restart: restart))
        provider.synchronizePhotoState(.ready)
        XCTAssertFalse(provider.selectCamera(.rear, restart: restart))
        provider.prepareNextPhoto()
        XCTAssertEqual(provider.cameraFacing, .front)
        XCTAssertEqual(TCGTrackingScannerProvider().cameraFacing, .rear)
        XCTAssertTrue(provider.selectCamera(.rear, restart: restart))
        XCTAssertTrue(provider.selectCamera(.rear, restart: restart))
        XCTAssertEqual(provider.cameraFacing, .rear)
    }
    #endif

    func testCameraPlaybackUsesTheScannerWindow() {
        let configuration = TCGTrackingScannerProvider().webView.configuration
        XCTAssertTrue(configuration.allowsInlineMediaPlayback)
        XCTAssertFalse(configuration.allowsPictureInPictureMediaPlayback)
    }

    func testDiscardedPhotoCanRequestFramingBeforeDismissalAndWaitsForAcknowledgement() {
        let provider = TCGTrackingScannerProvider()
        let model = ScannerViewModel(provider: provider, pricing: StockCountPricing())
        XCTAssertTrue(provider.setCaptureMode(.photo))
        provider.synchronizePhotoState(.processing)
        provider.synchronizePhotoState(.ready)
        let cards = MockScannerProvider.samples(game: "Pokémon", index: 0)
        model.receive(ScanResult(id: UUID(), candidates: cards, accepted: true, same: false))
        XCTAssertNotNil(model.selected)

        model.scanNextCard()
        XCTAssertNil(model.selected)
        XCTAssertEqual(provider.photoState, .ready, "Releasing the model selection alone does not start capture")

        provider.prepareNextPhoto()
        XCTAssertEqual(provider.photoState, .off, "The shutter waits for the bridge to acknowledge framing")
        provider.synchronizePhotoState(.ready)
        XCTAssertEqual(provider.photoState, .off, "An old result cannot replace a pending camera preview")
        provider.synchronizePhotoState(.framing)
        XCTAssertEqual(provider.photoState, .framing)

        provider.prepareNextPhoto()
        XCTAssertEqual(provider.photoState, .framing, "A duplicate dismissal leaves the preview ready")
    }

    func testRestoredReviewFencesAFramingAcknowledgementUntilItCloses() {
        let provider = TCGTrackingScannerProvider()
        XCTAssertTrue(provider.setCaptureMode(.photo))
        provider.synchronizePhotoState(.framing)
        provider.synchronizePhotoState(.processing)
        provider.synchronizePhotoState(.ready)
        provider.prepareNextPhoto()
        XCTAssertEqual(provider.photoState, .off)

        provider.holdRestoredPhotoReview()
        provider.synchronizePhotoState(.framing)
        XCTAssertEqual(provider.photoState, .ready)

        provider.prepareNextPhoto()
        provider.synchronizePhotoState(.framing)
        XCTAssertEqual(provider.photoState, .framing)
    }

    func testModeSelectionSurvivesProviderStopWithoutMakingAnUnreadyShutterAvailable() {
        let provider = TCGTrackingScannerProvider()
        XCTAssertEqual(provider.captureMode, .live); XCTAssertEqual(provider.photoState, .off)
        XCTAssertTrue(provider.setCaptureMode(.photo))
        XCTAssertEqual(provider.captureMode, .photo); XCTAssertEqual(provider.photoState, .off)
        XCTAssertFalse(provider.canCapturePhoto); XCTAssertFalse(provider.canRetakePhoto)
        provider.capturePhoto(); provider.retakePhoto()
        XCTAssertEqual(provider.photoState, .off, "Commands cannot run before a trusted ready document and framing acknowledgement")
        provider.stop()
        XCTAssertEqual(provider.captureMode, .photo)
        XCTAssertFalse(provider.canCapturePhoto); XCTAssertFalse(provider.canRetakePhoto)
        XCTAssertTrue(provider.setCaptureMode(.live))
        XCTAssertEqual(provider.captureMode, .live); XCTAssertEqual(provider.photoState, .off)
    }
}
