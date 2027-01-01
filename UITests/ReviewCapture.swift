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

extension XCTestCase {
    /// Each route starts in a synthetic test fixture. Never log in or send a report.
    @MainActor
    func reviewLaunch(_ arguments: [String], binderReplay: String? = nil) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        if let path = ProcessInfo.processInfo.environment["DYLD_FALLBACK_LIBRARY_PATH"] {
            app.launchEnvironment["DYLD_FALLBACK_LIBRARY_PATH"] = path
        }
        // Isolate profile preferences and queues even when both appearances share one simulator.
        app.launchEnvironment["SCANNER_SETUP_TEST_PROFILE"] = UUID().uuidString
        app.launchEnvironment["POKEDEN_BINDER_REPLAY"] = binderReplay
        app.launchArguments = ["-autoDatabaseUpdates", "NO", "-betaAutomaticIPAllowlist", "NO",
                               "--uitest-beta-setup", "--uitest-disable-printer-auto-connect"] + arguments
        app.launch()
        addTeardownBlock { await MainActor.run { app.terminate() } }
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
