import Foundation
import Observation
import UIKit

/// A second, deliberately smaller schema than the device-wide diagnostic export.
/// Never upload a log file, arbitrary event name, error description or identifier.
struct FailureTrail: Codable {
    private struct Entry: Codable {
        let second: TimeInterval
        let text: String
    }

    static let window: TimeInterval = 1_800
    private static let triggers: Set<String> = [
        "storage.open_failed", "scanner.local_start_failed", "scanner.local_load_failed", "web.resource_missing",
        "web.injection_failed", "web.process_terminated", "web.startup_failed",
        "web.javascript_error", "web.javascript_rejection", "web.camera_interrupted",
        "bridge.result_rejected", "database.auto_check_failed", "persistence.failed",
        "persistence.copy_failed", "persistence.undo_failed", "budget.load_failed",
        "budget.save_failed", "inventory_import.save_failed", "show_inventory.draft_tag_save_failed",
        "inventory.remove_failed", "label.preview_save_failed", "list.delete_failed", "list.bulk_delete_failed", "list.outcome_failed"
    ]
    private static let context: Set<String> = [
        "activity.screen", "activity.action", "activity.outcome", "health.sample",
        "health.thermal_changed", "health.memory_warning", "local_server.starting", "local_server.ready",
        "local_server.failed", "scanner.local_retry", "scanner.local_recovered", "scanner.capture_mode",
        "web.load_started", "web.bridge_ready", "web.startup_started", "web.modules_ready",
        "web.index_ready", "web.pack_ready", "web.pack_cache_warning", "web.backend_ready",
        "web.camera_requested", "web.camera_acquired", "web.camera_preview", "web.video_playing",
        "web.scanner_ready", "web.stopped", "web.load_failed", "web.navigation_failed",
        "database.auto_check_started", "database.auto_check_completed", "database.auto_check_skipped",
        "recognition.choice", "add.saved", "add.undone", "batch.started", "batch.completed"
    ]
    private static let values: [String: Set<String>] = [
        "stage": ["modules", "index", "pack", "backend", "camera", "video", "scan"],
        "phase": ["manual", "automatic", "live", "photo"],
        "reason": ["NotFoundError", "NotReadableError", "OverconstrainedError", "TypeError", "RangeError",
                   "Error", "configuration", "runtime", "retry_exhausted", "not_retryable", "navigation_unavailable", "persistence_failed"],
        "cache": ["ok", "failed", "unavailable", "unknown"],
        "source": ["cache", "download", "mixed", "unknown"],
        "camera_action": ["playing", "wrong_facing", "unavailable", "recovery_started", "recovered", "recovery_failed"]
    ]

    private var entries: [Entry] = []
    private var lastSent: [String: TimeInterval] = [:]
    private(set) var elapsed: TimeInterval = 0

    mutating func advance(by seconds: TimeInterval) {
        guard seconds.isFinite, seconds > 0 else { return }
        elapsed += seconds
        let cutoff = elapsed - Self.window
        if let first = entries.first, first.second <= cutoff {
            entries.removeAll { $0.second <= cutoff }
        }
        let retryCutoff = elapsed - 60
        if !lastSent.isEmpty { lastSent = lastSent.filter { $0.value > retryCutoff } }
    }

    /// A failed load followed by a successful automatic retry, a cancelled
    /// operation, a denied permission or an empty recognition is not an incident.
    mutating func append(_ event: String, _ fields: [String: String]) -> Bool {
        let failure = Self.triggers.contains(event) ||
            (event == "psa.camera_failed" && ["configuration", "runtime"].contains(fields["reason"] ?? ""))
        guard failure || Self.context.contains(event) else { return false }
        if let reason = fields["reason"], ["AbortError", "NotAllowedError", "SecurityError", "cancelled"].contains(reason) {
            return false
        }
        if fields["domain"] == NSURLErrorDomain && fields["code"] == String(URLError.cancelled.rawValue) { return false }
        var parts = [event]
        for key in fields.keys.sorted() {
            guard let raw = fields[key] else { continue }
            switch key {
            case "activity_screen": guard DiagnosticActivityScreen(rawValue: raw) != nil else { continue }
            case "activity_action": guard DiagnosticActivityAction(rawValue: raw) != nil else { continue }
            case "thermal_level": guard DeviceThermalLevel(rawValue: raw) != nil else { continue }
            case "game":
                guard ["magic", "pokemon", "yugioh"].contains(raw) ||
                    (raw.hasPrefix("tcgp_") && TCGGameRegistry.isScannerKey("tcgp:" + String(raw.dropFirst(5)))) else { continue }
            case "code", "elapsed_ms", "native_memory_mb", "ui_lag_max_ms", "downloaded_bytes":
                guard let n = Int(raw), (-1_000_000...10_000_000_000).contains(n), String(n) == raw else { continue }
            default: guard Self.values[key]?.contains(raw) == true else { continue }
            }
            if parts.count < 9 { parts.append(key + "=" + raw) }
        }
        // Bound a burst without evicting the entire preceding half hour.
        let text = parts.joined(separator: " ")
        if !failure, let last = entries.last, last.text == text, elapsed - last.second < 2 { return false }
        if entries.count >= 720 {
            // Sample the older half only. Retain full detail near the failure.
            entries = stride(from: 0, to: 360, by: 2).map { entries[$0] } + Array(entries.suffix(360))
        }
        entries.append(Entry(second: elapsed, text: text))
        if event == "list.delete_failed", let save = lastSent["persistence.failed"], elapsed - save < 1 {
            return false
        }
        return failure && lastSent[event] == nil
    }

