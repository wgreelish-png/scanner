import XCTest
@testable import CardShowScanner

final class BetaFeedbackTests: XCTestCase {
    func testSummaryUsesOnlyEnteredNotesAndVersionInformationByDefault() throws {
        var draft = BetaFeedbackDraft()
        draft.area = .inventory
        draft.observed = "  A row disappears  "
        let report = try draft.report(version: "1.0", build: "142", os: "18.4") {
            XCTFail("Preparing feedback without consent must not export diagnostics")
            return "unused"
        }
        XCTAssertNil(report.diagnostics)
        XCTAssertEqual(report.text, report.summary)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, "PokeDen Collectibles")
        XCTAssertTrue(report.summary.hasPrefix("PokeDen Collectibles beta feedback\n"))
        XCTAssertTrue(report.summary.contains("Version 1.0 (142) · iOS 18.4"))
        XCTAssertTrue(report.summary.contains("Area: Show inventory"))
        XCTAssertTrue(report.summary.hasSuffix("What happened\nA row disappears"))
        XCTAssertFalse(report.summary.contains("What I expected"))
    }

    func testExplicitConsentAddsThePreviewedLogToTheSharedFileOnly() throws {
        var draft = BetaFeedbackDraft()
        draft.observed = "Cache does not open"
        draft.steps = "Open Scanner Database"
        draft.includeDiagnostics = true
        var exports = 0
        let log = #"{"event":"diagnostics.environment"}"# + "\n"
        let report = try draft.report(version: "1.0", build: "142", os: "17.0") {
            exports += 1
            return log
        }
        XCTAssertEqual(exports, 1)
        XCTAssertEqual(report.diagnostics, log)
        XCTAssertFalse(report.summary.contains(log))
        XCTAssertEqual(report.text, report.summary + "\n\nDiagnostic log\n" + log)
        XCTAssertThrowsError(try draft.report(version: "1", build: "1", os: "17") {
            throw CocoaError(.fileReadNoPermission)
        })
    }

    func testCommonPastedSecretsAreRemovedFromEveryNotesField() throws {
        var draft = BetaFeedbackDraft()
        draft.observed = "Tapped Connect\nX-Api-Key: sensitive-one\nThen saw a spinner"
        draft.expected = "Contact person@example.test at https://private.example.test/path?key=short"
        draft.steps = "Authorization: Bearer sensitive-two\npassword=private word\nabcdefghijklmnopqrstuvwxyz0123456789"
        let report = try draft.report(version: "1", build: "1", os: "17") { "" }
        for fragment in ["sensitive-one", "sensitive-two", "person@", "private.example", "private word", "abcdefghijklmnopqrstuvwxyz0123456789"] {
            XCTAssertFalse(report.text.contains(fragment))
        }
        XCTAssertTrue(report.summary.contains("Tapped Connect\n[redacted]\nThen saw a spinner"))
        XCTAssertTrue(report.summary.contains("Steps to reproduce"))
    }

    func testEmptyDescriptionDoesNotCreateDiagnostics() {
        var draft = BetaFeedbackDraft()
        draft.observed = "  \n "
        draft.includeDiagnostics = true
        XCTAssertFalse(draft.canPreview)
        XCTAssertThrowsError(try draft.report(version: "1", build: "1", os: "17") {
            XCTFail("An invalid draft must not export diagnostics")
            return ""
        })
    }
}
