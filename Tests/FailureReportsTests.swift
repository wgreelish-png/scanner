import XCTest
import SwiftUI
@testable import CardShowScanner

@MainActor final class FailureReportsTests: XCTestCase {
    private final class Clock {
        var seconds: TimeInterval = 0
        var date: Date { Date(timeIntervalSinceReferenceDate: 1_000_000 + seconds) }
    }

    @MainActor private final class Fixture {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = UUID().uuidString
        let clock = Clock()
        let defaults: UserDefaults
        let log: DiagnosticLog
        let scene: AppSceneDiagnostics
        var pending: URL { folder.appendingPathComponent("Queue/pending.json") }
        var saved: URL { folder.appendingPathComponent("active.json") }

        init() {
            defaults = UserDefaults(suiteName: name)!
            log = DiagnosticLog(directory: folder.appendingPathComponent("Local"), defaults: defaults)
            scene = AppSceneDiagnostics(log: log)
        }

        func open(host: String? = "feedback.example.test") -> FailureReports {
            let service = FeedbackService(endpoint: FeedbackService.endpoint(forHost: host),
                                          deliver: { _ in throw FeedbackTransportError.offline })
            return FailureReports(directory: folder, defaults: defaults, service: service,
                                  uptime: { [clock] in clock.seconds }, now: { [clock] in clock.date })
        }

        func reports() throws -> [FeedbackSubmission] {
            guard FileManager.default.fileExists(atPath: pending.path) else { return [] }
            return try JSONDecoder().decode([FeedbackRecord].self, from: Data(contentsOf: pending)).map(\.submission)
        }