    mutating func didQueue(_ event: String) { lastSent[event] = elapsed }

    /// Keep whole lines, sampling earlier context when a busy session exceeds
    /// the feedback service's limit. Always keep the most recent events.
    func attachment(through end: TimeInterval, crash: Bool = false) -> String {
        var lines = entries.compactMap { row -> String? in
            let age = end - row.second
            guard age >= 0, age < Self.window else { return nil }
            return "-\(Int(age))s \(row.text)"
        }
        if crash { lines.append("-0s app.crash") }
        let original = lines.count
        while lines.reduce(0, { $0 + $1.utf8.count + 1 }) > 15_850 {
            let split = lines.count - min(30, lines.count / 2)
            guard split > 1 else { break }
            let older = stride(from: 0, to: split, by: 2).map { lines[$0] }
            lines = older + Array(lines.dropFirst(split))
        }
        let detail = original > lines.count ? " (sampled \(lines.count) of \(original) events)" : ""
        return "Up to 30 active minutes before failure\(detail)\n" + lines.joined(separator: "\n")
    }
}

/// Consent, the active-use clock and the retry queue belong to one seller.
/// The existing foreground health sample supplies the periodic local checkpoint.
@MainActor @Observable final class FailureReports {
    private struct Checkpoint: Codable {
        var trail = FailureTrail()
        var activeSince: Date?
        var savedAt = Date()
    }

    private static let consentKey = "failureReports.destination.v1"
    private let defaults: UserDefaults
    private let file: URL
    private let delivery: FailureDelivery
    private let uptime: () -> TimeInterval
    private let now: () -> Date
    @ObservationIgnored private var checkpoint = Checkpoint()
    @ObservationIgnored private var previousSession: (snapshot: Checkpoint, reopened: Date)?
    @ObservationIgnored private var pendingStartupFailure: String?
    @ObservationIgnored private var foreground = false
    @ObservationIgnored private var hasActivated = false
    @ObservationIgnored private var anchor: TimeInterval?
    private(set) var isEnabled: Bool
    var isAvailable: Bool { delivery.endpoint != nil }

