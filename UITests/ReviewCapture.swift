import XCTest

private struct ReviewFinding: Encodable {
    let kind: String
    let message: String
}

private struct ReviewScreen: Encodable {
    let slug: String
    let title: String
    let issues: [ReviewFinding]
}

// XCTest's asynchronous teardown block is Sendable. Keep the case and the
// fixture app on the main actor, without retaining the case through its block.
@MainActor
private final class ReviewTeardown {
    private weak var test: XCTestCase?
    private let app: XCUIApplication

    init(test: XCTestCase, app: XCUIApplication) {
        self.test = test
        self.app = app
    }

    func finish() {
        defer { app.terminate() }
        guard let test, let run = test.testRun, run.totalFailureCount > 0,
              app.state == .runningForeground else { return }

        // XCTest names can be "-[Module.Suite testName]" or "Suite.testName()".
        let parts = test.name.split { !$0.isLetter && !$0.isNumber && $0 != "_" }
        guard let suite = parts.dropLast().last, let method = parts.last, method.hasPrefix("test"),
              ["ReviewWorkflowUITests", "ReviewSellerUITests", "ReviewExplorerUITests", "ReviewShowUITests"]
                .contains(String(suite)) else { return }

        let data = app.screenshot().pngRepresentation
        guard app.state == .runningForeground else { return }
        let image = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        image.name = "pokeden-failure-\(suite).\(method).png"
        image.lifetime = .keepAlways
        test.add(image)
    }
}

extension XCTestCase {
    @MainActor
    func singlePhotoFixture() throws -> String {
        // Reuse the real crop in pocket five. Only this individual scan is
        // passed to the app, so no binder state can reach the single shutter.
        let root = try XCTUnwrap(Bundle(for: type(of: self)).resourceURL)
        let data = try Data(contentsOf: root.appendingPathComponent("Fixtures/BinderPhotos/mixed.replay.json"))
        let page = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let cards = try XCTUnwrap(page["cards"] as? [[String: Any]])
        let card = try XCTUnwrap(cards.dropFirst(4).first)
        let encoded = try JSONSerialization.data(withJSONObject: card)
        return try XCTUnwrap(String(data: encoded, encoding: .utf8))
    }

    /// Each route starts in an isolated test fixture. Never log in or send a report.
    @MainActor
    func reviewLaunch(_ arguments: [String], binderReplay: String? = nil, singlePhotoReplay: String? = nil,
                      websiteLocationsFixture: String? = nil) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        // Isolate profile preferences and queues even when both appearances share one simulator.
        app.launchEnvironment["SCANNER_SETUP_TEST_PROFILE"] = UUID().uuidString
        app.launchEnvironment["POKEDEN_BINDER_REPLAY"] = binderReplay
        app.launchEnvironment["POKEDEN_SINGLE_PHOTO_REPLAY"] = singlePhotoReplay
        app.launchEnvironment["SCANNER_WEBSITE_LOCATIONS_FIXTURE"] = websiteLocationsFixture
        app.launchArguments = ["-autoDatabaseUpdates", "NO", "-betaAutomaticIPAllowlist", "NO",
                               "--uitest-beta-setup", "--uitest-disable-printer-auto-connect"] + arguments
        app.launch()
        let teardown = ReviewTeardown(test: self, app: app)
        addTeardownBlock { await teardown.finish() }
        return app
    }

    /// Capture first so XCTest's audit overlays cannot appear in the gallery.
    /// Keep audit findings for human review. Navigation and missing captures still fail CI.
    @MainActor
    func reviewCapture(_ app: XCUIApplication, _ slug: String, _ title: String) {
        guard app.state == .runningForeground else {
            XCTFail("App left the foreground before \(slug)")
            return
        }
        print("PokeDen review \(slug) capture")
        let image = XCTAttachment(data: XCUIScreen.main.screenshot().pngRepresentation,
                                  uniformTypeIdentifier: "public.png")
        image.name = "pokeden-\(slug).png"
        image.lifetime = .keepAlways
        add(image)

        let findings = reviewFindings(app, slug)
        do {
            let data = try JSONEncoder().encode(ReviewScreen(slug: slug, title: title, issues: findings))
            let metadata = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
            metadata.name = "pokeden-\(slug).json"
            metadata.lifetime = .keepAlways
            add(metadata)
            print("PokeDen review \(slug) saved")
        } catch {
            XCTFail("Couldn't save review details for \(slug)")
        }
    }

    @MainActor
    private func reviewFindings(_ app: XCUIApplication, _ slug: String) -> [ReviewFinding] {
        // Xcode forwards TEST_RUNNER_ variables to the UI test process.
        if ProcessInfo.processInfo.environment["POKEDEN_REVIEW_SKIP_AUDITS"] == "1" {
            return []
        }
        print("PokeDen review \(slug) audit")
        var findings = [ReviewFinding]()
        do {
            try app.performAccessibilityAudit(for: [.textClipped, .hitRegion, .contrast]) { issue in
                let kind: String
                switch issue.auditType {
                case .textClipped: kind = "Clipped text"
                case .hitRegion: kind = "Tap target"
                case .contrast: kind = "Contrast"
                default: kind = "Accessibility"
                }
                let identifier = issue.element?.identifier ?? ""
                let detail = identifier.isEmpty ? issue.compactDescription : "\(issue.compactDescription) · \(identifier)"
                findings.append(ReviewFinding(kind: kind, message: detail))
                return true
            }
        } catch {
            findings.append(ReviewFinding(kind: "Audit unavailable", message: error.localizedDescription))
        }
        return findings
    }
}
