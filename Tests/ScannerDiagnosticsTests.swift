import XCTest
import UniformTypeIdentifiers
import SwiftUI
@testable import CardShowScanner

@MainActor final class ScannerDiagnosticsTests: XCTestCase {
    func testAppRootSceneTransitionsAreDeduplicatedAndRespectRecordingOptOut() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "AppRootSceneDiagnostics." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "diagnosticsEnabled")
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        let scene = AppSceneDiagnostics(log: log)
        scene.record(.active); scene.record(.active)
        scene.record(.inactive); scene.record(.inactive)
        scene.record(.background); scene.record(.background)
        defaults.set(false, forKey: "diagnosticsEnabled")
        scene.record(.active)
        defaults.set(true, forKey: "diagnosticsEnabled")
        scene.record(.active); scene.record(.active)
        let file = try log.exportForCopy()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let rows = try diagnosticRows(String(contentsOf: file, encoding: .utf8)).filter { $0["event"] as? String == "app.scene" }
        XCTAssertEqual(rows.compactMap { ($0["fields"] as? [String: String])?["phase"] },
            ["active", "inactive", "background", "active"])
        XCTAssertTrue(rows.allSatisfy { ($0["fields"] as? [String: String])?.count == 1 })
    }

    func testFileForCopyIncludesEnvironmentAndSanitizedEvents() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "DiagnosticFileCopy." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        let safe = ["method": "direct", "phase": "research_product", "code": "403", "reason": "access_denied"]
        log.record("research.lookup_failed", safe.merging([
            "cookie": "PRIVATE_COOKIE", "api_key": "PRIVATE_KEY", "body": "PRIVATE_RESPONSE",
            "url": "https://private.example", "mean_luma": "PRIVATE_VALUE"
        ]) { _, value in value })

        let file = try log.exportForCopy()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        XCTAssertTrue(file.isFileURL)
        XCTAssertEqual(file.lastPathComponent, "CardShowScanner-diagnostics.jsonl")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("PRIVATE_"))
        XCTAssertFalse(text.contains("private.example"))
        let rows = try diagnosticRows(text)
        XCTAssertEqual(rows.compactMap { $0["event"] as? String },
                       ["diagnostics.environment", "research.lookup_failed", "diagnostics.copy"])
        let header = try XCTUnwrap(rows.first)
        XCTAssertEqual(header["schema"] as? Int, 1)
        for key in ["app_version", "build", "revision", "os", "time"] {
            XCTAssertFalse(try XCTUnwrap(header[key] as? String).isEmpty, "Missing environment field: \(key)")
        }
        let timestamp = ISO8601DateFormatter()
        timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for row in rows {
            let value = try XCTUnwrap(row["time"] as? String)
            XCTAssertNotNil(value.range(of: #"\.[0-9]{3}Z$"#, options: .regularExpression))
            XCTAssertNotNil(timestamp.date(from: value), "Diagnostic timestamps include milliseconds for stage correlation")
        }
        XCTAssertEqual(rows[1]["fields"] as? [String: String], safe)
        XCTAssertEqual(rows[2]["fields"] as? [String: String], [:])
    }

    func testFileForCopyWhileRecordingDisabledKeepsHeaderAndPreviousCurrentOrderWithoutChangingSavedLogs() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "DisabledDiagnosticFileCopy." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "diagnosticsEnabled")
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        XCTAssertFalse(log.enabled)
        let emptyFile = try log.exportForCopy()
        defer { try? FileManager.default.removeItem(at: emptyFile.deletingLastPathComponent()) }
        let emptyRows = try diagnosticRows(String(contentsOf: emptyFile, encoding: .utf8))
        XCTAssertEqual(emptyRows.compactMap { $0["event"] as? String }, ["diagnostics.environment"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "Copying an empty report does not create saved log files")

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previous = directory.appendingPathComponent("previous.jsonl")
        let current = directory.appendingPathComponent("current.jsonl")
        let previousData = Data("{\"schema\":1,\"event\":\"fixture.previous\",\"fields\":{\"code\":\"401\"}}\n".utf8)
        let currentData = Data("{\"schema\":1,\"event\":\"fixture.current\",\"fields\":{\"code\":\"200\"}}\n".utf8)
        try previousData.write(to: previous)
        try currentData.write(to: current)
        log.record("fixture.disabled", ["code": "403"])
        let file = try log.exportForCopy()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let rows = try diagnosticRows(String(contentsOf: file, encoding: .utf8))
        XCTAssertEqual(rows.compactMap { $0["event"] as? String },
                       ["diagnostics.environment", "fixture.previous", "fixture.current"])
        XCTAssertEqual(rows[1]["fields"] as? [String: String], ["code": "401"])
        XCTAssertEqual(rows[2]["fields"] as? [String: String], ["code": "200"])
        XCTAssertEqual(try Data(contentsOf: previous), previousData)
        XCTAssertEqual(try Data(contentsOf: current), currentData)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
                       ["current.jsonl", "previous.jsonl"])
    }

    func testClipboardProviderLoadsTheNamedDiagnosticFileWithoutPlainTextRepresentation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "DiagnosticClipboardFile." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        log.record("scanner.stop")
        let file = try log.exportForCopy()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let expected = try Data(contentsOf: file)
        let provider = try DiagnosticFileClipboard.provider(for: file)

        XCTAssertEqual(provider.suggestedName, "CardShowScanner-diagnostics.jsonl")
        XCTAssertTrue(provider.hasItemConformingToTypeIdentifier(UTType.data.identifier))
        XCTAssertFalse(provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier))
        let loaded: Data = try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: UTType.data.identifier) { url, error in
                do {
                    if let error { throw error }
                    guard let url else { throw CocoaError(.fileReadUnknown) }
                    // The provider owns this temporary URL. Read it while its
                    // completion handler is running, as a receiving app does.
                    continuation.resume(returning: try Data(contentsOf: url))
                } catch { continuation.resume(throwing: error) }
            }
        }
        XCTAssertEqual(loaded, expected)
        let rows = try diagnosticRows(String(decoding: loaded, as: UTF8.self))
        XCTAssertEqual(rows.compactMap { $0["event"] as? String },
                       ["diagnostics.environment", "scanner.stop", "diagnostics.copy"])
    }

    private func diagnosticRows(_ text: String) throws -> [[String: Any]] {
        try text.split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    private final class ShowDayClock {
        // December 1, 2026, 23:58 in the fixture's local timezone.
        var date = Date(timeIntervalSince1970: 1_796_187_480)
    }

    private func withShowDayLog(_ body: (ShowBudgetStore, URL, ShowDayClock, () -> DiagnosticLog) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "ShowDayDiagnostics." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = directory.appendingPathComponent("budget.json")
        let clock = ShowDayClock()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: -5 * 3600))
        func openStore() -> ShowBudgetStore {
            ShowBudgetStore(url: url, now: { clock.date }, calendar: calendar)
        }
        func openLog() -> DiagnosticLog {
            DiagnosticLog(directory: directory.appendingPathComponent("Diagnostics"), maximumBytes: 1024,
                defaults: defaults, showStore: { openStore() }, wallNow: { clock.date })
        }
        try body(openStore(), url, clock, openLog)
    }

    private func showDayRow(_ product: String, quantity: Int = 1) -> ShowIncomingCard {
        let card = CardCandidate(identity: .init(game: "Pokémon", productID: product, skuID: nil,
            printing: "Normal", language: "English", condition: "Near Mint"), name: "PRIVATE_CARD",
            set: "PRIVATE_SET", number: "1", marketPrice: 5, confidence: 100, printings: ["Normal"])
        return ShowIncomingCard(card: card, quantity: quantity)
    }

    private func showDayExport(_ log: DiagnosticLog, copied: Bool = false) throws -> [[String: Any]] {
        let file = try copied ? log.exportForCopy() : log.export()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let contents = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(contents.contains("PRIVATE_"))
        return try diagnosticRows(contents)
    }

    private func fields(for event: String, in rows: [[String: Any]]) -> [[String: String]] {
        rows.filter { $0["event"] as? String == event }.compactMap { $0["fields"] as? [String: String] }
    }

    func testShowDayTotalsSurviveRotationAndLedgerReload() throws {
        try withShowDayLog { store, _, clock, openLog in
            let log = openLog()
            log.record("fixture.before_camera_rotation")
            clock.date.addTimeInterval(10)
            let keep = showDayRow("PRIVATE_KEEP"), replace = showDayRow("PRIVATE_REPLACE")
            let unread = showDayRow("PRIVATE_UNREAD"), skipped = showDayRow("PRIVATE_SKIPPED", quantity: 2)
            let sourceID = UUID()
            let check = ShowRescanTagCheck(readings: [keep.id: .detected(.individual(400)),
                replace.id: .detected(.individual(300)), unread.id: .uncertain], approvedTags: [:])
            try store.replaceWithOwnedCount([keep, replace, unread], expectedInventory: [], expectedRescanID: nil,
                tagCheck: check, sourceListID: sourceID, sourceListName: "PRIVATE_SOURCE")
            for _ in 0..<2 {
                try store.addOwnedInventory(listID: sourceID, listName: "PRIVATE_SOURCE", rows: [skipped], source: .showScan)
            }
            let showID = try store.create(name: "PRIVATE_SHOW", startingCents: 0)
            let lotID = try XCTUnwrap(store.inventory.first?.id)
            let sale = ShowTransactionDraft(kind: .sale,
                outgoing: [.init(inventoryID: lotID, quantity: 1)], saleReceivedCents: 500)
            for _ in 0..<2 { try store.recordTransaction(sale, showID: showID) }
            clock.date.addTimeInterval(180)
            try store.undoTransaction(sale.id)
            for _ in 0..<60 { log.record("scanner.camera_frame", ["frames": "1"]) }

            let rows = try showDayExport(openLog())
            XCTAssertFalse(rows.contains { $0["event"] as? String == "fixture.before_camera_rotation" })
            let days = fields(for: "show.day_totals", in: rows)
            XCTAssertEqual(days.map { $0["local_day"] }, ["2026-12-01", "2026-12-02"])
            let first = try XCTUnwrap(days.first), second = try XCTUnwrap(days.last)
            XCTAssertEqual(first, ["local_day": "2026-12-01", "completed_scans": "2", "additive_scans": "1",
                "replacement_scans": "1", "scanned_copies": "5", "known_scan_rows": "4", "scans_without_row_count": "0",
                "tags_keep": "1", "tags_replace": "1", "tags_review": "1", "tags_unchecked": "2", "tags_unknown": "0",
                "sales_recorded": "1", "trades_recorded": "0", "purchases_recorded": "0", "transactions_reversed": "0"])
            XCTAssertEqual(second["completed_scans"], "0")
            XCTAssertEqual(second["sales_recorded"], "0")
            XCTAssertEqual(second["transactions_reversed"], "1")
            XCTAssertEqual(fields(for: "show.inventory_snapshot", in: rows),
                [["inventory_rows": "4", "inventory_quantity": "5"]])
            XCTAssertEqual(fields(for: "show.day_totals", in: try showDayExport(log, copied: true)), days)
            clock.date.addTimeInterval(7 * 24 * 3600)
            XCTAssertTrue(fields(for: "show.day_totals", in: try showDayExport(openLog())).isEmpty)
        }
    }

    func testShowDayTotalsRespectRecordingWindowsAndClear() throws {
        try withShowDayLog { store, _, clock, openLog in
            @MainActor func scan(_ quantity: Int) throws {
                try store.addOwnedInventory(listID: UUID(), listName: "PRIVATE_SOURCE",
                    rows: [showDayRow("PRIVATE_CARD", quantity: quantity)], source: .showScan)
            }
            try scan(20) // Pre-upgrade stock has no diagnostic opt-in history.
            let log = openLog()
            clock.date.addTimeInterval(1)
            try scan(2)
            clock.date.addTimeInterval(1)
            log.setRecordingEnabled(false)
            clock.date.addTimeInterval(1)
            try scan(7)
            let disabledRows = try showDayExport(openLog(), copied: true)
            XCTAssertEqual(fields(for: "show.day_totals", in: disabledRows).first?["scanned_copies"], "2")
            XCTAssertTrue(fields(for: "show.inventory_snapshot", in: disabledRows).isEmpty)
            clock.date.addTimeInterval(1)
            log.setRecordingEnabled(true)
            clock.date.addTimeInterval(1)
            try scan(3)
            XCTAssertEqual(fields(for: "show.day_totals", in: try showDayExport(openLog())).first?["tags_unchecked"], "5")
            try log.clear()
            XCTAssertTrue(fields(for: "show.day_totals", in: try showDayExport(openLog())).isEmpty)
            clock.date.addTimeInterval(1)
            try scan(1)
            XCTAssertEqual(fields(for: "show.day_totals", in: try showDayExport(openLog())).first?["scanned_copies"], "1")
            XCTAssertEqual(store.inventory.reduce(0) { $0 + $1.quantity }, 33)
        }
    }

    func testShowDayTotalsKeepMissingHistoricalClassificationsSeparateFromUncheckedCopies() throws {
        try withShowDayLog { store, url, clock, openLog in
            let log = openLog()
            clock.date.addTimeInterval(1)
            try store.replaceWithOwnedCount([showDayRow("PRIVATE_OLD", quantity: 3)],
                expectedInventory: [], expectedRescanID: nil)
            // Older counts could preserve the stock mutation without original
            // camera rows or any proof that sticker checking was on or off.
            var book = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            var mutations = try XCTUnwrap(book["costMutations"] as? [[String: Any]])
            mutations[0].removeValue(forKey: "finishedScan")
            mutations[0].removeValue(forKey: "scanSource")
            book["costMutations"] = mutations
            // This operation predates SKU-aware recounts in the migrated ledger.
            book["firstSKURecountPosition"] = mutations.count
            try JSONSerialization.data(withJSONObject: book).write(to: url)
            let days = fields(for: "show.day_totals", in: try showDayExport(log))
            let day = try XCTUnwrap(days.first)
            XCTAssertEqual(day["scanned_copies"], "3")
            XCTAssertEqual(day["known_scan_rows"], "0")
            XCTAssertEqual(day["scans_without_row_count"], "1")
            XCTAssertEqual(day["tags_unknown"], "3")
            XCTAssertEqual(day["tags_unchecked"], "0")
            XCTAssertEqual(day["tags_review"], "0")
        }
    }

    private func withActivityLog(maximumBytes: Int = 262144,
                                 _ body: (DiagnosticLog, UserDefaults, URL, DiagnosticActivityTestClock) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "ActivityDiagnostics." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "diagnosticsEnabled")
        let clock = DiagnosticActivityTestClock()
        let log = DiagnosticLog(directory: directory, maximumBytes: maximumBytes, defaults: defaults,
            activityNow: { clock.reads += 1; return clock.uptime })
        try body(log, defaults, directory, clock)
    }

    private func activityRows(_ log: DiagnosticLog) throws -> [[String: Any]] {
        let file = try log.exportForCopy()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        return try diagnosticRows(String(contentsOf: file, encoding: .utf8)).filter {
            ($0["event"] as? String)?.hasPrefix("activity.") == true
        }
    }

    func testActivityTrailPreservesRouteActionsReadinessAndMonotonicOrdering() throws {
        try withActivityLog { log, _, _, clock in
            log.activity(.screen, screen: .priceTags)
            log.activity(.action, screen: .priceTags, action: .selectCards)
            clock.uptime += 0.25
            log.activity(.screen, screen: .labelSelection, state: .init(selectedCount: 0, canProceed: false))
            clock.uptime += 0.25
            log.activity(.action, screen: .labelSelection, action: .selectCard,
                state: .init(selectedCount: 2, canProceed: true))
            clock.uptime += 0.25
            log.activity(.screen, screen: .labelDetails,
                state: .init(selectedCount: 2, labelCount: 3, previewReady: false, canProceed: false, blockReason: .rollReading))
            clock.uptime += 0.125
            log.activity(.state, screen: .labelDetails,
                state: .init(selectedCount: 2, labelCount: 3, previewReady: true, canProceed: true, blockReason: .ready))

            let rows = try activityRows(log)
            XCTAssertEqual(rows.compactMap { $0["event"] as? String },
                ["activity.screen", "activity.action", "activity.screen", "activity.action", "activity.screen", "activity.state"])
            let fields = try rows.map { try XCTUnwrap($0["fields"] as? [String: String]) }
            XCTAssertEqual(fields.compactMap { $0["activity_sequence"] }, (1...6).map(String.init))
            XCTAssertEqual(fields.compactMap { $0["activity_uptime_ms"] }, ["100000", "100000", "100250", "100500", "100750", "100875"])
            XCTAssertNil(fields[0]["activity_gap_ms"])
            XCTAssertEqual(fields.dropFirst().compactMap { $0["activity_gap_ms"] }, ["0", "250", "250", "250", "125"])
            XCTAssertEqual(fields[2]["from_screen"], "priceTags")
            XCTAssertEqual(fields[4]["from_screen"], "labelSelection")
            XCTAssertEqual(fields[3]["activity_action"], "selectCard")
            XCTAssertEqual(fields[4]["block_reason"], "rollReading")
            XCTAssertEqual(fields[5]["preview_ready"], "true")
            XCTAssertEqual(fields[5]["can_proceed"], "true")
            XCTAssertEqual(fields[5]["label_count"], "3")
        }
    }

    func testActivityStorageRejectsContentUnknownRoutesAndNoncanonicalStateFields() throws {
        try withActivityLog { log, _, _, _ in
            log.record("activity.state", ["activity_screen": "labelDetails", "activity_action": "PRIVATE_TEST_ACTION",
                "from_screen": "PRIVATE_TEST_SCREEN", "block_reason": "PRIVATE_TEST_REASON", "selected_count": "01",
                "label_count": "1000001", "pending_count": "-1", "completed_count": "1.5", "card_count": "1e2",
                "preview_ready": "PRIVATE_TEST_BOOL", "can_proceed": "1", "search_has_text": "true",
                "activity_sequence": "1000000001", "activity_uptime_ms": "9000000000001", "activity_gap_ms": "3600001",
                "reason": "PRIVATE_TEST_CONTENT", "game": "PRIVATE_TEST_GAME", "card_name": "PRIVATE_TEST_CARD",
                "query": "PRIVATE_TEST_QUERY", "image": "PRIVATE_TEST_IMAGE"])
            log.record("activity.screen", ["activity_screen": "PRIVATE_TEST_SCREEN"])
            log.record("activity.action", ["activity_action": "selectCard"])
            log.record("activity.private_test_route", ["activity_screen": "labelDetails"])
            log.activity(.state, screen: .labelQueue,
                state: .init(selectedCount: -1, labelCount: Int.max, pendingCount: 2, completedCount: 0,
                    failedCount: 1, uncertainCount: 1, canProceed: false, succeeded: false))
            log.record("web.scan_stats", ["activity_screen": "labelQueue", "activity_action": "printLabels",
                "selected_count": "3", "can_proceed": "true"])

            let file = try log.exportForCopy()
            defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("PRIVATE_TEST")); XCTAssertFalse(text.contains("private_test_route"))
            let rows = try diagnosticRows(text)
            let activity = rows.filter { ($0["event"] as? String)?.hasPrefix("activity.") == true }
            XCTAssertEqual(activity.count, 2, "Unknown or missing screens and event kinds must not create trail entries")
            XCTAssertEqual(activity[0]["fields"] as? [String: String],
                ["activity_screen": "labelDetails", "search_has_text": "true"])
            let bounded = try XCTUnwrap(activity[1]["fields"] as? [String: String])
            XCTAssertEqual(bounded["selected_count"], "0"); XCTAssertEqual(bounded["label_count"], "1000000")
            XCTAssertEqual(bounded["pending_count"], "2"); XCTAssertEqual(bounded["completed_count"], "0")
            XCTAssertEqual(bounded["succeeded"], "false")
            XCTAssertEqual(rows.first { $0["event"] as? String == "web.scan_stats" }?["fields"] as? [String: String], [:])
        }
    }

    func testActivityReadinessDeduplicatesWithoutDroppingRepeatedHumanActions() throws {
        try withActivityLog { log, _, _, _ in
            let blocked = DiagnosticActivityState(labelCount: 2, canProceed: false, blockReason: .rollReading)
            log.activity(.screen, screen: .labelDetails, state: blocked)
            for _ in 0..<1_000 { log.activity(.state, screen: .labelDetails, state: blocked) }
            log.activity(.action, screen: .labelDetails, action: .prepareLabels, state: blocked)
            log.activity(.action, screen: .labelDetails, action: .prepareLabels, state: blocked)
            log.activity(.state, screen: .labelDetails,
                state: .init(labelCount: 2, canProceed: true, blockReason: .ready))
            let rows = try activityRows(log)
            XCTAssertEqual(rows.compactMap { $0["event"] as? String },
                ["activity.screen", "activity.action", "activity.action", "activity.state"])
            XCTAssertEqual((rows.last?["fields"] as? [String: String])?["block_reason"], "ready")
        }
    }

    func testActivityBurstBudgetKeepsIssueMarkersAndResumesWithSuppressionCount() throws {
        try withActivityLog { log, _, _, clock in
            for index in 0..<140 {
                log.activity(.action, screen: .labelSelection, action: .selectCard, state: .init(selectedCount: index))
            }
            XCTAssertTrue(log.markActivityIssue(), "A user issue marker must survive an excessive state/action burst")
            log.activity(.action, screen: .labelSelection, action: .selectCard)
            clock.uptime += 10
            log.activity(.action, screen: .labelSelection, action: .continueFlow, state: .init(selectedCount: 140))
            let rows = try activityRows(log)
            XCTAssertEqual(rows.count, 122)
            XCTAssertEqual(rows[120]["event"] as? String, "activity.issue")
            let issue = try XCTUnwrap(rows[120]["fields"] as? [String: String])
            XCTAssertEqual(issue["activity_suppressed"], "20")
            let resumed = try XCTUnwrap(rows[121]["fields"] as? [String: String])
            XCTAssertEqual(resumed["activity_action"], "continueFlow")
            XCTAssertEqual(resumed["activity_suppressed"], "1")
            XCTAssertEqual(resumed["activity_sequence"], "122")
        }
    }

    func testDisabledActivityRecordingDoesNotReadClockWriteFilesOrAdvanceDeduplication() throws {
        try withActivityLog { log, defaults, directory, clock in
            defaults.set(false, forKey: "diagnosticsEnabled")
            let state = DiagnosticActivityState(labelCount: 3, canProceed: true)
            for _ in 0..<200 { log.activity(.state, screen: .customLabels, state: state) }
            XCTAssertFalse(log.markActivityIssue())
            XCTAssertEqual(clock.reads, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
            XCTAssertTrue(try activityRows(log).isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "Export while disabled must not create a saved log")

            defaults.set(true, forKey: "diagnosticsEnabled")
            clock.uptime = 150
            log.activity(.state, screen: .customLabels, state: state)
            let fields = try XCTUnwrap(try activityRows(log).first?["fields"] as? [String: String])
            XCTAssertEqual(fields["activity_sequence"], "1")
            XCTAssertEqual(fields["activity_uptime_ms"], "150000")
            XCTAssertNil(fields["activity_gap_ms"])
        }
    }

    func testActivitySharesExistingBoundedRotationWithoutAddingASeparateHistoryFile() throws {
        try withActivityLog(maximumBytes: 1024) { log, _, directory, clock in
            for index in 0..<80 {
                log.activity(.action, screen: .labelQueue, action: .printLabels,
                    state: .init(labelCount: 10, pendingCount: 10 - index % 10, completedCount: index % 10,
                        printerConnected: true, rollReading: false))
                clock.uptime += 11
            }
            let rows = try activityRows(log)
            XCTAssertFalse(rows.isEmpty)
            XCTAssertLessThan(rows.count, 80, "Old activity must rotate out instead of growing with a long show")
            XCTAssertEqual((rows.last?["fields"] as? [String: String])?["activity_sequence"], "80")
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
            XCTAssertEqual(files.map(\.lastPathComponent).sorted(), ["current.jsonl", "previous.jsonl"])
            let sizes = try files.map { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }
            XCTAssertTrue(sizes.allSatisfy { $0 <= 1024 })
            XCTAssertLessThanOrEqual(sizes.reduce(0, +), 2048)
        }
    }

    func testIssueMarkerRetainsLastContentScreenAndClearRemovesItsContext() throws {
        try withActivityLog { log, _, directory, clock in
            log.activity(.screen, screen: .labelDetails,
                state: .init(selectedCount: 2, labelCount: 3, canProceed: false, rollReading: true, blockReason: .rollReading))
            log.activity(.exit, screen: .labelDetails)
            clock.uptime += 1
            log.activity(.screen, screen: .settings)
            clock.uptime += 1
            log.activity(.screen, screen: .diagnostics)
            XCTAssertTrue(log.markActivityIssue())
            var rows = try activityRows(log)
            let issue = try XCTUnwrap(rows.last?["fields"] as? [String: String])
            XCTAssertEqual(rows.last?["event"] as? String, "activity.issue")
            XCTAssertEqual(issue["activity_screen"], "labelDetails")
            XCTAssertEqual(issue["activity_action"], "markIssue")
            XCTAssertEqual(issue["selected_count"], "2"); XCTAssertEqual(issue["label_count"], "3")
            XCTAssertEqual(issue["block_reason"], "rollReading")

            try log.clear()
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
            XCTAssertTrue(log.markActivityIssue())
            rows = try activityRows(log)
            XCTAssertEqual(rows.count, 1)
            let afterClear = try XCTUnwrap(rows[0]["fields"] as? [String: String])
            XCTAssertEqual(afterClear["activity_screen"], "diagnostics")
            XCTAssertEqual(afterClear["activity_sequence"], "1")
            XCTAssertNil(afterClear["activity_gap_ms"]); XCTAssertNil(afterClear["selected_count"])
            XCTAssertNil(afterClear["label_count"]); XCTAssertNil(afterClear["block_reason"])
        }
    }

    func testPrinterHandshakeExportKeepsOnlyBoundedTransportMetadataWithoutDeviceOrPacketContents() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "PrinterHandshakeDiagnostics." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        let expected: [[String: String]] = [
            ["phase": "handshake", "stage": "connect", "request_code": "193", "response_code": "194",
             "last_response_code": "194", "sent_bytes": "9", "notification_bytes": "8", "notification_count": "1",
             "packet_count": "1", "write_mode": "acknowledged", "mean_luma": "71.500"],
            ["phase": "handshake", "stage": "printer_info", "request_code": "0", "response_code": "255",
             "last_response_code": "0", "sent_bytes": "0", "notification_bytes": "1000000", "notification_count": "0",
             "packet_count": "1000000", "write_mode": "unacknowledged"],
            ["phase": "print_failed", "stage": "page_end", "request_code": "227", "response_code": "228",
             "last_response_code": "179", "sent_bytes": "8", "notification_bytes": "11", "notification_count": "1",
             "packet_count": "1", "write_mode": "acknowledged", "reason": "responseTimeout"]
        ]
        for fields in expected {
            log.record("label.handshake_completed", fields.merging([
                "device_name": "D110_M-PRIVATE_DEVICE", "peripheral_id": "PRIVATE_PERIPHERAL",
                "serial": "PRIVATE_SERIAL", "packet_hex": "PRIVATE_PACKET_5555", "raw_data": "PRIVATE_RAW_BYTES",
                "characteristic_uuid": "PRIVATE_CHARACTERISTIC", "url": "https://private.example"
            ]) { _, value in value })
        }
        let file = try log.export()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("PRIVATE_"))
        XCTAssertFalse(text.contains("private.example"))
        let rows = try diagnosticRows(text).filter { $0["event"] as? String == "label.handshake_completed" }
        XCTAssertEqual(rows.compactMap { $0["fields"] as? [String: String] }, expected,
                       "Native progress remains diagnosable without logging packet payloads or printer identity")
    }

    func testPrinterHandshakeExportDropsNondecimalOutOfRangeAndFreeFormTransportValues() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "RejectedPrinterHandshakeDiagnostics." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        let numericKeys = ["request_code", "response_code", "last_response_code", "sent_bytes", "notification_bytes", "notification_count", "packet_count"]
        let invalidValues = ["D110_M-PRIVATE_DEVICE", "PRIVATE_PACKET_5555", "-1", "1.5", "1e3", "0xff",
                             "1000001", "18446744073709551616", "01", "+1", " 1", "1\n", ""]
        for value in invalidValues {
            var fields = Dictionary(uniqueKeysWithValues: numericKeys.map { ($0, value) })
            fields["write_mode"] = "acknowledged-PRIVATE_DEVICE"
            fields["phase"] = "handshake"
            fields["mean_luma"] = "PRIVATE_LIGHTING"
            log.record("label.handshake_failed", fields)
        }
        log.record("label.handshake_failed", ["phase": "handshake", "request_code": "256", "response_code": "999",
            "last_response_code": "256", "sent_bytes": "1000001", "notification_bytes": "1000001",
            "notification_count": "1000001", "packet_count": "1000001", "write_mode": "withResponse"])
        let file = try log.exportForCopy()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("PRIVATE_"))
        let rows = try diagnosticRows(text).filter { $0["event"] as? String == "label.handshake_failed" }
        XCTAssertEqual(rows.count, invalidValues.count + 1)
        for row in rows {
            XCTAssertEqual(row["fields"] as? [String: String], ["phase": "handshake"],
                           "Both scan and printer validators must run at the final storage boundary")
        }
    }

    func testPrintTransferSummaryStoresOnlyBoundedAggregateFieldsAndRespectsOptOut() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "PrintTransferDiagnostics." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        let expected = ["print_task": "buffered_copies", "total": "250", "native_groups": "250", "native_copies": "219",
            "image_packets": "1000000", "request_count": "1000000", "wire_bytes": "100000000",
            "transfer_elapsed_ms": "3600000", "status_polls": "1000000"]
        log.record("label.transfer_summary", expected.merging([
            "card_name": "PRIVATE_CARD", "packet_hex": "PRIVATE_PACKET", "product_uid": "PRIVATE_ROLL"
        ]) { _, value in value })
        log.record("label.transfer_summary", ["print_task": "PRIVATE_PRINTER", "native_groups": "251", "native_copies": "251",
            "image_packets": "1000001", "request_count": "1e3", "wire_bytes": "100000001",
            "transfer_elapsed_ms": "3600001", "status_polls": "01"])
        defaults.set(false, forKey: "diagnosticsEnabled")
        log.record("label.transfer_summary", expected)
        let file = try log.exportForCopy()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let text = try String(contentsOf: file, encoding: .utf8)
        let rows = try diagnosticRows(text).filter { $0["event"] as? String == "label.transfer_summary" }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first?["fields"] as? [String: String], expected)
        XCTAssertEqual(rows.last?["fields"] as? [String: String], [:])
        XCTAssertFalse(text.contains("PRIVATE_"))
        for key in expected.keys where key != "print_task" && key != "total" {
            for invalid in ["-1", "+1", "1.5", "1e3", "01", " 1", "1\n", "PRIVATE_VALUE", ""] {
                XCTAssertFalse(DiagnosticPrinterFields.accepts(key, invalid), "\(key) must reject noncanonical values")
            }
        }
    }

    func testPrinterStageTimingsPreparationAndCacheExportStayPrivateAndRespectOptOut() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "PrinterStageDiagnostics." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        let timings = Dictionary(uniqueKeysWithValues: DiagnosticPrinterFields.timingKeys.map { ($0, "3600000") })
        let transfer = timings.merging(["printer_model": "2320", "protocol_version": "4", "command_path": "d110m_v4",
            "print_task": "buffered_copies", "print_start_count": "1", "print_end_count": "1", "total": "3"]) { _, value in value }
        let expected: [(String, [String: String])] = [
            ("label.transfer_summary", transfer),
            ("label.group_transfer", ["page": "1", "quantity": "1", "total": "3", "elapsed_ms": "12345", "accepted": "true",
                "group_image_packets": "200", "group_requests": "203", "group_wire_bytes": "8000"]),
            ("label.preparation_summary", ["preparation_kind": "custom", "preparation_stage": "queue", "phase": "completed",
                "total": "3", "render_count": "0", "raster_reuse_count": "3", "preparation_elapsed_ms": "14",
                "render_elapsed_ms": "0", "approval_save_ms": "0", "queue_save_ms": "12"]),
            ("label.roll_read", ["roll_read_source": "cache", "roll_read_ms": "0"]),
            ("label.connection_ended", ["connection_end_source": "manual_disconnect", "phase": "active"])
        ]
        for (event, fields) in expected {
            log.record(event, fields.merging(["device_name": "PRIVATE_PRINTER", "roll_barcode": "PRIVATE_ROLL",
                "serial": "PRIVATE_SERIAL", "label_price": "PRIVATE_PRICE", "raw_packet": "PRIVATE_PACKET",
                "card_name": "PRIVATE_CARD", "raster": "PRIVATE_IMAGE"]) { _, value in value })
        }
        defaults.set(false, forKey: "diagnosticsEnabled")
        log.record("label.transfer_summary", transfer)
        let file = try log.exportForCopy()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("PRIVATE_"))
        let rows = try diagnosticRows(text).filter { ($0["event"] as? String)?.hasPrefix("label.") == true }
        XCTAssertEqual(rows.compactMap { $0["event"] as? String }, expected.map { $0.0 })
        XCTAssertEqual(rows.compactMap { $0["fields"] as? [String: String] }, expected.map { $0.1 },
                       "Only bounded timing/count fields and fixed classifications may enter a diagnostic file")
    }

    func testPrinterStageExportRejectsInvalidTimingsModelsCountsAndClassifications() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "RejectedPrinterStageDiagnostics." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        var maxima = Dictionary(uniqueKeysWithValues: DiagnosticPrinterFields.timingKeys.map { ($0, 3_600_000) })
        maxima.merge(["printer_model": 65_535, "protocol_version": 255, "print_start_count": 250, "print_end_count": 250,
            "render_count": 250, "raster_reuse_count": 250, "group_image_packets": 1_000_000, "group_requests": 1_000_000,
            "group_wire_bytes": 100_000_000, "elapsed_ms": 3_600_000, "page": 250, "total": 250, "quantity": 250]) { _, value in value }
        let classifications = ["command_path", "preparation_kind", "preparation_stage", "roll_read_source", "connection_end_source"]
        for invalid in ["-1", "+1", "01", "1e3", "1.5", "NaN", "inf", "PRIVATE_VALUE", ""] {
            var fields = Dictionary(uniqueKeysWithValues: maxima.keys.map { ($0, invalid) })
            for key in classifications { fields[key] = "PRIVATE_VALUE" }
            log.record("label.transfer_summary", fields)
        }
        for (key, maximum) in maxima {
            XCTAssertTrue(DiagnosticPrinterFields.accepts(key, "0", event: "label.transfer_summary"))
            XCTAssertTrue(DiagnosticPrinterFields.accepts(key, String(maximum), event: "label.transfer_summary"))
            log.record("label.transfer_summary", [key: String(maximum + 1)])
        }
        log.record("label.preparation_summary", ["phase": "PRIVATE_VALUE", "elapsed_ms": "PRIVATE_VALUE"])
        log.record("label.group_transfer", ["accepted": "PRIVATE_VALUE"])
        let file = try log.exportForCopy()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("PRIVATE_"))
        let rows = try diagnosticRows(text).filter { ($0["event"] as? String)?.hasPrefix("label.") == true }
        XCTAssertEqual(rows.count, 9 + maxima.count + 2)
        XCTAssertTrue(rows.allSatisfy { ($0["fields"] as? [String: String]) == [:] })
    }

    func testPrinterStageClassificationsAcceptAllSupportedPathsAndCacheDecisions() {
        let values: [String: [String]] = [
            "command_path": ["d110", "d110m_b1", "d110m_v4"],
            "preparation_kind": ["inventory", "custom"], "preparation_stage": ["preview", "queue"],
            "roll_read_source": ["cache", "read", "in_flight", "forced", "unavailable"],
            "connection_end_source": ["replace_connection", "manual_disconnect", "stop_requested", "print_cancelled",
                "required_failure", "request_cancelled"]
        ]
        for (key, allowed) in values {
            for value in allowed { XCTAssertTrue(DiagnosticPrinterFields.accepts(key, value), "\(key)=\(value)") }
        }
    }

    func testAcknowledgedImageBatchDiagnosticsKeepOnlyCountersAndRespectOptOut() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "AcknowledgedImageBatchDiagnostics." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        let summary = ["write_mode": "acknowledged", "image_write_count": "6", "image_batch_count": "5",
            "image_batched_packets": "10", "image_max_write_bytes": "192", "image_batch_limit": "256",
            "image_batch_frame_limit": "16", "image_requested_byte_limit": "256", "image_pacing_ms": "50"]
        let group = ["page": "1", "quantity": "1", "total": "2", "accepted": "true",
            "group_image_packets": "3", "group_image_writes": "2", "group_wire_bytes": "75"]
        let privateFields = ["packet_hex": "PRIVATE_PACKET", "image_data": "PRIVATE_IMAGE",
            "card_name": "PRIVATE_CARD", "serial": "PRIVATE_SERIAL", "device_name": "PRIVATE_PRINTER"]
        log.record("label.transfer_summary", summary.merging(privateFields) { _, value in value })
        log.record("label.group_transfer", group.merging(privateFields) { _, value in value })
        defaults.set(false, forKey: "diagnosticsEnabled")
        log.record("label.transfer_summary", summary)
        log.record("label.group_transfer", group)
        let file = try log.exportForCopy()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("PRIVATE_"))
        let rows = try diagnosticRows(text).filter { ($0["event"] as? String)?.hasPrefix("label.") == true }
        XCTAssertEqual(rows.count, 2, "Disabled diagnostics must not record either aggregate event")
        XCTAssertEqual(rows.first?["fields"] as? [String: String], summary)
        XCTAssertEqual(rows.last?["fields"] as? [String: String], group)
    }

    func testAcknowledgedImageBatchDiagnosticsRejectNoncanonicalAndOutOfBoundsValuesAtStorage() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "RejectedImageBatchDiagnostics." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        let bounds: [String: UInt64] = ["image_write_count": 1_000_000, "image_batch_count": 1_000_000,
            "image_batched_packets": 1_000_000, "group_image_writes": 1_000_000,
            "image_max_write_bytes": 65_535, "image_batch_limit": 256, "image_batch_frame_limit": 16,
            "image_requested_byte_limit": 256, "image_pacing_ms": 50]
        let zero = Dictionary(uniqueKeysWithValues: bounds.keys.map { ($0, "0") })
        let maximum = Dictionary(uniqueKeysWithValues: bounds.map { ($0.key, String($0.value)) })
        log.record("label.transfer_summary", zero)
        log.record("label.transfer_summary", maximum)
        let invalid = ["-1", "+1", "01", "1e3", "1.5", "NaN", "inf", "true", "PRIVATE_VALUE", "",
                       " 1", "1\n", "18446744073709551616"]
        for value in invalid {
            for key in bounds.keys { XCTAssertFalse(DiagnosticPrinterFields.accepts(key, value)) }
            log.record("label.transfer_summary", Dictionary(uniqueKeysWithValues: bounds.keys.map { ($0, value) }))
        }
        for (key, limit) in bounds {
            XCTAssertTrue(DiagnosticPrinterFields.accepts(key, "0"))
            XCTAssertTrue(DiagnosticPrinterFields.accepts(key, String(limit)))
            XCTAssertFalse(DiagnosticPrinterFields.accepts(key, String(limit + 1)))
            log.record("label.transfer_summary", [key: String(limit + 1)])
        }
        let file = try log.exportForCopy()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("PRIVATE_"))
        let rows = try diagnosticRows(text).filter { $0["event"] as? String == "label.transfer_summary" }
        XCTAssertEqual(rows.count, 2 + invalid.count + bounds.count)
        XCTAssertEqual(rows.first?["fields"] as? [String: String], zero)
        XCTAssertEqual(rows.dropFirst().first?["fields"] as? [String: String], maximum)
        XCTAssertTrue(rows.dropFirst(2).allSatisfy { ($0["fields"] as? [String: String]) == [:] })
    }

    func testRollReadAndDetectionResultsKeepOnlyScopedMetadataAndRespectOptOut() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "RollResultDiagnostics." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        let expected: [(String, [String: String])] = [
            ("label.roll_read", ["roll_read_source": "forced", "roll_read_result": "response",
                "write_mode": "acknowledged", "roll_read_ms": "18"]),
            ("label.roll_detection", ["roll_detection_result": "matched", "roll_product_code": "06172315",
                "label_width_mm": "14.0", "label_height_mm": "40.0", "label_feed_dots": "320", "label_head_dots": "96"]),
            ("label.roll_read", ["roll_read_source": "forced", "roll_read_result": "failed",
                "roll_read_error": "printerBusy", "write_mode": "acknowledged", "roll_read_ms": "18"]),
            ("label.roll_detection", ["roll_detection_result": "unavailable"]),
            ("label.roll_read", ["roll_read_source": "read", "roll_read_result": "no_roll",
                "write_mode": "unacknowledged", "roll_read_ms": "33"])
        ]
        let privateFields = ["uid": "PRIVATE_UID", "roll_serial": "PRIVATE_SERIAL", "serial": "PRIVATE_SERIAL",
            "packet_hex": "PRIVATE_PACKET", "device_name": "PRIVATE_PRINTER", "card_name": "PRIVATE_CARD"]
        for (event, fields) in expected {
            let wrongScope = event == "label.roll_read"
                ? ["roll_detection_result": "matched", "roll_product_code": "120425109", "label_width_mm": "40.0",
                   "label_height_mm": "12.0", "label_feed_dots": "320", "label_head_dots": "96"]
                : ["roll_read_result": "response", "roll_read_error": "other"]
            log.record(event, fields.merging(privateFields) { _, value in value }
                .merging(wrongScope) { _, value in value })
        }
        defaults.set(false, forKey: "diagnosticsEnabled")
        for (event, fields) in expected { log.record(event, fields) }
        let file = try log.exportForCopy()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("PRIVATE_"))
        let rows = try diagnosticRows(text).filter { ($0["event"] as? String)?.hasPrefix("label.roll_") == true }
        XCTAssertEqual(rows.compactMap { $0["event"] as? String }, expected.map(\.0))
        XCTAssertEqual(rows.compactMap { $0["fields"] as? [String: String] }, expected.map(\.1),
                       "Only the nonunique product SKU is retained, including its leading zero")
    }

    func testRollResultClassificationsRequireTheirExactEventAndFixedValues() {
        let fields: [(String, String, [String])] = [
            ("roll_read_result", "label.roll_read", ["response", "no_roll", "failed"]),
            ("roll_read_error", "label.roll_read", ["responseTimeout", "printerBusy", "cancelled", "unsupportedResponse",
                "notActive", "notConnected", "connectionLost", "writeFailed", "other"]),
            ("roll_detection_result", "label.roll_detection", ["matched", "unknown_product", "media_mismatch", "unavailable", "invalidated"])
        ]
        for (key, event, allowed) in fields {
            for value in allowed {
                XCTAssertTrue(DiagnosticPrinterFields.accepts(key, value, event: event))
                XCTAssertFalse(DiagnosticPrinterFields.accepts(key, value))
                XCTAssertFalse(DiagnosticPrinterFields.accepts(key, value, event: "label.transfer_summary"))
                let wrongEvent = event == "label.roll_read" ? "label.roll_detection" : "label.roll_read"
                XCTAssertFalse(DiagnosticPrinterFields.accepts(key, value, event: wrongEvent))
            }
            for value in ["", "PRIVATE_VALUE", "Response", "1", "true", "responseTimeout-PRIVATE"] {
                XCTAssertFalse(DiagnosticPrinterFields.accepts(key, value, event: event))
            }
        }
        for value in ["acknowledged", "unacknowledged"] {
            XCTAssertTrue(DiagnosticPrinterFields.accepts("write_mode", value, event: "label.roll_read"))
        }
    }

    func testRollProductsAndDimensionsRejectInvalidFormatsAndOutOfRangeValuesAtStorage() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "RejectedRollMetadata." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        let dimensions: ([String], [String]) = (
            ["0.000001", "0.5", "12", "12.0", "99.999999", "100", "100.000000"],
            ["0", "0.000000", "-1", "+1", "01", "01.0", ".5", "12.", "12.0000001", "100.000001", "101",
             "1e1", "NaN", "inf", "１２.０", " 12", "12\n", "1,5", "1_2", "PRIVATE_DIMENSION"])
        let cases: [(String, [String], [String])] = [
            ("roll_product_code", ["0", "06172315", String(repeating: "9", count: 32)],
                ["", String(repeating: "9", count: 33), "12A34", "１２３", "١٢٣", "-1", "+1", "1e3", "1.0", " 123", "123\n", "123/456", "PRIVATE_SKU"]),
            ("label_width_mm", dimensions.0, dimensions.1),
            ("label_height_mm", dimensions.0, dimensions.1),
            ("label_feed_dots", ["1", "320", "800"], ["0", "801", "01", "+1", "-1", "1.5", "1e2", "１２", "18446744073709551616"]),
            ("label_head_dots", ["96"], ["0", "95", "97", "096", "+96", "96.0", "９６", "PRIVATE_HEAD"])
        ]
        var expected: [[String: String]] = []
        for (key, valid, invalid) in cases {
            for value in valid {
                XCTAssertTrue(DiagnosticPrinterFields.accepts(key, value, event: "label.roll_detection"))
                XCTAssertFalse(DiagnosticPrinterFields.accepts(key, value, event: "label.roll_read"))
                XCTAssertFalse(DiagnosticPrinterFields.accepts(key, value))
                log.record("label.roll_detection", [key: value]); expected.append([key: value])
            }
            for value in invalid {
                XCTAssertFalse(DiagnosticPrinterFields.accepts(key, value, event: "label.roll_detection"))
                log.record("label.roll_detection", [key: value]); expected.append([:])
            }
        }
        let allFields = ["roll_read_result": "response", "roll_read_error": "other", "roll_detection_result": "matched",
            "roll_product_code": "120425109", "label_width_mm": "40.0", "label_height_mm": "12.0",
            "label_feed_dots": "320", "label_head_dots": "96"]
        for event in ["label.transfer_summary", "web.scan_stats"] {
            log.record(event, allFields); expected.append([:])
        }
        log.record("label.roll_read", ["roll_read_result": "PRIVATE_RESULT", "roll_read_error": "PRIVATE_ERROR"])
        expected.append([:])
        log.record("label.roll_detection", ["roll_detection_result": "PRIVATE_RESULT"])
        expected.append([:])
        let file = try log.exportForCopy()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("PRIVATE_"))
        let rows = try diagnosticRows(text).filter {
            ["label.roll_detection", "label.roll_read", "label.transfer_summary", "web.scan_stats"].contains($0["event"] as? String ?? "")
        }
        XCTAssertEqual(rows.compactMap { $0["fields"] as? [String: String] }, expected)
    }

    func testBetaIndexLimitDiagnosticsPersistOnlyBoundedCounts() throws {
        let failure = BetaAPIIndexValidationFailure(stage: .categories, reason: .tooManyEntries,
            observedCount: 257, entryLimit: 256)
        let fields = ServiceDiagnosticFields.failure(failure)
        XCTAssertEqual(fields["observed_count"], "257")
        XCTAssertEqual(fields["entry_limit"], "256")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "BetaIndexLimitDiagnostics." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        log.record("beta.index_rejected", fields.merging(["body": "PRIVATE_BODY", "api_key": "PRIVATE_KEY"]) { _, value in value })
        log.record("beta.index_rejected", ["observed_count": "PRIVATE_COUNT", "entry_limit": "1.5"])
        let exported = try log.export()
        defer { try? FileManager.default.removeItem(at: exported.deletingLastPathComponent()) }
        let text = try String(contentsOf: exported, encoding: .utf8)
        XCTAssertFalse(text.contains("PRIVATE_"))
        let events = try text.split(separator: "\n").compactMap { line -> [String: String]? in
            let row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            return row["event"] as? String == "beta.index_rejected" ? row["fields"] as? [String: String] : nil
        }
        XCTAssertEqual(events.first?["observed_count"], "257")
        XCTAssertEqual(events.first?["entry_limit"], "256")
        XCTAssertEqual(events.last?.count, 0)
        for value in ["-1", "nan", "1.5", "1000001"] {
            XCTAssertFalse(DiagnosticScanFields.accepts("observed_count", value))
            XCTAssertFalse(DiagnosticScanFields.accepts("entry_limit", value))
        }
    }

    func testBetaIndexDiagnosticsKeepOnlyFixedFieldAndShapeClassifications() throws {
        let failure = BetaAPIIndexValidationFailure(stage: .sets, reason: .unexpectedType, shape: .array)
        let fields = ServiceDiagnosticFields.failure(failure)
        XCTAssertEqual(fields, ["domain": "beta_index", "stage": "sets", "reason": "unexpected_type", "shape": "array"])
        XCTAssertEqual(ServiceDiagnosticFields.failure(BetaAPICadenceFailure.unsupportedIndex),
            ["domain": "beta", "reason": "unsupported_index"])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "BetaIndexDiagnostics." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        log.record("beta.index_rejected", fields.merging(["body": "PRIVATE_BODY", "api_key": "PRIVATE_KEY"]) { _, new in new })
        log.record("beta.index_rejected", ["shape": "PRIVATE_SHAPE"])
        let exported = try log.export()
        defer { try? FileManager.default.removeItem(at: exported.deletingLastPathComponent()) }
        let text = try String(contentsOf: exported, encoding: .utf8)
        XCTAssertFalse(text.contains("PRIVATE_"))
        let rows = try text.split(separator: "\n").map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        let events = rows.filter { $0["event"] as? String == "beta.index_rejected" }
        XCTAssertEqual(events.first?["fields"] as? [String: String], fields)
        XCTAssertEqual((events.last?["fields"] as? [String: String])?.count, 0)
    }

    func testInventoryDiagnosticFailuresDistinguishResponseAuthAndPersistence() {
        XCTAssertEqual(ServiceDiagnosticFields.failure(CardShowInventoryFailure.invalidResponse),
                       ["domain": "inventory", "reason": "invalid_response"])
        XCTAssertEqual(ServiceDiagnosticFields.failure(CardShowInventoryFailure.persistenceFailed),
                       ["domain": "inventory", "reason": "persistence_failed"])
        XCTAssertEqual(ServiceDiagnosticFields.failure(CardShowInventoryFailure.signInRequired),
                       ["domain": "inventory", "reason": "sign_in_required"])
    }

    func testInventoryDiagnosticPositionsAreNumericAndRawPayloadIsDropped() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "InventoryDiagnosticExport." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        log.record("card_show_inventory.validation_failed", ["phase": "stock", "stage": "row",
            "reason": "missing_sku", "record_index": "4", "page": "1", "total": "92",
            "body": "PRIVATE_ROW", "cookie": "PRIVATE_COOKIE"])
        log.record("card_show_inventory.validation_failed", ["record_index": "-1", "page": "PRIVATE_PAGE", "total": "1.5"])
        let url = try log.export()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(text.contains("PRIVATE_"))
        let entries = try text.split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        let fields = entries.filter { $0["event"] as? String == "card_show_inventory.validation_failed" }.compactMap { $0["fields"] as? [String: String] }
        XCTAssertEqual(fields.count, 2)
        XCTAssertEqual(fields[0]["record_index"], "4"); XCTAssertEqual(fields[0]["page"], "1"); XCTAssertEqual(fields[0]["total"], "92")
        XCTAssertNil(fields[1]["record_index"]); XCTAssertNil(fields[1]["page"]); XCTAssertNil(fields[1]["total"])
    }

    func testOpportunitiesDiagnosticFailuresRemainDistinctFromExperimentalResearch() async throws {
        XCTAssertEqual(ServiceDiagnosticFields.failure(OpportunitiesFailure.notCovered), ["domain": "opportunities", "reason": "product_not_covered"])
        XCTAssertEqual(ServiceDiagnosticFields.failure(OpportunitiesFailure.skuNotCovered), ["domain": "opportunities", "reason": "exact_sku_not_covered"])
        XCTAssertEqual(ServiceDiagnosticFields.failure(OpportunitiesFailure.directAuthorizationRequired),
                       ["domain": "opportunities", "reason": "beta_credentials_rejected", "code": "401"])
        XCTAssertEqual(ServiceDiagnosticFields.failure(OpportunitiesFailure.rateLimited)["code"], "429")
        XCTAssertNil(ServiceDiagnosticFields.failure(OpportunitiesFailure.serviceUnavailable(600))["code"])
        XCTAssertEqual(ServiceDiagnosticFields.Phase.opportunitiesProduct.rawValue, "opportunities_product")
        XCTAssertEqual(ServiceDiagnosticFields.failure(OpenAPIPricingFailure.catalogUnavailable),
                       ["domain": "openapi", "reason": "catalog_mapping_missing"])
        XCTAssertEqual(ServiceDiagnosticFields.failure(OpenAPIPricingFailure.httpStatus(503))["code"], "503")
        XCTAssertEqual(ServiceDiagnosticFields.failure(BetaAPICadenceFailure.httpStatus(429)),
                       ["domain": "beta", "reason": "http_failure", "code": "429"])
        XCTAssertNil(ServiceDiagnosticFields.failure(BetaAPICadenceFailure.httpStatus(600))["code"])
    }

    func testPricingFailureDiagnosticsKeepReasonWithoutPrivateErrorContent() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "PricingFailureDiagnostics." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        let cases: [(Error, [String: String])] = [
            (OpenAPIPricingFailure.invalidResponse, ["domain": "openapi", "reason": "invalid_response"]),
            (OpenAPIPricingFailure.catalogUnavailable, ["domain": "openapi", "reason": "catalog_mapping_missing"]),
            (MarketPricingFailure.accessRejected(403), ["domain": "market", "reason": "access_rejected", "code": "403"]),
            (URLError(.notConnectedToInternet, userInfo: [NSLocalizedDescriptionKey: "PRIVATE_NETWORK_DETAILS"]),
             ["domain": "network", "reason": "transport_error", "code": "-1009"])
        ]
        for (error, fields) in cases {
            log.record("pricing.failed", ServiceDiagnosticFields.failure(error))
            var editor = ServiceDiagnosticFields.failure(error); editor["phase"] = "editor"
            log.record("inventory.pricing_failed", editor)
            XCTAssertEqual(ServiceDiagnosticFields.failure(error), fields)
        }
        let file = try log.exportForCopy()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("PRIVATE_NETWORK_DETAILS"))
        let rows = try diagnosticRows(text).filter { ["pricing.failed", "inventory.pricing_failed"].contains($0["event"] as? String ?? "") }
        let expected = cases.flatMap { _, fields in [fields, fields.merging(["phase": "editor"]) { _, value in value }] }
        XCTAssertEqual(rows.compactMap { $0["fields"] as? [String: String] }, expected)
        XCTAssertNil(ServiceDiagnosticFields.failure(MarketPricingFailure.accessRejected(600))["code"])
    }

    func testResearchDiagnosticExportKeepsMethodAndStatusWithoutCredentialContent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "ResearchDiagnosticExport." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        var fields = ServiceDiagnosticFields.failure(ResearchFailure.directAuthorizationRequired)
        fields["method"] = "direct"; fields["phase"] = "research_meta"
        log.record("research.connection_check_failed", fields)
        log.record("research.connection_check_failed", ["method": "PRIVATE_KEY", "token": "PRIVATE_TOKEN", "url": "https://private.example"])
        let exported = try log.export()
        defer { try? FileManager.default.removeItem(at: exported.deletingLastPathComponent()) }
        let text = try String(contentsOf: exported, encoding: .utf8)
        XCTAssertFalse(text.contains("PRIVATE_")); XCTAssertFalse(text.contains("private.example"))
        let rows = try text.split(separator: "\n").map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        let failures = rows.filter { $0["event"] as? String == "research.connection_check_failed" }
        let saved = try XCTUnwrap(failures.first?["fields"] as? [String: String])
        XCTAssertEqual(saved["method"], "direct"); XCTAssertEqual(saved["code"], "401")
        XCTAssertEqual(saved["phase"], "research_meta"); XCTAssertEqual(saved["reason"], "research_credentials_rejected")
        XCTAssertEqual((failures.last?["fields"] as? [String: String])?.count, 0)
    }

    func testServiceFailureClassificationSeparatesResearchFromCertificateSetup() async throws {
        XCTAssertEqual(ServiceDiagnosticFields.failure(ResearchFailure.notConfigured), ["domain": "research", "reason": "server_not_configured"])
        XCTAssertEqual(ServiceDiagnosticFields.failure(PSACertificateFailure.notConfigured), ["domain": "psa", "reason": "adapter_not_configured"])
        XCTAssertEqual(ServiceDiagnosticFields.failure(ResearchFailure.accessDenied)["code"], "403")
        XCTAssertEqual(ServiceDiagnosticFields.failure(ResearchFailure.authorizationRequired)["reason"], "device_token_rejected")
        XCTAssertEqual(ServiceDiagnosticFields.failure(ResearchConnectionFailure.storage)["reason"], "keychain_unavailable")
        XCTAssertNil(ServiceDiagnosticFields.failure(ResearchFailure.serviceUnavailable(99))["code"])
        XCTAssertNil(ServiceDiagnosticFields.failure(ResearchFailure.serviceUnavailable(600))["code"])
    }

    func testServiceFailureClassificationDoesNotExposeUnknownErrorDescriptions() async throws {
        let secret = "PRIVATE_CERT_KEY_AND_URL"
        let error = NSError(domain: secret, code: 123, userInfo: [NSLocalizedDescriptionKey: secret, NSURLErrorFailingURLErrorKey: secret])
        let fields = ServiceDiagnosticFields.failure(error)
        XCTAssertEqual(fields, ["domain": "request", "reason": "unclassified_failure"])
        XCTAssertFalse(String(describing: fields).contains(secret))
    }

    private func envelope(_ values: [String: Any] = [:]) throws -> TCGBridgeEnvelope {
        var object: [String: Any] = ["nonce": "test", "kind": "diagnostic", "event": "scan_stats"]
        object.merge(values) { _, value in value }
        return try JSONDecoder().decode(TCGBridgeEnvelope.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func testHostedPhotoPreparationRequiresCurrentDocumentAndBoundedJPEG() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        func jpeg(width: Int, height: Int) throws -> Data {
            let size = CGSize(width: width, height: height)
            return try XCTUnwrap(UIGraphicsImageRenderer(size: size, format: format)
                .image { $0.fill(CGRect(origin: .zero, size: size)) }.jpegData(compressionQuality: 0.8))
        }
        func payload(_ image: Data, nonce: String = "page", binder: Bool = false, kind: String = "hostedPhoto") throws -> Data {
            try JSONSerialization.data(withJSONObject: ["kind": kind, "nonce": nonce, "binder": binder,
                "jpeg": image.base64EncodedString()], options: .withoutEscapingSlashes)
        }
        let single = try jpeg(width: 1600, height: 16)
        let page = try jpeg(width: 2048, height: 16)
        let decoded = try NSPPhoto.prepared(payload(single), nonce: "page", binder: false)
        XCTAssertEqual(decoded.jpeg, single)
        XCTAssertFalse(decoded.binder)
        let binder = try NSPPhoto.prepared(payload(page, binder: true), nonce: "page", binder: true)
        XCTAssertEqual(binder.jpeg, page)
        XCTAssertTrue(binder.binder)
        XCTAssertNotEqual(decoded.id, binder.id)
        XCTAssertThrowsError(try NSPPhoto.prepared(payload(single, nonce: "old"), nonce: "page", binder: false))
        XCTAssertThrowsError(try NSPPhoto.prepared(payload(single, kind: "scan"), nonce: "page", binder: false))
        XCTAssertThrowsError(try NSPPhoto.prepared(payload(page, binder: true), nonce: "page", binder: false))
        XCTAssertThrowsError(try NSPPhoto.prepared(payload(page), nonce: "page", binder: false))
        XCTAssertThrowsError(try NSPPhoto.prepared(payload(Data(single.dropLast())), nonce: "page", binder: false))
        XCTAssertThrowsError(try NSPPhoto.prepared(payload(Data(repeating: 0xff, count: 600_001)), nonce: "page", binder: false))
    }

    func testLocalBinderEdgeFitPreservesGapsButRejectsOutliers() throws {
        let jpeg = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 24, height: 32))
            .image { $0.fill(CGRect(x: 0, y: 0, width: 24, height: 32)) }.jpegData(compressionQuality: 0.8))
        // A clipped lower-right card used to erase its outline. As a result
        // the last two copies moved into empty spaces at slots 5 and 6.
        let slots = [1, 2, 3, 4, 6, 9]
        func reviews(right: Double, left: Double = 311) throws -> [ScanResult] {
            var cards = [[String: Any]]()
            for slot in slots {
                let x = Double((slot - 1) % 3 * 148 + 15), y = Double((slot - 1) / 3 * 192 + 10)
                let x0 = slot == 9 ? left : x
                let x1 = slot == 9 ? right : x + 124
                let points = [[x0, y], [x1, y], [x1, y + 170], [x0, y + 170]]
                let candidate: [String: Any] = ["ref": "p:123", "name": "Repeat", "set": "Test", "number": "1",
                    "printing": "Normal", "confidence": 97, "printings": [], "requiresPrintingSelection": false]
                cards.append(["kind": "scan", "nonce": "edge", "confidence": 97, "same": false,
                              "accepted": true, "quad": points, "candidates": [candidate],
                              "capturedImageBase64": jpeg.base64EncodedString()])
            }
            let page: [String: Any] = ["kind": "binderPage", "nonce": "edge", "w": 444, "h": 593, "cards": cards]
            let data = try JSONSerialization.data(withJSONObject: page)
            let first = try XCTUnwrap(ScannerBinderPage.review(data, nonce: "edge", game: "tcgp:3"))
            return [first] + first.binderRemainder
        }
        for right in [444.0, 447.24, 450.51, 452.0] {
            let cards = try reviews(right: right)
            XCTAssertEqual(BinderPosition.positions(for: cards).map(\.slot), slots)
            XCTAssertEqual(Set(cards.map(\.id)).count, 6)
            XCTAssertEqual(cards.last?.binderOutline?.points[1].x, 1)
        }
        for cards in [try reviews(right: 452.1), try reviews(right: 450, left: 445)] {
            XCTAssertNil(cards.last?.binderOutline)
            XCTAssertEqual(BinderPosition.positions(for: cards).map(\.slot), Array(1...6))
        }
    }

    #if DEBUG
    private func recordedPhotoCard() throws -> [String: Any] {
        let root = try XCTUnwrap(Bundle(for: Self.self).resourceURL)
        let data = try Data(contentsOf: root.appendingPathComponent("Fixtures/BinderPhotos/mixed.replay.json"))
        let page = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let cards = try XCTUnwrap(page["cards"] as? [[String: Any]])
        return try XCTUnwrap(cards.dropFirst(4).first)
    }

    func testHostedPhotoFixtureRequiresThePreviewedCropAndReturnsItsIdentity() async throws {
        let data = try JSONSerialization.data(withJSONObject: recordedPhotoCard())
        let photo = try ScannerPhotoLayoutFixture.SinglePhoto(data)
        let provider = TCGTrackingScannerProvider()
        provider.usesPhotoLayoutFixture = true
        provider.singlePhotoFixture = .success(photo)
        defer { provider.stop() }
        XCTAssertTrue(provider.setCaptureMode(.photo))
        provider.start(game: "Pokémon")
        provider.prepareHostedPhoto(binder: false, reuseStill: false)
        let preview = try XCTUnwrap(provider.hostedPhoto)
        XCTAssertEqual(preview.jpeg, photo.jpeg)
        XCTAssertFalse(preview.binder)
        let client = NSPFixtureClient(singlePhotoReplay: data)
        let pack = try XCTUnwrap(NSPCatalog.pack(key: "tcgp:3"))
        let reply = try await client.scan(key: "test", jpeg: preview.jpeg, game: pack.key, maxCards: 1)
        let results = try NSPRecognition.decode(reply.data, pack: pack, maxCards: 1)
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.matches.first?.name, "Pikachu ex")
        XCTAssertEqual(results.first?.matches.first?.productID, 88030)
        do {
            _ = try await client.scan(key: "test", jpeg: Data(), game: pack.key, maxCards: 1)
            XCTFail("A different image must never yield the fixture result.")
        } catch {
            XCTAssertEqual(error as? NSPClientError, .invalidImage)
        }
    }

    func testPhotoFixtureMissRequiresRetakeAndNextShutterMatches() {
        let provider = TCGTrackingScannerProvider()
        provider.usesPhotoLayoutFixture = true
        provider.missNextPhotoFixture = true
        defer { provider.stop() }
        XCTAssertTrue(provider.setCaptureMode(.photo))
        provider.start(game: "Pokémon")
        XCTAssertTrue(provider.canCapturePhoto)
        provider.capturePhoto()
        XCTAssertEqual(provider.photoState, .noMatch)
        XCTAssertFalse(provider.canCapturePhoto)
        XCTAssertTrue(provider.canRetakePhoto)
        provider.capturePhoto()
        XCTAssertEqual(provider.photoState, .noMatch)
        provider.retakePhoto()
        XCTAssertEqual(provider.photoState, .framing)
        XCTAssertTrue(provider.canCapturePhoto)
        provider.capturePhoto()
        XCTAssertEqual(provider.photoState, .ready)
    }

    func testRecordedSinglePhotoUsesOneCropAndFreshScanIDsWithoutBinderState() throws {
        let card = try recordedPhotoCard()
        func replay(_ fields: [String: Any]) throws -> ScannerPhotoLayoutFixture.SinglePhoto {
            try ScannerPhotoLayoutFixture.SinglePhoto(JSONSerialization.data(withJSONObject: fields))
        }
        let photo = try replay(card)
        XCTAssertNotNil(UIImage(data: photo.jpeg))
        XCTAssertTrue(photo.previewHTML.contains("data:image/jpeg;base64," + photo.jpeg.base64EncodedString()))
        let match = try photo.match(game: "Pokémon")
        XCTAssertEqual(match.candidates.count, 1)
        XCTAssertEqual(match.candidates.first?.name, "Pikachu ex")
        XCTAssertEqual(match.candidates.first?.identity.productID, "p:88030")
        XCTAssertTrue(match.accepted)
        XCTAssertEqual(match.capturedImageData, photo.jpeg)
        XCTAssertNil(match.binderIndex)
        XCTAssertNil(match.binderCount)
        XCTAssertNil(match.binderPreview)
        XCTAssertTrue(match.binderRemainder.isEmpty)
        XCTAssertNotEqual(match.id, try photo.match(game: "Pokémon").id)

        XCTAssertThrowsError(try replay(["kind": "binderPage", "nonce": "binder-replay", "cards": [card]]))
        let candidates = try XCTUnwrap(card["candidates"] as? [[String: Any]])
        var invalidCandidate = try XCTUnwrap(candidates.first)
        invalidCandidate["ref"] = "invalid"
        let invalid: [[String: Any]] = [
            ["kind": "hide"], ["nonce": "old"], ["same": true], ["confidence": 49],
            ["capturedImageBase64": "/9j/2Q=="], ["candidates": candidates + candidates],
            ["candidates": [invalidCandidate]]
        ]
        for replacement in invalid {
            let changed = card.merging(replacement) { _, new in new }
            XCTAssertThrowsError(try replay(changed).match(game: "Pokémon"))
        }
    }
    #endif

    func testRecordedBinderPagesKeepTheirPhysicalOrderAndIndividualCrops() throws {
        struct Expected: Decodable {
            struct Pocket: Decodable { let name: String? }
            let id: String
            let columns: Int
            let pockets: [Pocket]
        }
        let root = try XCTUnwrap(Bundle(for: Self.self).resourceURL)
            .appendingPathComponent("Fixtures/BinderPhotos", isDirectory: true)
        let data = try Data(contentsOf: root.appendingPathComponent("pages.json"))
        let pages = try JSONDecoder().decode([Expected].self, from: data)
        XCTAssertEqual(pages.map(\.id), ["duplicates", "sleeves", "gaps", "vintage", "mixed"])
        for page in pages {
            let photo = root.appendingPathComponent(page.id + ".png")
            XCTAssertTrue(FileManager.default.fileExists(atPath: photo.path), "Missing binder photo for \(page.id)")
            let recorded = try Data(contentsOf: root.appendingPathComponent(page.id + ".replay.json"))
            let first = try XCTUnwrap(ScannerBinderPage.review(recorded, nonce: "binder-replay", game: "tcgp:3"))
            let cards = [first] + first.binderRemainder
            let slots = page.pockets.indices.filter { page.pockets[$0].name != nil }.map { $0 + 1 }
            let positions = BinderPosition.positions(for: cards)
            XCTAssertEqual(positions.map(\.slot), slots, page.id)
            XCTAssertTrue(positions.allSatisfy { $0.columns == page.columns }, page.id)
            XCTAssertEqual(Set(cards.map(\.id)).count, slots.count, page.id)
            XCTAssertEqual(cards.compactMap { $0.candidates.first?.name }, page.pockets.compactMap(\.name), page.id)
            XCTAssertTrue(cards.allSatisfy { $0.capturedImageData != nil }, page.id)
            let navigator = BinderReviewPage(reviews: cards, preview: first.binderPreview)
            XCTAssertNotNil(navigator.image, page.id)
            XCTAssertTrue(navigator.pockets.allSatisfy { $0.outline != nil }, page.id)
        }
    }

    func testBinderPageRequiresCurrentDocumentValidCropsAndSeparateReviews() throws {
        let jpeg = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 20, height: 28))
            .image { $0.fill(CGRect(x: 0, y: 0, width: 20, height: 28)) }.jpegData(compressionQuality: 0.8))
        let candidate: [String: Any] = ["ref": "p:123", "name": "Card", "set": "Set", "number": "1",
            "printing": "Normal", "confidence": 98, "printings": [], "requiresPrintingSelection": false]
        let pocket: [String: Any] = ["kind": "scan", "nonce": "test", "confidence": 98, "accepted": true,
            "same": false, "candidates": [candidate], "capturedImageBase64": jpeg.base64EncodedString()]
        func review(_ cards: [[String: Any]], nonce: String = "test") throws -> ScanResult? {
            let page: [String: Any] = ["kind": "binderPage", "nonce": nonce, "cards": cards]
            return try ScannerBinderPage.review(JSONSerialization.data(withJSONObject: page), nonce: "test", game: "tcgp:3")
        }
        var located = pocket
        located["quad"] = [[1.0, 1.0], [19.0, 1.0], [19.0, 27.0], [1.0, 27.0]]
        let page: [String: Any] = ["kind": "binderPage", "nonce": "test", "cards": [located, pocket],
            "w": 20, "h": 28, "preview": jpeg.base64EncodedString()]
        let mapped = try XCTUnwrap(ScannerBinderPage.review(JSONSerialization.data(withJSONObject: page),
                                                           nonce: "test", game: "tcgp:3"))
        XCTAssertEqual(mapped.binderPreview, jpeg)
        let navigator = BinderReviewPage(reviews: [mapped] + mapped.binderRemainder, preview: mapped.binderPreview)
        XCTAssertNotNil(navigator.image)
        XCTAssertEqual(navigator.pockets.first?.outline?.points.count, 4)
        XCTAssertNil(navigator.pockets.last?.outline)
        XCTAssertNil(mapped.binderRemainder.first?.binderPreview)
        var malformed = page
        located["quad"] = ["bad"]
        malformed["cards"] = [located, pocket]
        malformed["w"] = true
        malformed["preview"] = 42
        let fallback = try XCTUnwrap(ScannerBinderPage.review(JSONSerialization.data(withJSONObject: malformed),
                                                             nonce: "test", game: "tcgp:3"))
        XCTAssertNil(fallback.binderPreview)
        XCTAssertNil(fallback.binderOutline)
        XCTAssertEqual(fallback.binderCount, 2)
        XCTAssertEqual(fallback.capturedImageData, jpeg)
        XCTAssertFalse(try XCTUnwrap(mapped.binderOutline).fits(aspectRatio: 28.0/20.0))
        for points in [
            [[0,0],[20,28],[0,28],[20,0]],
            [[0,0],[1,0],[1,1],[0,1]],
            [[0,0],[0,0],[18,20],[1,27]],
            [[0,0],[21,0],[19,26],[0,27]]
        ] {
            XCTAssertNil(BinderOutline.parse(points: points, width: 20, height: 28))
        }
        let first = try XCTUnwrap(review([pocket, pocket]))
        let second = try XCTUnwrap(first.binderRemainder.first)
        XCTAssertEqual(first.binderIndex, 1)
        XCTAssertEqual(second.binderIndex, 2)
        XCTAssertEqual(first.binderCount, 2)
        XCTAssertEqual(second.binderCount, 2)
        XCTAssertEqual(first.candidates.first?.identity, second.candidates.first?.identity)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(second.capturedImageData, jpeg)
        XCTAssertTrue(second.binderRemainder.isEmpty)
        var gate = RecognitionGate()
        gate.receive(first)
        XCTAssertFalse(gate.consumeAutomatic(first))
        XCTAssertNil(try review([]))
        XCTAssertThrowsError(try review([pocket], nonce: "old"))
        XCTAssertThrowsError(try review(Array(repeating: pocket, count: 21)))
        let invalidRows: [[String: Any]] = [
            ["nonce": "old"], ["kind": "hide"], ["comparisonID": 1], ["same": true], ["confidence": 49],
            ["capturedImageBase64": "/9j/2Q=="], ["priceTagImageBase64": jpeg.base64EncodedString()]
        ]
        for invalid in invalidRows {
            XCTAssertThrowsError(try review([pocket, pocket.merging(invalid) { _, new in new }]))
        }
    }

    func testComparisonRequiresTheOfferedPairAndCanNeverAutoAdd() throws {
        XCTAssertNil(ScannerComparisonOffer(try envelope(["kind": "manualSearchSuggested"])))
        XCTAssertNil(ScannerComparisonOffer(try envelope(["kind": "scan", "comparisonID": 7])))
        let offer = try XCTUnwrap(ScannerComparisonOffer(envelope(["kind": "manualSearchSuggested", "comparisonID": 7])))
        func row(_ id: Int, _ score: Int) -> [String: Any] {
            ["ref": "p:\(id)", "name": "Card", "set": "Set", "number": "1", "printing": "Normal",
             "confidence": score, "printings": [], "requiresPrintingSelection": false]
        }
        func result(_ changes: [String: Any] = [:], tags: Bool = false) throws -> ScanResult {
            var reply: [String: Any] = ["kind": "scan", "nonce": "test", "comparisonID": 7, "confidence": 23,
                "accepted": false, "same": false, "candidates": [row(123, 23), row(124, 22)],
                "priceTagImageBase64": Data([0xff, 0xd8, 0xff]).base64EncodedString()]
            reply.merge(changes) { _, new in new }
            return try offer.review(JSONSerialization.data(withJSONObject: reply), game: "tcgp:3", priceTags: tags)
        }
        var review = try result()
        XCTAssertTrue(review.requestedComparison)
        XCTAssertFalse(review.accepted)
        XCTAssertEqual(review.candidates.map(\.confidence), [23, 22])
        XCTAssertNil(review.priceTagImageData)
        XCTAssertNotNil(try result(tags: true).priceTagImageData)
        var gate = RecognitionGate()
        review.accepted = true
        review.candidates[0].confidence = 100
        gate.receive(review)
        XCTAssertFalse(gate.consumeAutomatic(review))
        XCTAssertThrowsError(try result(["nonce": "previous-page"]))
        XCTAssertThrowsError(try result(["comparisonID": 6]))
        XCTAssertThrowsError(try result(["same": true]))
        XCTAssertThrowsError(try result(["accepted": true]))
        XCTAssertThrowsError(try result(["candidates": [row(123, 23)]]))
        XCTAssertThrowsError(try result(["candidates": [row(123, 23), row(123, 22)]]))
    }

    func testReviewAndImportDiagnosticsAreValidatedAtBothBoundaries() throws {
        var wire = try envelope(["event": "recognition_plugin", "plugin": "collector", "captureMode": "live",
            "decision": "suggested", "candidateIndex": 1, "elapsedMS": 43.2, "message": "PRIVATE_TEXT"])
        let vote = try XCTUnwrap(ScannerDiagnosticRecord.validated(wire))
        XCTAssertEqual(vote.event, "web.recognition_plugin")
        XCTAssertEqual(vote.fields, ["plugin": "collector", "capture_mode": "live", "decision": "suggested",
                                     "candidate_index": "1", "elapsed_ms": "43"])
        wire.candidateIndex = 5
        XCTAssertNil(ScannerDiagnosticRecord.validated(wire))
        wire.candidateIndex = 1
        wire.plugin = "PRIVATE_PLUGIN"
        XCTAssertNil(ScannerDiagnosticRecord.validated(wire))
        wire.plugin = "variants"
        wire.decision = "PRIVATE_DECISION"
        XCTAssertNil(ScannerDiagnosticRecord.validated(wire))
        wire.event = "recognition_review"
        wire.decision = "promoted"
        let review = try XCTUnwrap(ScannerDiagnosticRecord.validated(wire))
        XCTAssertNil(review.fields["plugin"])
        wire.elapsedMS = -1
        XCTAssertNil(ScannerDiagnosticRecord.validated(wire))
        let ambiguous = try envelope(["event": "ambiguous_review", "frames": 3, "elapsedMS": 900])
        XCTAssertEqual(ScannerDiagnosticRecord.validated(ambiguous)?.fields, ["frames": "3", "elapsed_ms": "900"])

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "ReviewLog." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        log.record(vote.event, vote.fields.merging(["message": "PRIVATE_TEXT"]) { _, new in new })
        log.record(vote.event, vote.fields.merging(["decision": "PRIVATE_TEXT"]) { _, new in new })
        var quantities = ["import_mode": "merge", "before_quantity": "9", "after_quantity": "9",
                          "added_quantity": "2", "removed_quantity": "2", "name": "PRIVATE_LOCATION"]
        log.record("inventory_import.previewed", quantities)
        quantities["removed_quantity"] = "1"
        log.record("inventory_import.confirmed", quantities)
        let file = try log.export()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("PRIVATE"))
        let names = try diagnosticRows(text).compactMap { $0["event"] as? String }
        XCTAssertEqual(names.filter { $0 == vote.event }.count, 1)
        XCTAssertTrue(names.contains("inventory_import.previewed"))
        XCTAssertFalse(names.contains("inventory_import.confirmed"))
    }

    func testRecentChoicesSpanRotatedLogsAndHonorUndoClearAndOptOut() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "VisualChoices." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, maximumBytes: 1024, defaults: defaults)
        let first = UUID().uuidString, episode = UUID().uuidString
        func save(_ id: String, index: Int) {
            log.record("recognition.choice", ["choice_id": id, "episode": episode, "source": "visual",
                "accepted": "false", "candidates": "2", "candidate_index": String(index),
                "first_confidence": "72", "selected_confidence": "68"])
        }
        save(first, index: 0)
        let second = UUID().uuidString
        save(second, index: 1)
        save(second, index: 1)
        save(UUID().uuidString, index: 2)
        XCTAssertEqual(try log.recentVisualChoiceCounts().first, 1)
        XCTAssertEqual(try log.recentVisualChoiceCounts().alternate, 1)
        log.record("recognition.choice_undone", ["choice_id": first, "episode": episode])
        XCTAssertEqual(try log.recentVisualChoiceCounts().first, 0)
        XCTAssertEqual(try log.recentVisualChoiceCounts().alternate, 1)
        try log.clear()
        defaults.set(false, forKey: "diagnosticsEnabled")
        save(first, index: 0)
        let counts = try log.recentVisualChoiceCounts()
        XCTAssertEqual(counts.first + counts.alternate, 0)
    }

    func testCameraWorkloadKeepsRequestedRateSeparateFromConfirmedCaptureRate() throws {
        var wire = try envelope(["event": "camera_workload", "resourceMode": "reduced", "captureState": "live",
            "targetFPS": 10, "processingActive": true, "constraintState": "pending"])
        let pending = try XCTUnwrap(ScannerDiagnosticRecord.validated(wire))
        XCTAssertEqual(pending.event, "web.camera_workload")
        XCTAssertEqual(pending.sampleEvery, 0, "State transitions must not wait for sampled scan statistics")
        XCTAssertEqual(pending.fields, ["resource_mode": "reduced", "capture_state": "live", "target_fps": "10",
            "processing_active": "true", "constraint_state": "pending"])
        XCTAssertNil(pending.fields["camera_fps"], "A requested limit is not proof of an applied camera rate")

        wire.cameraFPS = 9.9761; wire.constraintState = "applied"
        let applied = try XCTUnwrap(ScannerDiagnosticRecord.validated(wire))
        XCTAssertEqual(applied.fields["target_fps"], "10")
        XCTAssertEqual(applied.fields["camera_fps"], "9.976")
        XCTAssertEqual(applied.fields["constraint_state"], "applied")

        wire.cameraFPS = 30; wire.constraintState = "unsupported"
        let unsupported = try XCTUnwrap(ScannerDiagnosticRecord.validated(wire))
        XCTAssertEqual(unsupported.fields["target_fps"], "10")
        XCTAssertEqual(unsupported.fields["camera_fps"], "30.000",
                       "Diagnostics retain a measured rate even when the camera did not honor the target")
        XCTAssertEqual(unsupported.fields["constraint_state"], "unsupported")
    }

    func testCameraWorkloadRecognizesIdleReviewManualAndStoppedStatesWithoutInventingCameraMeasurements() throws {
        let scenarios: [(String, String, Double, Bool, String)] = [
            ("normal", "live", 30, true, "applied"),
            ("normal", "review", 30, false, "applied"),
            ("normal", "manual", 30, false, "applied"),
            ("normal", "prompt", 30, false, "applied"),
            ("reduced", "review", 10, false, "pending"),
            ("reduced", "manual", 10, false, "applied"),
            // Older exported logs used a 1 FPS cap; they must still decode.
            ("reduced", "manual", 1, false, "applied"),
            ("normal", "prompt", 1, false, "failed"),
            ("cooling", "stopped", 0, false, "inactive")
        ]
        for (mode, state, target, processing, constraint) in scenarios {
            let record = try XCTUnwrap(ScannerDiagnosticRecord.validated(envelope([
                "event": "camera_workload", "resourceMode": mode, "captureState": state, "targetFPS": target,
                "processingActive": processing, "constraintState": constraint])))
            XCTAssertEqual(record.fields, ["resource_mode": mode, "capture_state": state,
                "target_fps": String(Int(target)), "processing_active": String(processing), "constraint_state": constraint])
            XCTAssertNil(record.fields["camera_fps"])
        }
        for measured in [0.0, 240.0] {
            let record = try XCTUnwrap(ScannerDiagnosticRecord.validated(envelope([
                "event": "camera_workload", "cameraFPS": measured])))
            XCTAssertEqual(record.fields["camera_fps"], measured == 0 ? "0.000" : "240.000")
        }
    }

    func testCameraWorkloadDropsFreeformStatesAndNonfiniteOutOfRangeOrUnsupportedRates() throws {
        var wire = try envelope(["event": "camera_workload", "resourceMode": "PRIVATE_MODE",
            "captureState": "PRIVATE_CARD", "constraintState": "PRIVATE_DEVICE", "message": "PRIVATE_CONTENT"])
        for (target, camera) in [(-1.0, -1.0), (2, 240.001), (29.97, 241),
                                  (.infinity, .infinity), (.nan, .nan)] {
            wire.targetFPS = target; wire.cameraFPS = camera
            let record = try XCTUnwrap(ScannerDiagnosticRecord.validated(wire))
            XCTAssertTrue(record.fields.isEmpty)
        }
    }

    func testCameraWorkloadWireFieldsCannotBeSmuggledThroughOtherDiagnosticEvents() throws {
        for event in ["scan_stats", "pack_ready", "startup_failed", "recognition_snapshot"] {
            let record = try XCTUnwrap(ScannerDiagnosticRecord.validated(envelope([
                "event": event, "resourceMode": "reduced", "captureState": "manual", "targetFPS": 1,
                "cameraFPS": 30, "processingActive": false, "constraintState": "applied",
                "resource_mode": "PRIVATE_MODE", "camera_fps": "PRIVATE_VALUE"])))
            XCTAssertTrue(record.fields.isEmpty, "Workload fields belong only to camera_workload, not \(event)")
        }
    }

    func testCameraWorkloadStorageIndependentlyValidatesRedactsAndRespectsRecordingOptOut() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "CameraWorkloadDiagnostics." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        let expected = ["resource_mode": "reduced", "capture_state": "manual", "target_fps": "1",
            "camera_fps": "1.000", "processing_active": "false", "constraint_state": "applied"]
        log.record("web.camera_workload", expected.merging(["image": "PRIVATE_IMAGE", "card_name": "PRIVATE_CARD",
            "device_name": "PRIVATE_DEVICE", "body": "PRIVATE_RESPONSE", "token": "PRIVATE_TOKEN",
            "resourceMode": "PRIVATE_WIRE_MODE"]) { _, value in value })
        log.record("web.camera_workload", ["resource_mode": "PRIVATE_MODE", "capture_state": "PRIVATE_STATE",
            "constraint_state": "PRIVATE_CONSTRAINT", "target_fps": "30.0", "camera_fps": "241",
            "processing_active": "1"])
        for value in ["-1", "+1", "nan", "NaN", "infinity", "241", "240.001", "1e1", "1E1", " 1", "1 ",
                      "1.0000", "01", "00", "01.2", "1.", ".1", "1\n"] {
            XCTAssertFalse(DiagnosticScanFields.accepts("camera_fps", value), "Invalid measured rate: \(value)")
        }
        for value in ["-1", "+1", "10.0", "1e1", " 10", "10 ", "01", "2", "29.97", "PRIVATE_RATE"] {
            XCTAssertFalse(DiagnosticScanFields.accepts("target_fps", value), "Invalid target: \(value)")
        }
        for value in ["0", "0.000", "1", "1.0", "10.12", "30.000", "239.999", "240", "240.000"] {
            XCTAssertTrue(DiagnosticScanFields.accepts("camera_fps", value))
        }
        for value in ["0", "1", "10", "30"] {
            XCTAssertTrue(DiagnosticScanFields.accepts("target_fps", value))
        }

        let url = try log.export()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let content = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(content.contains("PRIVATE_"))
        let samples = try diagnosticRows(content).filter { $0["event"] as? String == "web.camera_workload" }
        XCTAssertEqual(samples.count, 2)
        XCTAssertEqual(samples.first?["fields"] as? [String: String], expected)
        XCTAssertEqual(samples.last?["fields"] as? [String: String], [:])

        let current = directory.appendingPathComponent("current.jsonl")
        let saved = try Data(contentsOf: current)
        defaults.set(false, forKey: "diagnosticsEnabled")
        log.record("web.camera_workload", expected)
        XCTAssertEqual(try Data(contentsOf: current), saved, "Opting out prevents even sanitized workload records")
    }

    func testCameraPreviewKeepsOnlyKnownDirectionsModesAndActions() {
        for action in ["playing", "wrong_facing", "unavailable", "recovery_started", "recovered",
                       "recovery_failed", "refocus_requested", "refocus_applied", "refocus_failed", "refocus_unsupported"] {
            let fields = ["capture_mode": "live", "requested_facing": "environment",
                          "detected_facing": "user", "camera_action": action]
            XCTAssertEqual(DiagnosticCameraPreviewFields.validated(fields), fields)
        }
        XCTAssertNil(DiagnosticCameraPreviewFields.validated(["capture_mode": "photo",
            "requested_facing": "unknown", "detected_facing": "environment", "camera_action": "playing"]))
    }

    func testCameraFailureDetailsKeepOnlyKnownReasonsOnFailedAttempts() throws {
        let base = ["capture_mode": "live", "requested_facing": "environment", "detected_facing": "unknown"]
        for action in ["unavailable", "recovery_failed", "playing"] {
            var fields = base
            fields["camera_action"] = action
            for code in ["permission", "wrong_facing", "constraints", "busy", "not_found", "playback", "unknown", "PRIVATE_ID"] {
                fields["camera_failure"] = code
                let safe = try XCTUnwrap(DiagnosticCameraPreviewFields.validated(fields))
                XCTAssertEqual(safe["camera_failure"], action == "playing" || code == "PRIVATE_ID" ? nil : code)
            }
        }
        let record = try XCTUnwrap(ScannerDiagnosticRecord.validated(envelope([
            "event": "startup_failed", "stage": "camera", "errorKind": "OverconstrainedError"
        ])))
        XCTAssertEqual(record.fields["reason"], "OverconstrainedError")
    }

    func testCameraDetailsRejectFreeTextAndRequireExplicitFeedbackConsent() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "CameraDetails." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        let event = "web.camera_preview"
        let expected = ["capture_mode": "photo", "requested_facing": "environment",
                        "detected_facing": "unknown", "camera_action": "refocus_applied"]
        for key in expected.keys {
            var malformed = expected
            malformed[key] = "PRIVATE_VALUE"
            log.record(event, malformed)
            malformed[key] = nil
            log.record(event, malformed)
        }
        XCTAssertNil(try log.recentCameraDetails())
        log.record(event, expected.merging(["device_id": "PRIVATE_ID", "label": "PRIVATE_CAMERA",
                                            "reason": "PRIVATE_TEXT", "game": "PRIVATE_GAME",
                                            "image": "PRIVATE_IMAGE"]) { _, extra in extra })
        log.record("web.camera_acquired", expected)
        let saved = try String(contentsOf: directory.appendingPathComponent("current.jsonl"), encoding: .utf8)
        let storedFields = try diagnosticRows(saved).compactMap { $0["fields"] as? [String: String] }
        XCTAssertEqual(storedFields, [expected, [:]])
        var draft = BetaFeedbackDraft(area: .scan, observed: "Preview stalled")
        let plain = try draft.report(version: "1", build: "163", os: "17") {
            XCTFail("Camera details require opt-in"); return ""
        }
        XCTAssertNil(plain.diagnostics)
        draft.includeDiagnostics = true
        let report = try draft.report(version: "1", build: "163", os: "17") {
            try XCTUnwrap(log.recentCameraDetails())
        }
        let submission = FeedbackSubmission(kind: .bug, screen: "Scanner", report: report, screenshot: nil)
        let details = try XCTUnwrap(submission.diagnostics)
        let rows = try diagnosticRows(details)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?["fields"] as? [String: String], expected)
        XCTAssertEqual(Set(try XCTUnwrap(rows.first).keys), ["event", "time", "fields"])
        XCTAssertFalse(details.contains("PRIVATE_"))
        XCTAssertFalse(report.summary.contains("detected_facing"))
        XCTAssertNil(submission.screenshot)
    }

    func testCameraDetailsStayWithinThisProfileAndExpireOrClearOnOptOut() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "CameraWindow." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = ShowDayClock()
        let first = UUID(), second = UUID(), switchAt = clock.date.addingTimeInterval(1)
        let log = DiagnosticLog(directory: directory, defaults: defaults, wallNow: { clock.date },
                                profileSession: { clock.date < switchAt ? first : second })
        func record(_ action: String) {
            log.record("web.camera_preview", ["capture_mode": "live", "requested_facing": "user",
                                             "detected_facing": "user", "camera_action": action])
        }
        record("recovery_failed")
        XCTAssertTrue(log.hasRecentCameraDetails)
        clock.date = switchAt
        XCTAssertNil(try log.recentCameraDetails())
        record("recovered")
        XCTAssertFalse(try XCTUnwrap(log.recentCameraDetails()).contains("recovery_failed"))
        for _ in 0..<15 { record("playing") }
        let details = try XCTUnwrap(log.recentCameraDetails())
        XCTAssertEqual(try diagnosticRows(details).count, 12)
        XCTAssertLessThanOrEqual(details.utf8.count, 16_000)
        XCTAssertFalse(details.contains(second.uuidString))
        clock.date.addTimeInterval(601)
        XCTAssertNil(try log.recentCameraDetails())
        record("refocus_requested")
        XCTAssertEqual(try diagnosticRows(XCTUnwrap(log.recentCameraDetails())).count, 1)
        log.setRecordingEnabled(false)
        record("refocus_failed")
        log.setRecordingEnabled(true)
        XCTAssertNil(try log.recentCameraDetails())
        record("recovery_started")
        try log.clear()
        XCTAssertNil(try log.recentCameraDetails())
    }

    func testPhotoLensDiagnosticsAreCategoricalAndScopedToPhotoPlayback() throws {
        let categories = ["native_preferred", "previous_rear", "different_rear", "system_selected"]
        for value in categories {
            let message = try envelope(["event": "video_playing", "captureMode": "photo", "photoLens": value,
                "elapsedMS": 12, "deviceId": "PRIVATE_ID", "label": "PRIVATE_CAMERA"])
            let record = try XCTUnwrap(ScannerDiagnosticRecord.validated(message))
            XCTAssertEqual(record.fields, ["elapsed_ms": "12", "photo_lens": value])
        }
        for (event, mode, value) in [("video_playing", "live", "native_preferred"),
                                     ("video_playing", "", "native_preferred"),
                                     ("camera_acquired", "photo", "previous_rear"),
                                     ("video_playing", "photo", "PRIVATE_CAMERA")] {
            let message = try envelope(["event": event, "captureMode": mode, "photoLens": value, "elapsedMS": 12])
            XCTAssertEqual(try XCTUnwrap(ScannerDiagnosticRecord.validated(message)).fields, ["elapsed_ms": "12"])
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "PhotoLensDiagnostics." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        log.record("web.video_playing", ["photo_lens": "native_preferred", "device_id": "PRIVATE_ID"])
        log.record("web.video_playing", ["photo_lens": "PRIVATE_CAMERA"])
        log.record("web.camera_acquired", ["photo_lens": "native_preferred"])
        let text = try String(contentsOf: directory.appendingPathComponent("current.jsonl"), encoding: .utf8)
        let fields = try diagnosticRows(text).map { $0["fields"] as? [String: String] }
        XCTAssertEqual(fields, [["photo_lens": "native_preferred"], [:], [:]])
        XCTAssertFalse(text.contains("PRIVATE_"))
    }

    func testCameraDeliveryKeepsObservedVideoFramesSeparateFromRequestedAndTrackRates() throws {
        let record = try XCTUnwrap(ScannerDiagnosticRecord.validated(envelope([
            "event": "camera_delivery", "deliveryState": "measured", "captureMode": "photo",
            "windowMS": 5000, "cameraOnMS": 5000, "deliveredFrames": 150, "frameWindowMS": 5033,
            "deliveredFPS": 29.8033, "targetFPS": 30, "cameraFPS": 60, "message": "PRIVATE_IMAGE"])))
        XCTAssertEqual(record.event, "web.camera_delivery")
        XCTAssertEqual(record.sampleEvery, 0, "Terminal short windows must not be sampled away")
        XCTAssertEqual(record.fields, ["delivery_state": "measured", "capture_mode": "photo",
            "delivery_window_ms": "5000", "camera_on_ms": "5000", "delivered_frames": "150",
            "frame_window_ms": "5033", "delivered_fps": "29.803"])
        XCTAssertNil(record.fields["target_fps"]); XCTAssertNil(record.fields["camera_fps"])
    }

    func testPendingAndUnsupportedCameraDeliveryNeverInventOrCopyAnFPS() throws {
        for state in ["pending", "unavailable"] {
            let record = try XCTUnwrap(ScannerDiagnosticRecord.validated(envelope([
                "event": "camera_delivery", "deliveryState": state, "windowMS": 250, "cameraOnMS": 250,
                "deliveredFrames": 0, "frameWindowMS": 100, "deliveredFPS": 30, "cameraFPS": 30,
                "captureMode": "PRIVATE_MODE"])))
            XCTAssertEqual(record.fields, ["delivery_state": state, "delivery_window_ms": "250", "camera_on_ms": "250"])
        }
        let unavailable = try XCTUnwrap(ScannerDiagnosticRecord.validated(envelope([
            "event": "camera_delivery", "deliveryState": "unavailable", "captureMode": "live", "cameraFPS": 30])))
        XCTAssertEqual(unavailable.fields, ["delivery_state": "unavailable", "capture_mode": "live"])
        XCTAssertEqual(DiagnosticCameraDeliveryFields.validated(unavailable.fields), unavailable.fields)
    }

    func testCameraDeliveryRejectsNonfiniteBoundsIncompleteWindowsAndFractionalFrameCounts() throws {
        let valid = try envelope(["event": "camera_delivery", "deliveryState": "measured",
            "windowMS": 5000, "cameraOnMS": 4999, "deliveredFrames": 150, "frameWindowMS": 5000, "deliveredFPS": 30])
        var invalid: [TCGBridgeEnvelope] = []
        var wire = valid; wire.windowMS = .nan; invalid.append(wire)
        wire = valid; wire.windowMS = 86_400_001; invalid.append(wire)
        wire = valid; wire.cameraOnMS = 5001; invalid.append(wire)
        wire = valid; wire.cameraOnMS = -1; invalid.append(wire)
        wire = valid; wire.deliveredFrames = 1.5; invalid.append(wire)
        wire = valid; wire.deliveredFrames = 1_000_001; invalid.append(wire)
        wire = valid; wire.frameWindowMS = 0; invalid.append(wire)
        wire = valid; wire.frameWindowMS = .infinity; invalid.append(wire)
        wire = valid; wire.deliveredFPS = 240.001; invalid.append(wire)
        wire = valid; wire.deliveredFPS = .nan; invalid.append(wire)
        wire = valid; wire.deliveredFPS = nil; invalid.append(wire)
        wire = valid; wire.deliveryState = "PRIVATE_STATE"; invalid.append(wire)
        for wire in invalid {
            XCTAssertTrue(try XCTUnwrap(ScannerDiagnosticRecord.validated(wire)).fields.isEmpty)
        }
    }

    func testDeliveryFieldsCannotBeSmuggledThroughOtherDiagnosticEventsOrChannels() throws {
        for event in ["scan_stats", "camera_workload", "pack_ready", "recognition_snapshot"] {
            let record = try XCTUnwrap(ScannerDiagnosticRecord.validated(envelope([
                "event": event, "deliveryState": "measured", "captureMode": "photo", "windowMS": 5000,
                "cameraOnMS": 5000, "deliveredFrames": 150, "frameWindowMS": 5000, "deliveredFPS": 30])))
            XCTAssertTrue(record.fields.isEmpty)
        }
        XCTAssertNil(ScannerDiagnosticRecord.validated(try envelope([
            "kind": "scan", "event": "camera_delivery", "deliveryState": "unavailable", "windowMS": 1, "cameraOnMS": 1])))
    }

    func testCameraDeliveryStorageValidatesGroupScopePrivacyAndDiagnosticOptOut() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "CameraDeliveryDiagnostics." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        let expected = ["delivery_state": "measured", "capture_mode": "live", "delivery_window_ms": "5000",
            "camera_on_ms": "5000", "delivered_frames": "150", "frame_window_ms": "5000", "delivered_fps": "30.000"]
        log.record("web.camera_delivery", expected.merging([
            "image": "PRIVATE_IMAGE", "message": "PRIVATE_CARD", "body": "PRIVATE_RESPONSE", "camera_fps": "60"
        ]) { _, value in value })
        log.record("web.camera_delivery", ["delivery_state": "unavailable", "delivery_window_ms": "100",
            "camera_on_ms": "100", "delivered_frames": "0", "frame_window_ms": "100", "delivered_fps": "30"])
        log.record("web.camera_delivery", ["delivery_state": "measured", "delivery_window_ms": "100",
            "camera_on_ms": "101", "delivered_frames": "3", "frame_window_ms": "100", "delivered_fps": "30"])
        log.record("web.scan_stats", expected)
        for invalid in ["-1", "+1", "01", "1.0", "1e1", " 1", "86400001", "PRIVATE_VALUE"] {
            XCTAssertFalse(DiagnosticCameraDeliveryFields.accepts("camera_on_ms", invalid, event: "web.camera_delivery"))
        }
        for invalid in ["-1", "nan", "1e1", "01", "240.001", "1.0000", "PRIVATE_VALUE"] {
            XCTAssertFalse(DiagnosticCameraDeliveryFields.accepts("delivered_fps", invalid, event: "web.camera_delivery"))
        }
        let url = try log.export()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(text.contains("PRIVATE_"))
        let rows = try diagnosticRows(text)
        let delivery = rows.filter { $0["event"] as? String == "web.camera_delivery" }
        XCTAssertEqual(delivery.count, 3)
        XCTAssertEqual(delivery[0]["fields"] as? [String: String], expected)
        XCTAssertEqual(delivery[1]["fields"] as? [String: String], ["delivery_state": "unavailable",
            "delivery_window_ms": "100", "camera_on_ms": "100"])
        XCTAssertEqual(delivery[2]["fields"] as? [String: String], [:])
        XCTAssertEqual(rows.first { $0["event"] as? String == "web.scan_stats" }?["fields"] as? [String: String], [:])
        let current = directory.appendingPathComponent("current.jsonl"), saved = try Data(contentsOf: current)
        defaults.set(false, forKey: "diagnosticsEnabled")
        log.record("web.camera_delivery", expected)
        XCTAssertEqual(try Data(contentsOf: current), saved)
    }

    func testCameraGeometryAndLightingDecodeIntoBoundedScalarFields() async throws {
        let wire = try envelope(["solid": true, "tracked": false, "borderRetry": true, "borderRetained": false, "scanStage": "full", "rawQuads": 12,
            "rejectedQuads": 3, "candidateQuads": 4, "selectedBase": 1, "quadSource": "selected",
            "quadAspect": 0.75, "quadArea": 0.51235, "quadSupport": 0.87, "meanLuma": 64.5,
            "lumaStd": 19.25, "matchDistance": 8.5, "matchGap": 4.75, "frames": 2, "backend": "worker"])
        let record = try XCTUnwrap(ScannerDiagnosticRecord.validated(wire))
        XCTAssertEqual(record.event, "web.scan_stats"); XCTAssertEqual(record.sampleEvery, 5)
        XCTAssertEqual(record.fields, ["solid": "true", "tracked": "false", "border_retry": "true", "border_retained": "false", "scan_stage": "full", "raw_quads": "12",
            "rejected_quads": "3", "candidate_quads": "4", "selected_base": "1", "quad_source": "selected",
            "quad_aspect": "0.750", "quad_area": "0.512", "quad_support": "0.870", "mean_luma": "64.500",
            "luma_std": "19.250", "match_distance": "8.500", "match_gap": "4.750", "frames": "2", "backend": "worker"])
    }

    func testMissingQuadAndKnownZeroMeasurementsRemainDistinctFromMissingFields() async throws {
        let record = try XCTUnwrap(ScannerDiagnosticRecord.validated(envelope(["solid": false, "scanStage": "none",
            "quadSource": "none", "candidateQuads": 0, "rawQuads": 0, "meanLuma": 0, "lumaStd": 0])))
        XCTAssertEqual(record.fields["solid"], "false"); XCTAssertEqual(record.fields["candidate_quads"], "0")
        XCTAssertEqual(record.fields["mean_luma"], "0.000"); XCTAssertEqual(record.fields["luma_std"], "0.000")
        XCTAssertNil(record.fields["quad_aspect"]); XCTAssertNil(record.fields["selected_base"])
    }

    func testNonfiniteOutOfRangeAndFractionalCountsAreDropped() async throws {
        var wire = try envelope()
        wire.rawQuads = .nan; wire.rejectedQuads = -1; wire.candidateQuads = 2.5; wire.selectedBase = 1_000_001
        wire.quadAspect = 1.001; wire.quadArea = -.infinity; wire.quadSupport = 2
        wire.meanLuma = 256; wire.lumaStd = -0.1; wire.matchDistance = .infinity; wire.matchGap = 101
        wire.scanMS = .nan; wire.captureMS = -1; wire.elapsedMS = 86_400_001; wire.frames = -1
        let record = try XCTUnwrap(ScannerDiagnosticRecord.validated(wire))
        XCTAssertTrue(record.fields.isEmpty)
    }

    func testScanAndStartupStagesUseIndependentEnumNamespaces() async throws {
        let scan = try XCTUnwrap(ScannerDiagnosticRecord.validated(envelope(["stage": "one", "scanStage": "quick"])))
        XCTAssertNil(scan.fields["stage"]); XCTAssertEqual(scan.fields["scan_stage"], "quick")
        let startup = try XCTUnwrap(ScannerDiagnosticRecord.validated(envelope(["event": "startup_failed", "stage": "camera",
            "scanStage": "full", "solid": true, "meanLuma": 40, "quadSource": "selected"])))
        XCTAssertEqual(startup.fields["stage"], "camera")
        XCTAssertNil(startup.fields["scan_stage"]); XCTAssertNil(startup.fields["mean_luma"])
        XCTAssertNil(startup.fields["solid"]); XCTAssertNil(startup.fields["quad_source"])
    }

    func testUntrustedEnumsEventNamesAndRecognitionPayloadsCannotBecomeDiagnostics() async throws {
        let wire = try envelope(["stage": "PRIVATE_CARD", "scanStage": "full.private", "quadSource": "PRIVATE_REF",
            "backend": "PRIVATE_PROVIDER", "errorKind": "PRIVATE_ERROR", "message": "PRIVATE_MESSAGE",
            "capturedImageBase64": "PRIVATE_IMAGE", "card_name": "PRIVATE_CARD", "token": "PRIVATE_TOKEN"])
        let record = try XCTUnwrap(ScannerDiagnosticRecord.validated(wire))
        XCTAssertTrue(record.fields.isEmpty)
        XCTAssertNil(ScannerDiagnosticRecord.validated(try envelope(["event": "scan_stats.PRIVATE_TOKEN"])))
        XCTAssertNil(ScannerDiagnosticRecord.validated(try envelope(["kind": "scan"])))
    }

    func testSettledSnapshotIsRecordedWithoutStatsSamplingDelay() async throws {
        let record = try XCTUnwrap(ScannerDiagnosticRecord.validated(envelope(["event": "recognition_snapshot",
            "scanStage": "one", "solid": true, "selectedBase": 0, "quadSource": "selected", "sampleAgeMS": 0])))
        XCTAssertEqual(record.event, "web.recognition_snapshot"); XCTAssertEqual(record.sampleEvery, 0)
        XCTAssertEqual(record.fields["scan_stage"], "one"); XCTAssertEqual(record.fields["selected_base"], "0")
        XCTAssertEqual(record.fields["sample_age_ms"], "0")
    }

    func testManualIssueMarkerKeepsOnlyKnownReasonAndBoundedSampleAge() async throws {
        for reason in ["top_loader", "dark_card", "wrong_border"] {
            let record = try XCTUnwrap(ScannerDiagnosticRecord.validated(envelope(["event": "scan_issue", "issueReason": reason,
                "sampleAgeMS": 1234, "quadSource": "detected", "solid": false, "quadAspect": 0.75])))
            XCTAssertEqual(record.event, "web.scan_issue"); XCTAssertEqual(record.sampleEvery, 0)
            XCTAssertEqual(record.fields["reason"], reason); XCTAssertEqual(record.fields["sample_age_ms"], "1234")
            XCTAssertEqual(record.fields["quad_aspect"], "0.750")
        }
        var invalid = try envelope(["event": "scan_issue", "issueReason": "PRIVATE_CARD"])
        for age in [-1.0, 600_001, 2.5, .infinity, .nan] {
            invalid.sampleAgeMS = age
            let record = try XCTUnwrap(ScannerDiagnosticRecord.validated(invalid))
            XCTAssertNil(record.fields["reason"]); XCTAssertNil(record.fields["sample_age_ms"])
        }
        let unrelated = try XCTUnwrap(ScannerDiagnosticRecord.validated(envelope(["event": "pack_ready", "issueReason": "top_loader", "sampleAgeMS": 5])))
        XCTAssertNil(unrelated.fields["reason"]); XCTAssertNil(unrelated.fields["sample_age_ms"])
        let stalePayloads: [[String: Any]] = [["sampleAgeMS": 15_001], [:]]
        for values in stalePayloads {
            var payload: [String: Any] = ["event": "scan_issue", "issueReason": "top_loader", "quadAspect": 0.75, "solid": false]
            payload.merge(values) { _, value in value }
            let stale = try XCTUnwrap(ScannerDiagnosticRecord.validated(envelope(payload)))
            XCTAssertEqual(stale.fields["reason"], "top_loader")
            XCTAssertNil(stale.fields["quad_aspect"]); XCTAssertNil(stale.fields["solid"])
        }
    }

    func testLegacyStartupCacheAndTimingFieldsStillPassValidation() async throws {
        let record = try XCTUnwrap(ScannerDiagnosticRecord.validated(envelope(["event": "pack_ready", "stage": "pack",
            "elapsedMS": 543.9, "downloadedBytes": 0, "cachedShards": 426, "cacheBackend": "native",
            "cacheState": "ok", "cacheSource": "cache", "storagePersisted": true])))
        XCTAssertEqual(record.fields, ["stage": "pack", "elapsed_ms": "543", "downloaded_bytes": "0", "cached_shards": "426",
            "cache_backend": "native", "cache": "ok", "source": "cache", "persisted": "true"])
        XCTAssertEqual(record.sampleEvery, 0)
    }

    func testDiagnosticExportPreservesGeometryAndDropsArbitraryTextAtStorageBoundary() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "ScannerDiagnosticsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        let record = try XCTUnwrap(ScannerDiagnosticRecord.validated(envelope(["scanStage": "full", "quadAspect": 0.75,
            "quadArea": 0.45, "meanLuma": 37, "solid": false, "candidateQuads": 0])))
        log.record(record.event, record.fields)
        for _ in 0..<3 { log.record(record.event, record.fields, sampleEvery: 5) }
        log.record("web.scan_stats", ["scan_stage": "PRIVATE_CARD", "quad_source": "PRIVATE_REF", "mean_luma": "PRIVATE_TOKEN",
            "quad_area": "2", "quad_support": "nan", "candidate_quads": "2.5", "solid": "PRIVATE_BOOL", "border_retry": "PRIVATE_BOOL", "border_retained": "1", "image": "PRIVATE_IMAGE"])
        let url = try log.export()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let content = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(content.contains("PRIVATE_"))
        let rows = try content.split(separator: "\n").map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        let samples = rows.filter { $0["event"] as? String == "web.scan_stats" }
        XCTAssertEqual(samples.count, 3, "The repeated sampled calls produce only one extra record")
        let fields = try XCTUnwrap(samples.first?["fields"] as? [String: String])
        XCTAssertEqual(fields["quad_aspect"], "0.750"); XCTAssertEqual(fields["mean_luma"], "37.000")
        XCTAssertEqual(fields["solid"], "false"); XCTAssertEqual(fields["candidate_quads"], "0")
        XCTAssertEqual((samples.last?["fields"] as? [String: String])?.count, 0)
    }
}

@MainActor private final class DiagnosticActivityTestClock {
    var uptime: TimeInterval = 100
    var reads = 0
}