        func clean() {
            log.setForeground(false)
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder)
        }
    }

    func testCleanWindowExpiresWithoutSubmissionAndMinute31StillHasRecentContext() throws {
        let f = Fixture()
        defer { f.clean() }
        let reports = f.open()
        f.log.attach(reports)
        f.scene.record(.active)
        XCTAssertFalse(reports.isEnabled)
        f.log.record("persistence.failed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.saved.path))
        reports.setEnabled(true)
        f.log.record("web.load_started", ["game": "pokemon"])
        f.clock.seconds = 60
        f.log.record("web.load_started", ["game": "yugioh"])
        f.clock.seconds = 1_800
        f.log.record("health.sample", ["thermal_level": "nominal"])
        XCTAssertTrue(try f.reports().isEmpty)
        XCTAssertFalse(try String(contentsOf: f.saved, encoding: .utf8).contains("pokemon"))
        f.clock.seconds += 1
        f.log.record("web.startup_failed", ["stage": "pack", "reason": "TypeError"])
        f.log.record("web.startup_failed", ["stage": "pack"])
        let records = try f.reports()
        XCTAssertEqual(records.count, 1)
        let report = try XCTUnwrap(records.first)
        let log = try XCTUnwrap(report.diagnostics)
        XCTAssertNil(report.screenshot)
        XCTAssertEqual(report.kind, .bug)
        XCTAssertTrue(log.contains("-1741s web.load_started game=yugioh"))
        XCTAssertTrue(log.contains("-0s web.startup_failed reason=TypeError stage=pack"))
        XCTAssertFalse(log.contains("pokemon"))
        XCTAssertFalse(log.contains("persistence.failed"))
        f.clock.seconds += 60
        f.log.record("web.startup_failed", ["stage": "index"])
        XCTAssertEqual(try f.reports().count, 2)
    }

    func testLockBackgroundAndRelaunchPauseWithoutUploadingOrLosingPriorUse() throws {
        let f = Fixture()
        defer { f.clean() }
        f.log.attach(f.open())
        f.log.failureReports?.setEnabled(true)
        f.scene.record(.active)
        f.log.record("web.load_started", ["game": "magic"])
        f.clock.seconds += 720
        f.scene.record(.inactive)
        f.clock.seconds += 86_400
        f.log.record("web.process_terminated")
        f.scene.record(.background)
        f.clock.seconds += 200
        f.scene.record(.active)
        f.scene.record(.active)
        f.clock.seconds += 600
        f.scene.record(.inactive)
        f.scene.record(.background)
        f.clock.seconds += 86_400
        let reopened = f.open()
        f.log.attach(reopened)
        XCTAssertTrue(reopened.isEnabled)
        f.scene.record(.active)
        f.clock.seconds += 479
        XCTAssertTrue(try f.reports().isEmpty)
        f.log.record("scanner.local_load_failed")
        let report = try XCTUnwrap(f.reports().first?.diagnostics)
        XCTAssertTrue(report.contains("-1799s web.load_started game=magic"))
        XCTAssertFalse(report.contains("process_terminated"))
        f.clock.seconds += 1
        f.log.record("database.auto_check_failed", ["game": "tcgp_2"])
        let second = try XCTUnwrap(f.reports().last?.diagnostics)
        XCTAssertFalse(second.contains("game=magic"))
        XCTAssertTrue(second.contains("database.auto_check_failed game=tcgp_2"))
    }

    func testExpectedOutcomesNeverSendAndNoArbitraryDataIsShared() throws {
        let f = Fixture()
        defer { f.clean() }
        let reports = f.open()
        f.log.attach(reports)
        reports.setEnabled(true)
        f.scene.record(.active)
        for event in ["web.load_failed", "web.navigation_failed", "scanner.local_recovered",
                      "web.pack_cache_warning", "scanner.photo_state", "web.scan_issue",
                      "pricing.failed", "recognition.result", "health.os_report", "secret.failed"] {
            f.log.record(event, ["phase": "failed", "reason": "SECRET", "health_report_kind": "crash"])
        }
        for reason in ["NotAllowedError", "AbortError", "SecurityError"] {
            f.log.record("web.startup_failed", ["reason": reason])
        }
        f.log.failure("scanner.local_start_failed", URLError(.cancelled))
        XCTAssertTrue(try f.reports().isEmpty)
        f.log.record("activity.screen", ["activity_screen": "scanner", "card_count": "3456"])
        f.log.record("web.load_started", ["game": "SECRET", "code": "SECRET", "source": "SECRET"])
        f.log.record("persistence.failed", ["stage": "SECRET", "reason": "SECRET", "domain": "SECRET",
                                            "episode": UUID().uuidString, "code": "101", "body": "SECRET"])
        f.log.record("list.delete_failed")
        let records = try f.reports()
        XCTAssertEqual(records.count, 1)
        let attachment = try XCTUnwrap(records.first?.diagnostics)
        XCTAssertTrue(attachment.contains("activity_screen=scanner"))
        XCTAssertTrue(attachment.contains("persistence.failed code=101"))
        for value in ["SECRET", "secret.failed", "episode", "card_count", "3456", "health.os_report", "NotAllowedError"] {
            XCTAssertFalse(attachment.contains(value), value)
        }
    }

    func testChangingProfileClearingAndOptingOutCannotReplayEarlierEvents() throws {
        let a = Fixture(), b = Fixture()
        defer { a.clean(); b.clean() }
        let first = a.open(), second = b.open()
        a.log.attach(first)
        a.scene.record(.active)
        first.setEnabled(true)
        a.log.record("web.load_started", ["game": "pokemon"])
        a.log.attach(second)
        a.log.record("budget.save_failed")
        XCTAssertTrue(try a.reports().isEmpty)
        XCTAssertTrue(try b.reports().isEmpty)
        second.setEnabled(true)
        a.log.record("web.process_terminated")
        XCTAssertFalse(try XCTUnwrap(b.reports().first?.diagnostics).contains("pokemon"))
        try a.log.clear()
        XCTAssertTrue(try b.reports().isEmpty)
        XCTAssertTrue(second.isEnabled)
        a.log.record("web.injection_failed")
        XCTAssertFalse(try XCTUnwrap(b.reports().first?.diagnostics).contains("process_terminated"))
        a.log.setRecordingEnabled(false)
        XCTAssertFalse(second.isEnabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.saved.path))
        XCTAssertTrue(try b.reports().isEmpty)
        a.log.setRecordingEnabled(true)
        a.log.record("persistence.failed")
        XCTAssertTrue(try b.reports().isEmpty)
        XCTAssertFalse(b.open().isEnabled)
        XCTAssertFalse(a.open(host: "replacement.example.test").isEnabled)
        let missing = b.open(host: nil)
        missing.setEnabled(true)
        XCTAssertFalse(missing.isEnabled)
        XCTAssertFalse(missing.isAvailable)
    }

    func testOnlyConfirmedCrashInPriorActiveIntervalIncludesPreRelaunchEvents() throws {
        let f = Fixture()
        defer { f.clean() }
        let prior = f.open()
        prior.setEnabled(true)
        prior.setForeground(true)
        let start = f.clock.date
        f.clock.seconds = 30
        prior.record("web.load_started", ["game": "yugioh"])
        f.clock.seconds = 600
        let relaunched = f.open()
        relaunched.setForeground(true)
        relaunched.record("web.load_started", ["game": "magic"])
        XCTAssertTrue(try f.reports().isEmpty, "An interrupted launch alone is not a crash")
        func payload(_ begin: Date, _ end: Date, crashes: Int = 1) throws -> DeviceMetricReport {
            try XCTUnwrap(DeviceMetricReport(begin: begin, end: end, crashes: crashes, hangs: 1,
                                             cpuExceptions: 0, diskWriteExceptions: 0))
        }
        let end = start.addingTimeInterval(35)
        relaunched.confirmCrash(try payload(start, end, crashes: 0))
        relaunched.confirmCrash(try payload(start.addingTimeInterval(-50), end))
        relaunched.confirmCrash(try payload(start, f.clock.date))
        XCTAssertTrue(try f.reports().isEmpty)
        relaunched.confirmCrash(try payload(start, end))
        relaunched.confirmCrash(try payload(start, end))
        let records = try f.reports()
        XCTAssertEqual(records.count, 1)
        let log = try XCTUnwrap(records.first?.diagnostics)
        XCTAssertTrue(log.contains("-5s web.load_started game=yugioh"))
        XCTAssertTrue(log.contains("app.crash"))
        XCTAssertFalse(log.contains("magic"))
        relaunched.setForeground(false)
    }

    func testStartupStorageFailureWaitsForActivationAndRequiresPriorConsent() throws {
        let f = Fixture()
        defer { f.clean() }
        let reports = f.open()
        f.log.attach(reports)
        f.log.record("storage.open_failed")
        reports.setEnabled(true)
        f.scene.record(.active)
        XCTAssertTrue(try f.reports().isEmpty)
        f.scene.record(.inactive)
        f.log.attach(f.open())
        f.log.record("storage.open_failed")
        XCTAssertTrue(try f.reports().isEmpty)
        f.scene.record(.active)
        XCTAssertTrue(try XCTUnwrap(f.reports().first?.diagnostics).contains("storage.open_failed"))
    }

    func testBusyWindowKeepsCompleteRecentEventsWithinWorkerLimit() {
        var trail = FailureTrail()
        for n in 1...2_000 {
            trail.advance(by: 0.5)
            _ = trail.append("health.sample", ["native_memory_mb": String(n), "thermal_level": "fair"])
        }
        XCTAssertTrue(trail.append("web.startup_failed", ["stage": "pack"]))
        let text = trail.attachment(through: trail.elapsed)
        XCTAssertLessThanOrEqual(text.utf8.count, 16_000)
        XCTAssertTrue(text.contains("sampled"))
        XCTAssertTrue(text.contains("native_memory_mb=2000"))
        XCTAssertTrue(text.hasSuffix("-0s web.startup_failed stage=pack"))
        trail.advance(by: 1_800)
        XCTAssertFalse(trail.attachment(through: trail.elapsed).contains("web.startup_failed"))
    }
}