    static func forProfile(_ profile: InventoryProfile) -> FailureReports {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--uitest-failure-reports") || args.contains("--uitest-no-failure-reports") {
            let prefix = "--uitest-failure-id="
            let id = args.first { $0.hasPrefix(prefix) }.flatMap { UUID(uuidString: String($0.dropFirst(prefix.count))) } ?? UUID()
            let name = "FailureTest-" + id.uuidString
            let host = args.contains("--uitest-no-failure-reports") ? nil : "feedback.example.test"
            let stub = FeedbackService(endpoint: FeedbackService.endpoint(forHost: host),
                                       deliver: { _ in FeedbackReceipt(number: 1, state: .open) })
            return FailureReports(directory: FileManager.default.temporaryDirectory.appendingPathComponent(name),
                                  defaults: UserDefaults(suiteName: name)!, service: stub)
        }
        #endif
        return FailureReports(directory: profile.directory.appendingPathComponent("FailureReports", isDirectory: true),
                              defaults: profile.defaults)
    }

    init(directory: URL, defaults: UserDefaults, service: FeedbackService = .configured,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.uptime = uptime
        self.now = now
        file = directory.appendingPathComponent("active.json")
        let queue = FailureDelivery(directory: directory.appendingPathComponent("Queue"), service: service)
        delivery = queue
        isEnabled = queue.endpoint != nil && defaults.string(forKey: Self.consentKey) == queue.endpoint?.absoluteString
        guard isEnabled else {
            if defaults.object(forKey: Self.consentKey) != nil { setEnabled(false) }
            return
        }
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(Checkpoint.self, from: data) {
            checkpoint = saved
            if saved.activeSince != nil { previousSession = (saved, now()) }
        }
    }

    func setEnabled(_ enabled: Bool) {
        if enabled, let endpoint = delivery.endpoint {
            guard !isEnabled else { return }
            clear()
            defaults.set(endpoint.absoluteString, forKey: Self.consentKey)
            isEnabled = true
            synchronize()
        } else {
            defaults.removeObject(forKey: Self.consentKey)
            isEnabled = false
            delivery.setActive(false)
            clear()
        }
    }

    func setForeground(_ active: Bool) {
        foreground = active
        synchronize()
    }

    private func synchronize() {
        let running = foreground && isEnabled
        if running && anchor == nil {
            hasActivated = true
            anchor = uptime()
            checkpoint.activeSince = now()
            persist()
        } else if !running && anchor != nil {
            advance()
            anchor = nil
            checkpoint.activeSince = nil
            persist()
        }
        delivery.setActive(running)
        if running, let event = pendingStartupFailure {
            pendingStartupFailure = nil
            record(event, [:])
        }
    }

    func clear() {
        delivery.clear()
        previousSession = nil
        pendingStartupFailure = nil
        checkpoint = Checkpoint()
        anchor = nil
        try? FileManager.default.removeItem(at: file)
        synchronize()
    }

    private func advance() {
        guard let anchor else { return }
        let current = uptime()
        checkpoint.trail.advance(by: current - anchor)
        self.anchor = current
        if let previousSession, checkpoint.trail.elapsed - previousSession.snapshot.trail.elapsed >= FailureTrail.window {
            self.previousSession = nil
        }
    }

    func record(_ event: String, _ fields: [String: String]) {
        guard anchor != nil else {
            // The profile and show stores can open before the first active scene.
            if isEnabled && !hasActivated && (event == "storage.open_failed" || event == "budget.load_failed") {
                pendingStartupFailure = event
            }
            return
        }
        advance()
        let trigger = checkpoint.trail.append(event, fields)
        if trigger { submit(event, trail: checkpoint.trail) }
        if trigger || event == "health.sample" || event == "web.load_started" { persist() }
    }

    /// An interrupted run alone is never a crash signal. A delayed OS report
    /// must identify the previous active interval close to its last heartbeat.
    func confirmCrash(_ report: DeviceMetricReport) {
        guard anchor != nil, let prior = previousSession,
              report.diagnosticFields.contains(where: { $0["health_report_kind"] == "crash" }) else { return }
        advance()
        let begin = Date(timeIntervalSinceReferenceDate: report.window.begin)
        let end = Date(timeIntervalSinceReferenceDate: report.window.end)
        guard previousSession != nil, let start = prior.snapshot.activeSince, begin >= start,
              end >= prior.snapshot.savedAt, end <= prior.reopened,
              end <= prior.snapshot.savedAt.addingTimeInterval(DeviceHealthMonitor.sampleInterval + 5) else { return }
        previousSession = nil
        var trail = prior.snapshot.trail
        trail.advance(by: end.timeIntervalSince(prior.snapshot.savedAt))
        submit("app.crash", trail: trail)
    }

    private func submit(_ event: String, trail: FailureTrail) {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        let summary = "Automatic failure report\nVersion \(version) (\(build)) · iOS \(UIDevice.current.systemVersion)\n\nWhat happened\n\(event)"
        let report = BetaFeedbackReport(summary: summary, diagnostics: trail.attachment(through: trail.elapsed, crash: event == "app.crash"))
        let submission = FeedbackSubmission(kind: .bug, screen: "Automatic failure", report: report, screenshot: nil)
        do {
            try delivery.enqueue(submission)
            checkpoint.trail.didQueue(event)
        } catch {
            // Leave the trigger eligible for the next occurrence. Never turn a
            // reporting failure into another automatic report.
        }
    }

    private func persist() {
        checkpoint.savedAt = now()
        do {
            var folder = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            try JSONEncoder().encode(checkpoint).write(to: file, options: [.atomic, .completeFileProtection])
        } catch {
            // Continuing in memory is safer than restoring an obsolete window.
            try? FileManager.default.removeItem(at: file)
        }
    }
}
