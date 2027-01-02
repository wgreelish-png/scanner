import Foundation
import Observation
import OSLog

/// Activity breadcrumbs describe navigation and readiness, never screen text,
/// card identities, prices, search input, images or Bluetooth payloads.
enum DiagnosticActivityKind: String, CaseIterable, Sendable {
    case screen, exit, action, state, outcome, issue
    var event: String { "activity." + rawValue }
}

enum DiagnosticActivityScreen: String, CaseIterable, Hashable, Sendable {
    case lists, scanHome, scanner, scanReview, manualSearch, manualConfirmation, listReview
    case cardEditor, cardResearch, research, settings, diagnostics, showHome, inventory
    case priceTags, labelSelection, labelDetails, labelReview, labelEditor, customLabels
    case labelQueue, labelPreview, labelProgress, printerSettings
    case transaction, transactionHistory, transactionDetail, inventoryImport
    case showBudget, inventoryDetail, inventorySelection
    case leftoverStock
}

enum DiagnosticActivityAction: String, CaseIterable, Sendable {
    case open, close, back, cancel, continueFlow, selectCard, changeSection
    case changePrinting, changeCondition, changeLanguage, retrySearch, retryPrice, refresh
    case openManualSearch, resumeScanner, pauseScanner, resetRecognition, openList, openConnection
    case addCard, addSucceeded, addFailed, undoAdd, addCopy, finishSession, openCard, addToInventory
    case openCustom, openBulk, openQueue, openPrinterSettings, selectCards, selectAll, clearSelection
    case reviewDetails, prepareLabels, editLabel, saveChanges, printLabels, pausePrinting, retryLabels
    case clearQueue, clearCompleted, refreshRoll, connectPrinter, searchPrinter, changeLayout, changePaper
    case previewLabel, finish, recordTransaction, confirmTransaction, addCards, removeCard
    case save, saved, failed, saveSucceeded, saveFailed, undoTransaction, openHistory, changeQuantity, markIssue
    case copyDiagnostics, exportDiagnostics, clearDiagnostics
    case refreshMissingPrices
    case fetchBaseline, finishCount, exportReplacement, exportComparison, resolveSKU, setCount, newCount, resumeCount
}

enum DiagnosticActivityBlockReason: String, CaseIterable, Sendable {
    case ready, noSelection, invalidInput, queueUnavailable, unfinishedQueue, rollReading
    case printerDisconnected, printerBusy, preparing, stockMismatch, notActive, unavailable, saving
}

struct DiagnosticActivityState: Equatable, Sendable {
    let selectedCount: Int?, labelCount: Int?, pendingCount: Int?, completedCount: Int?
    let failedCount: Int?, uncertainCount: Int?
    let previewReady: Bool?, isPreparing: Bool?, canProceed: Bool?, printerConnected: Bool?, rollReading: Bool?
    let blockReason: DiagnosticActivityBlockReason?
    let cardCount: Int?, searchHasText: Bool?, succeeded: Bool?

    init(selectedCount: Int? = nil, labelCount: Int? = nil, pendingCount: Int? = nil,
         completedCount: Int? = nil, failedCount: Int? = nil, uncertainCount: Int? = nil,
         previewReady: Bool? = nil, isPreparing: Bool? = nil, canProceed: Bool? = nil,
         printerConnected: Bool? = nil, rollReading: Bool? = nil, blockReason: DiagnosticActivityBlockReason? = nil,
         cardCount: Int? = nil, searchHasText: Bool? = nil, succeeded: Bool? = nil) {
        self.selectedCount = selectedCount; self.labelCount = labelCount; self.pendingCount = pendingCount
        self.completedCount = completedCount; self.failedCount = failedCount; self.uncertainCount = uncertainCount
        self.previewReady = previewReady; self.isPreparing = isPreparing; self.canProceed = canProceed
        self.printerConnected = printerConnected; self.rollReading = rollReading; self.blockReason = blockReason
        self.cardCount = cardCount; self.searchHasText = searchHasText; self.succeeded = succeeded
    }

    fileprivate var fields: [String: String] {
        var fields: [String: String] = [:]
        let counts = [("selected_count", selectedCount), ("label_count", labelCount),
            ("pending_count", pendingCount), ("completed_count", completedCount),
            ("failed_count", failedCount), ("uncertain_count", uncertainCount), ("card_count", cardCount)]
        for (key, value) in counts {
            if let value { fields[key] = String(max(0, min(1_000_000, value))) }
        }
        let flags = [("preview_ready", previewReady), ("is_preparing", isPreparing), ("can_proceed", canProceed),
            ("printer_connected", printerConnected), ("roll_reading", rollReading),
            ("search_has_text", searchHasText), ("succeeded", succeeded)]
        for (key, value) in flags { if let value { fields[key] = String(value) } }
        if let blockReason { fields["block_reason"] = blockReason.rawValue }
        return fields
    }
}

enum DiagnosticActivityFields {
    static let counts: Set<String> = ["selected_count", "label_count", "pending_count", "completed_count",
        "failed_count", "uncertain_count", "card_count", "activity_suppressed"]
    static let flags: Set<String> = ["preview_ready", "is_preparing", "can_proceed", "printer_connected",
        "roll_reading", "search_has_text", "succeeded"]
    static let keys = counts.union(flags).union(["activity_screen", "activity_action", "from_screen",
        "block_reason", "activity_sequence", "activity_uptime_ms", "activity_gap_ms"])

    static func accepts(_ key: String, _ value: String, event: String) -> Bool {
        guard event.hasPrefix("activity.") else { return !keys.contains(key) }
        switch key {
        case "activity_screen", "from_screen": return DiagnosticActivityScreen(rawValue: value) != nil
        case "activity_action": return DiagnosticActivityAction(rawValue: value) != nil
        case "block_reason": return DiagnosticActivityBlockReason(rawValue: value) != nil
        case "activity_sequence": return integer(value, maximum: 1_000_000_000)
        case "activity_uptime_ms": return integer(value, maximum: 9_000_000_000_000)
        case "activity_gap_ms": return integer(value, maximum: 3_600_000)
        default:
            if counts.contains(key) { return integer(value, maximum: 1_000_000) }
            return flags.contains(key) && (value == "true" || value == "false")
        }
    }

    private static func integer(_ text: String, maximum: UInt64) -> Bool {
        guard let value = UInt64(text), value <= maximum else { return false }
        return String(value) == text
    }
}

/// A second check at storage keeps the newly allowlisted scan fields numeric or
/// enum-only even if another caller accidentally supplies arbitrary text.
enum DiagnosticScanFields {
    static func accepts(_ key: String, _ value: String) -> Bool {
        if key == "resource_mode" { return ["normal", "reduced", "cooling"].contains(value) }
        if key == "capture_state" { return ["live", "review", "manual", "prompt", "stopped"].contains(value) }
        if key == "constraint_state" { return ["pending", "applied", "unsupported", "failed", "inactive"].contains(value) }
        if key == "processing_active" { return value == "true" || value == "false" }
        if key == "target_fps" { return ["0", "1", "10", "30"].contains(value) }
        if key == "camera_fps" {
            guard value.range(of: #"\A(?:0|[1-9][0-9]{0,2})(?:\.[0-9]{1,3})?\z"#, options: .regularExpression) != nil,
                  let fps = Double(value), fps.isFinite else { return false }
            return (0...240).contains(fps)
        }
        if key == "method" { return ["direct", "server"].contains(value) }
        if ["solid", "tracked", "border_retry", "border_retained"].contains(key) { return value == "true" || value == "false" }
        if key == "scan_stage" { return ["none", "one", "quick", "full"].contains(value) }
        if key == "quad_source" { return ["none", "detected", "selected"].contains(value) }
        if key == "shape" { return ["missing", "object", "array", "null", "string", "number", "boolean"].contains(value) }
        let integers: Set<String> = ["raw_quads", "rejected_quads", "candidate_quads", "selected_base", "sample_age_ms", "record_index", "page", "total", "priced_records", "unpriced_records", "invalid_price_records", "observed_count", "entry_limit"]
        let maxima: [String: Double] = ["quad_aspect": 1, "quad_area": 1, "quad_support": 1,
            "mean_luma": 255, "luma_std": 128, "match_distance": 100, "match_gap": 100, "sample_age_ms": 600_000]
        guard integers.contains(key) || maxima[key] != nil else { return true }
        guard let number = Double(value), number.isFinite, (0...(maxima[key] ?? 1_000_000)).contains(number) else { return false }
        return !integers.contains(key) || number.rounded(.towardZero) == number
    }
}

/// Keep review decisions separate from card content. Use the same schema for
/// WebKit messages, native log writes and counting choices from retained files.
enum DiagnosticReviewFields {
    static let events: Set<String> = ["web.recognition_plugin", "web.recognition_review", "web.ambiguous_review",
        "recognition.choice", "recognition.choice_undone", "inventory_import.previewed", "inventory_import.confirmed"]

    static func validated(_ event: String, _ fields: [String: String]) -> [String: String]? {
        func number(_ key: String, _ range: ClosedRange<Int>) -> Int? {
            guard let text = fields[key], let value = Int(text), range.contains(value),
                  text == String(value) else { return nil }
            return value
        }
        func selected(_ names: Set<String>) -> [String: String] {
            fields.filter { names.contains($0.key) }
        }
        if let mode = fields["capture_mode"], !["live", "photo"].contains(mode) { return nil }
        switch event {
        case "web.recognition_plugin", "web.recognition_review":
            guard fields["capture_mode"] != nil, let decision = fields["decision"],
                  number("elapsed_ms", 0...60_000) != nil else { return nil }
            let isPlugin = event == "web.recognition_plugin"
            if isPlugin {
                guard let plugin = fields["plugin"], ["collector", "variants"].contains(plugin),
                      ["unsupported", "unavailable", "unchanged", "suggested", "conflict", "timeout",
                       "cancelled", "error", "missing_input"].contains(decision) else { return nil }
            } else {
                guard ["promoted", "unchanged", "single", "missing_input", "unavailable", "below_threshold",
                       "timeout", "cancelled", "error"].contains(decision) else { return nil }
            }
            var safe = selected(["capture_mode", "decision", "elapsed_ms"])
            if isPlugin { safe["plugin"] = fields["plugin"] }
            if decision == "promoted" || decision == "suggested" || (decision == "conflict" && fields["candidate_index"] != nil) {
                guard number("candidate_index", 1...4) != nil else { return nil }
                safe["candidate_index"] = fields["candidate_index"]
            }
            return safe
        case "web.ambiguous_review":
            guard number("frames", 1...1_000_000) != nil, number("elapsed_ms", 0...60_000) != nil else { return nil }
            return selected(["frames", "elapsed_ms"])
        case "recognition.choice", "recognition.choice_undone":
            // Both identifiers are random, local to this scan and save.
            guard let choice = fields["choice_id"], UUID(uuidString: choice) != nil,
                  let episode = fields["episode"], UUID(uuidString: episode) != nil else { return nil }
            if event == "recognition.choice_undone" { return selected(["choice_id", "episode"]) }
            guard fields["source"] == "visual", let accepted = fields["accepted"], ["true", "false"].contains(accepted),
                  let count = number("candidates", 1...5), number("candidate_index", 0...(count - 1)) != nil,
                  number("first_confidence", 0...100) != nil, number("selected_confidence", 0...100) != nil else { return nil }
            return selected(["choice_id", "episode", "source", "capture_mode", "accepted", "candidates",
                             "candidate_index", "first_confidence", "selected_confidence"])
        case "inventory_import.previewed", "inventory_import.confirmed":
            guard let mode = fields["import_mode"], ["merge", "replace"].contains(mode),
                  let before = number("before_quantity", 0...1_000_000_000),
                  let after = number("after_quantity", 0...1_000_000_000),
                  let added = number("added_quantity", 0...1_000_000_000),
                  let removed = number("removed_quantity", 0...before), before - removed + added == after else { return nil }
            return selected(["import_mode", "before_quantity", "after_quantity", "added_quantity", "removed_quantity"])
        default:
            return nil
        }
    }
}

/// Requested direction is not proof of the actual lens. Never put a device
/// label, ID, image, focus point or WebKit error string into camera feedback.
enum DiagnosticCameraPreviewFields {
    static let event = "web.camera_preview"
    private static let actions: Set<String> = [
        "playing", "wrong_facing", "unavailable", "recovery_started", "recovered", "recovery_failed",
        "refocus_requested", "refocus_applied", "refocus_failed", "refocus_unsupported"
    ]

    static func validated(_ fields: [String: String]) -> [String: String]? {
        guard let requested = fields["requested_facing"], ["environment", "user"].contains(requested),
              let detected = fields["detected_facing"], ["environment", "user", "unknown"].contains(detected),
              let mode = fields["capture_mode"], ["live", "photo"].contains(mode),
              let action = fields["camera_action"], actions.contains(action) else { return nil }
        var safe = ["requested_facing": requested, "detected_facing": detected,
                    "capture_mode": mode, "camera_action": action]
        if action == "unavailable" || action == "recovery_failed",
           let raw = fields["camera_failure"], let failure = ScannerCameraFailure(rawValue: raw) {
            safe["camera_failure"] = failure.rawValue
        }
        return safe
    }
}

/// Aggregate camera delivery facts are accepted only on their own event. Track
/// settings remain separate from RVFC frame counters, and unsupported sampling
/// must never grow a made-up zero or requested FPS measurement.
enum DiagnosticCameraDeliveryFields {
    static let keys: Set<String> = ["delivery_state", "delivery_window_ms", "camera_on_ms",
        "delivered_frames", "frame_window_ms", "delivered_fps", "capture_mode", "photo_lens"]

    static func accepts(_ key: String, _ value: String, event: String) -> Bool {
        guard keys.contains(key) else { return true }
        if key == "photo_lens" {
            return event == "web.video_playing" && ["native_preferred", "previous_rear", "different_rear", "system_selected"].contains(value)
        }
        guard event == "web.camera_delivery" else { return false }
        switch key {
        case "capture_mode": return ["live", "photo"].contains(value)
        case "delivery_state": return ["measured", "pending", "unavailable"].contains(value)
        case "delivery_window_ms", "camera_on_ms", "frame_window_ms": return integer(value, maximum: 86_400_000)
        case "delivered_frames": return integer(value, maximum: 1_000_000)
        case "delivered_fps":
            guard value.range(of: #"\A(?:0|[1-9][0-9]{0,2})(?:\.[0-9]{1,3})?\z"#, options: .regularExpression) != nil,
                  let fps = Double(value), fps.isFinite else { return false }
            return (0...240).contains(fps)
        default: return false
        }
    }

    static func validated(_ fields: [String: String]) -> [String: String] {
        guard let state = fields["delivery_state"], ["measured", "pending", "unavailable"].contains(state) else { return [:] }
        var result = ["delivery_state": state]
        if let mode = fields["capture_mode"], ["live", "photo"].contains(mode) { result["capture_mode"] = mode }
        if state == "unavailable", fields["delivery_window_ms"] == nil, fields["camera_on_ms"] == nil { return result }
        guard let window = fields["delivery_window_ms"], integer(window, maximum: 86_400_000),
              let cameraOn = fields["camera_on_ms"], integer(cameraOn, maximum: 86_400_000),
              let windowValue = UInt64(window), let onValue = UInt64(cameraOn), onValue <= windowValue else { return [:] }
        result["delivery_window_ms"] = window; result["camera_on_ms"] = cameraOn
        guard state == "measured" else { return result }
        guard let frames = fields["delivered_frames"], integer(frames, maximum: 1_000_000),
              let frameWindow = fields["frame_window_ms"], integer(frameWindow, maximum: 86_400_000), frameWindow != "0",
              let fps = fields["delivered_fps"], accepts("delivered_fps", fps, event: "web.camera_delivery") else { return [:] }
        result["delivered_frames"] = frames; result["frame_window_ms"] = frameWindow; result["delivered_fps"] = fps
        return result
    }

    private static func integer(_ text: String, maximum: UInt64) -> Bool {
        guard let value = UInt64(text), value <= maximum else { return false }
        return String(value) == text
    }
}

/// Printer transport diagnostics describe byte counts and command identifiers,
/// never packet contents, Bluetooth names or device identifiers. Validate at
/// storage as well as at the native caller so accidental free-form values drop.
enum DiagnosticPrinterFields {
    static let timingKeys: Set<String> = ["transfer_elapsed_ms", "plan_encode_ms", "packet_encode_ms", "packet_pacing_ms",
        "att_ack_wait_ms", "printer_reply_wait_ms", "status_poll_ms", "status_backoff_ms", "print_start_ms",
        "print_end_ms", "previous_job_gap_ms", "roll_read_ms", "preparation_elapsed_ms", "render_elapsed_ms",
        "approval_save_ms", "queue_save_ms"]
    static let batchingBounds: [String: UInt64] = [
        "image_write_count": 1_000_000, "image_batch_count": 1_000_000,
        "image_batched_packets": 1_000_000, "group_image_writes": 1_000_000,
        "image_max_write_bytes": 65_535, "image_batch_limit": 256, "image_batch_frame_limit": 16,
        "image_requested_byte_limit": 256, "image_pacing_ms": 50
    ]
    static let batchingKeys = Set(batchingBounds.keys)
    static let rollKeys: Set<String> = ["roll_read_result", "roll_read_error", "roll_detection_result", "roll_product_code",
        "label_width_mm", "label_height_mm", "label_feed_dots", "label_head_dots"]

    static func accepts(_ key: String, _ value: String, event: String? = nil) -> Bool {
        if timingKeys.contains(key) { return acceptsInteger(value, maximum: 3_600_000) }
        if let maximum = batchingBounds[key] { return acceptsInteger(value, maximum: maximum) }
        if rollKeys.contains(key) { return acceptsRoll(key, value, event: event) }
        if key == "elapsed_ms", event?.hasPrefix("label.") == true {
            return acceptsInteger(value, maximum: 3_600_000)
        }
        if ["label.preparation_summary", "label.group_transfer", "label.transfer_summary"].contains(event ?? ""),
           ["page", "total", "quantity"].contains(key) {
            return acceptsInteger(value, maximum: 250)
        }
        if event == "label.preparation_summary", key == "phase" {
            return ["completed", "failed", "reused_queue"].contains(value)
        }
        if event == "label.group_transfer", key == "accepted" { return value == "true" || value == "false" }
        switch key {
        case "request_code", "response_code", "last_response_code", "protocol_version":
            return acceptsInteger(value, maximum: 255)
        case "printer_model":
            return acceptsInteger(value, maximum: 65_535)
        case "sent_bytes", "notification_bytes", "notification_count", "packet_count":
            return acceptsInteger(value, maximum: 1_000_000)
        case "native_groups", "native_copies", "print_start_count", "print_end_count", "render_count", "raster_reuse_count":
            return acceptsInteger(value, maximum: 250)
        case "image_packets", "request_count", "status_polls", "group_image_packets", "group_requests":
            return acceptsInteger(value, maximum: 1_000_000)
        case "wire_bytes", "group_wire_bytes":
            return acceptsInteger(value, maximum: 100_000_000)
        case "write_mode":
            return ["acknowledged", "unacknowledged"].contains(value)
        case "print_task":
            return ["legacy_serial", "declared_serial", "buffered_copies"].contains(value)
        case "command_path":
            return ["d110", "d110m_b1", "d110m_v4"].contains(value)
        case "preparation_kind":
            return ["inventory", "custom"].contains(value)
        case "preparation_stage":
            return ["preview", "queue"].contains(value)
        case "roll_read_source":
            return ["cache", "read", "in_flight", "forced", "unavailable"].contains(value)
        case "connection_end_source":
            return ["replace_connection", "manual_disconnect", "stop_requested", "print_cancelled",
                    "required_failure", "request_cancelled"].contains(value)
        default:
            return true
        }
    }

    private static func acceptsRoll(_ key: String, _ value: String, event: String?) -> Bool {
        switch key {
        case "roll_read_result":
            return event == "label.roll_read" && ["response", "no_roll", "failed"].contains(value)
        case "roll_read_error":
            return event == "label.roll_read" && ["responseTimeout", "printerBusy", "cancelled", "unsupportedResponse",
                "notActive", "notConnected", "connectionLost", "writeFailed", "other"].contains(value)
        default:
            guard event == "label.roll_detection" else { return false }
            switch key {
            case "roll_detection_result":
                return ["matched", "unknown_product", "media_mismatch", "unavailable", "invalidated"].contains(value)
            case "roll_product_code":
                // This is a nonunique catalog SKU, not a tag UID or roll serial.
                // Keep leading zeros rather than parsing the product as an integer.
                return (1...32).contains(value.utf8.count) && value.utf8.allSatisfy { (48...57).contains($0) }
            case "label_width_mm", "label_height_mm":
                guard value.range(of: #"\A(?:0|[1-9][0-9]{0,2})(?:\.[0-9]{1,6})?\z"#, options: .regularExpression) != nil,
                      let millimeters = Double(value), millimeters.isFinite else { return false }
                return millimeters > 0 && millimeters <= 100
            case "label_feed_dots":
                return acceptsInteger(value, maximum: 800) && value != "0"
            case "label_head_dots":
                return value == "96"
            default:
                return false
            }
        }
    }

    private static func acceptsInteger(_ value: String, maximum: UInt64) -> Bool {
        guard let number = UInt64(value), number <= maximum else { return false }
        // Native String(integer) values are canonical decimal text. Reject
        // signs, whitespace, fractions, exponent notation and padded strings.
        return String(number) == value
    }
}

/// Health diagnostics contain bounded aggregate measurements and fixed states,
/// never raw OS reports, device identifiers, temperatures or user content.
enum DiagnosticHealthFields {
    static let keys: Set<String> = ["thermal_level", "low_power_mode", "process_scope", "native_memory_mb",
        "native_cpu_ms", "sample_window_ms", "battery_state", "battery_percent", "ui_lag_count",
        "ui_lag_max_ms", "memory_warning_count", "health_report_kind", "health_report_count", "health_report_window_s"]

    static func accepts(_ key: String, _ value: String) -> Bool {
        switch key {
        case "thermal_level": return ["nominal", "fair", "serious", "critical", "unknown"].contains(value)
        case "low_power_mode": return value == "true" || value == "false"
        case "process_scope": return value == "native_app"
        case "battery_state": return ["unknown", "unplugged", "charging", "full"].contains(value)
        case "health_report_kind": return ["crash", "hang", "cpu_exception", "disk_write_exception"].contains(value)
        case "native_memory_mb": return integer(value, maximum: 65_536)
        case "native_cpu_ms", "sample_window_ms": return integer(value, maximum: 3_600_000)
        case "battery_percent": return integer(value, maximum: 100)
        case "ui_lag_count", "memory_warning_count": return integer(value, maximum: 10_000)
        case "ui_lag_max_ms": return integer(value, maximum: 60_000)
        case "health_report_count": return integer(value, maximum: 1_000)
        case "health_report_window_s": return integer(value, maximum: 604_800)
        default: return true
        }
    }

    private static func integer(_ text: String, maximum: UInt64) -> Bool {
        guard let value = UInt64(text), value <= maximum else { return false }
        return String(value) == text
    }
}

/// Only fixed classifications and numeric status/timing values leave a service
/// client. Never copy response messages, request URLs or credential values here.
enum ServiceDiagnosticFields {
    enum Phase: String, Sendable {
        case setup, researchMeta = "research_meta", serverHealth = "server_health", researchProduct = "research_product"
        case opportunitiesMeta = "opportunities_meta", opportunitiesProduct = "opportunities_product"
    }
    static func failure(_ error: Error) -> [String: String] {
        if let error = error as? MarketPricingFailure {
            switch error {
            case .accessRejected(let code):
                var fields = ["domain": "market", "reason": "access_rejected"]
                if (100...599).contains(code) { fields["code"] = String(code) }
                return fields
            case .publicPageUnavailable: return ["domain": "market", "reason": "public_page_unavailable"]
            }
        }
        if let error = error as? BetaAPIIndexValidationFailure { return error.diagnosticFields }
        if let error = error as? CardShowInventoryFailure {
            return ["domain": "inventory", "reason": error.diagnosticReason]
        }
        if let error = error as? BetaAPICadenceFailure {
            switch error {
            case .invalidRequest: return ["domain": "beta", "reason": "invalid_request"]
            case .invalidResponse: return ["domain": "beta", "reason": "invalid_response"]
            case .unsupportedIndex: return ["domain": "beta", "reason": "unsupported_index"]
            case .responseTooLarge: return ["domain": "beta", "reason": "response_too_large"]
            case .networkUnavailable: return ["domain": "beta", "reason": "network_unavailable"]
            case .httpStatus(let code):
                var fields = ["domain": "beta", "reason": "http_failure"]
                if (100...599).contains(code) { fields["code"] = String(code) }
                return fields
            }
        }
        if let error = error as? OpenAPIPricingFailure {
            let reason: String
            var status: Int?
            switch error {
            case .httpStatus(let code): reason = "http_failure"; status = code
            case .invalidResponse: reason = "invalid_response"
            case .responseTooLarge: reason = "response_too_large"
            case .unsupportedCard: reason = "unsupported_card"
            case .catalogUnavailable: reason = "catalog_mapping_missing"
            }
            var fields = ["domain": "openapi", "reason": reason]
            if let status, (100...599).contains(status) { fields["code"] = String(status) }
            return fields
        }
        if let error = error as? OpportunitiesFailure {
            let reason: String
            var status: Int?
            switch error {
            case .notConfigured: reason = "server_not_configured"
            case .directNotConfigured: reason = "direct_credentials_missing"
            case .unsupportedCard: reason = "unsupported_card"
            case .catalogUnavailable: reason = "catalog_mapping_missing"
            case .authorizationRequired: reason = "device_token_rejected"; status = 401
            case .directAuthorizationRequired: reason = "beta_credentials_rejected"; status = 401
            case .accessDenied: reason = "access_denied"; status = 403
            case .notCovered: reason = "product_not_covered"
            case .skuNotCovered: reason = "exact_sku_not_covered"
            case .invalidResponse: reason = "invalid_response"
            case .responseTooLarge: reason = "response_too_large"
            case .networkUnavailable: reason = "network_unavailable"
            case .rateLimited: reason = "rate_limited"; status = 429
            case .serviceUnavailable(let code): reason = "service_unavailable"; status = code
            }
            var fields = ["domain": "opportunities", "reason": reason]
            if let status, (100...599).contains(status) { fields["code"] = String(status) }
            return fields
        }
        if let error = error as? PSACertificateFailure {
            let reason: String
            switch error {
            case .invalidCertificate: reason = "invalid_certificate"
            case .notConfigured: reason = "adapter_not_configured"
            case .notFound: reason = "certificate_not_found"
            case .invalidResponse: reason = "invalid_certificate_response"
            case .unavailable: reason = "certificate_unavailable"
            }
            return ["domain": "psa", "reason": reason]
        }
        if let error = error as? ResearchFailure {
            let reason: String
            var status: Int?
            switch error {
            case .notConfigured: reason = "server_not_configured"
            case .directNotConfigured: reason = "direct_credentials_missing"
            case .unsupportedCard: reason = "unsupported_card"
            case .catalogUnavailable: reason = "catalog_mapping_missing"
            case .authorizationRequired: reason = "device_token_rejected"; status = 401
            case .directAuthorizationRequired: reason = "research_credentials_rejected"; status = 401
            case .accessDenied: reason = "access_denied"; status = 403
            case .notCovered: reason = "not_covered"
            case .invalidResponse: reason = "invalid_response"
            case .responseTooLarge: reason = "response_too_large"
            case .networkUnavailable: reason = "network_unavailable"
            case .serviceUnavailable(let code): reason = "service_unavailable"; status = code
            }
            var fields = ["domain": "research", "reason": reason]
            if let status, (100...599).contains(status) { fields["code"] = String(status) }
            return fields
        }
        if let error = error as? ResearchConnectionFailure {
            let reason: String
            switch error {
            case .invalidConfiguration: reason = "invalid_connection_settings"
            case .storage: reason = "keychain_unavailable"
            case .invalidResponse: reason = "invalid_connection_response"
            }
            return ["domain": "research_connection", "reason": reason]
        }
        if error is CancellationError { return ["domain": "request", "reason": "cancelled"] }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return ["domain": "network", "reason": "transport_error", "code": String(ns.code)] }
        return ["domain": "request", "reason": "unclassified_failure"]
    }

    static func record(_ event: String, method: ResearchAccessMethod, phase: Phase,
                       status: Int? = nil, started: Date? = nil, error: Error? = nil) async {
        guard !Task.isCancelled else { return }
        var fields = error.map(failure) ?? [:]
        fields["method"] = method.rawValue; fields["phase"] = phase.rawValue
        if let status, (100...599).contains(status) { fields["code"] = String(status) }
        if let started { fields["elapsed_ms"] = String(Int(max(0, min(3_600_000, Date().timeIntervalSince(started) * 1_000)))) }
        let safeFields = fields
        await MainActor.run {
            guard !Task.isCancelled else { return }
            DiagnosticLog.shared.record(event, safeFields)
        }
    }
}

private struct DiagnosticShowRecordingWindow: Codable, Equatable {
    let start: Date
    var end: Date?
}

private struct DiagnosticShowDay {
    var replacementScans = 0
    var additiveScans = 0
    var copies = 0
    var knownRows = 0
    var scansWithoutRowCount = 0
    var keep = 0
    var replace = 0
    var review = 0
    var unchecked = 0
    var unknown = 0
    var sales = 0
    var purchases = 0
    var trades = 0
    var reversals = 0

    mutating func include(_ scan: ShowInventoryFinishedScan) {
        switch scan.mode {
        case .replace: replacementScans += 1
        case .add: additiveScans += 1
        }
        copies += scan.totalCopies
        if let rows = scan.rowCount { knownRows += rows } else { scansWithoutRowCount += 1 }
        if let tags = scan.tags {
            keep += tags.keep
            replace += tags.replace
            review += tags.review
            unchecked += tags.unchecked
        } else {
            unknown += scan.totalCopies
        }
    }

    var fields: [String: String] {
        ["completed_scans": replacementScans + additiveScans, "replacement_scans": replacementScans,
         "additive_scans": additiveScans, "scanned_copies": copies, "known_scan_rows": knownRows,
         "scans_without_row_count": scansWithoutRowCount, "tags_keep": keep, "tags_replace": replace,
         "tags_review": review, "tags_unchecked": unchecked, "tags_unknown": unknown,
         "sales_recorded": sales, "purchases_recorded": purchases, "trades_recorded": trades,
         "transactions_reversed": reversals].mapValues { String($0) }
    }
}

/// Local, bounded JSON-lines diagnostics. Callers supply event codes, never user content.
@MainActor @Observable final class DiagnosticLog {
    static let shared = DiagnosticLog(showStore: { ShowBudgetStore.shared })
    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    #if DEBUG
    private static let console = Logger(subsystem: Bundle.main.bundleIdentifier ?? "CardShowScanner", category: "Diagnostics")
    #endif
    private(set) var storageFailed = false
    @ObservationIgnored private(set) var failureReports: FailureReports?
    @ObservationIgnored private var foreground = false

    func attach(_ reports: FailureReports) {
        failureReports?.setForeground(false)
        failureReports = reports
        if !enabled { reports.setEnabled(false) }
        reports.setForeground(foreground)
    }

    func setForeground(_ active: Bool) {
        foreground = active
        if !enabled { failureReports?.setEnabled(false) }
        failureReports?.setForeground(active)
    }
    private let directory: URL
    private let maximumBytes: Int
    private let defaults: UserDefaults
    private let run = UUID().uuidString
    private var lastSamples: [String: Date] = [:]
    private static let showWindowsKey = "diagnosticShowRecordingWindows"
    @ObservationIgnored private var showWindows: [DiagnosticShowRecordingWindow] = []
    @ObservationIgnored private let showStore: (@MainActor () -> ShowBudgetStore)?
    @ObservationIgnored private let wallNow: @MainActor () -> Date
    @ObservationIgnored private let profileSession: @MainActor () -> UUID
    @ObservationIgnored private var previewHistory: [(session: UUID, time: Date, fields: [String: String])] = []
    @ObservationIgnored private let activityNow: @MainActor () -> TimeInterval
    @ObservationIgnored private var activitySequence = 0
    @ObservationIgnored private var activityLastTime: TimeInterval?
    @ObservationIgnored private var activityWindowStart: TimeInterval?
    @ObservationIgnored private var activityWindowCount = 0
    @ObservationIgnored private var activitySuppressed = 0
    @ObservationIgnored private var activityScreen: DiagnosticActivityScreen?
    @ObservationIgnored private var activityContentScreen: DiagnosticActivityScreen?
    @ObservationIgnored private var activityStates: [DiagnosticActivityScreen: DiagnosticActivityState] = [:]
    private let keys: Set<String> = Set(["provider", "game", "episode", "same", "accepted", "confidence", "candidates",
        "printing_required", "priced", "merged", "automatic", "quantity", "reason", "stage", "backend", "elapsed_ms",
        "scan_ms", "capture_ms", "frames", "domain", "code", "records", "rejected_records", "phase", "candidate_index", "app_version", "build", "downloaded_bytes", "cached_shards", "cache", "source", "persisted", "cache_backend", "revision",
        "record_index", "page", "total", "shape", "priced_records", "unpriced_records", "invalid_price_records", "observed_count", "entry_limit", "method", "solid", "tracked", "border_retry", "border_retained", "scan_stage", "raw_quads", "rejected_quads", "candidate_quads", "selected_base", "quad_source",
        "quad_aspect", "quad_area", "quad_support", "mean_luma", "luma_std", "match_distance", "match_gap", "sample_age_ms",
        "request_code", "response_code", "last_response_code", "sent_bytes", "notification_bytes", "notification_count", "packet_count", "write_mode",
        "print_task", "native_groups", "native_copies", "image_packets", "request_count", "wire_bytes", "status_polls",
        "command_path", "printer_model", "protocol_version", "print_start_count", "print_end_count",
        "group_image_packets", "group_requests", "group_wire_bytes", "preparation_kind", "preparation_stage",
        "render_count", "raster_reuse_count", "roll_read_source", "connection_end_source",
        "resource_mode", "capture_state", "target_fps", "camera_fps", "processing_active", "constraint_state"])
        .union(DiagnosticPrinterFields.timingKeys)
        .union(DiagnosticPrinterFields.batchingKeys)
        .union(DiagnosticPrinterFields.rollKeys)
        .union(DiagnosticActivityFields.keys)
        .union(DiagnosticCameraDeliveryFields.keys)
    private var current: URL { directory.appendingPathComponent("current.jsonl") }
    private var previous: URL { directory.appendingPathComponent("previous.jsonl") }
    var enabled: Bool { defaults.object(forKey: "diagnosticsEnabled") as? Bool ?? true }

    init(directory: URL? = nil, maximumBytes: Int = 262144, defaults: UserDefaults = .standard,
         showStore: (@MainActor () -> ShowBudgetStore)? = nil, wallNow: @escaping @MainActor () -> Date = Date.init,
         profileSession: @escaping @MainActor () -> UUID = { InventoryProfiles.shared.resources.generation },
         activityNow: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Diagnostics", isDirectory: true)
        self.maximumBytes = max(1024, maximumBytes)
        self.defaults = defaults
        self.activityNow = activityNow
        self.showStore = showStore
        self.wallNow = wallNow
        self.profileSession = profileSession
        if showStore != nil {
            if let data = defaults.data(forKey: Self.showWindowsKey),
               let saved = try? JSONDecoder().decode([DiagnosticShowRecordingWindow].self, from: data) {
                showWindows = saved
            }
            updateShowRecordingWindows(recording: enabled)
        }
    }

    func setRecordingEnabled(_ recording: Bool) {
        if !recording {
            previewHistory.removeAll()
            failureReports?.setEnabled(false)
        }
        updateShowRecordingWindows(recording: recording)
        defaults.set(recording, forKey: "diagnosticsEnabled")
    }

    /// Keep only time boundaries. Eligible counts are rebuilt from the original
    /// committed records on export, including after an interrupted save or retry.
    private func updateShowRecordingWindows(recording: Bool, clear: Bool = false) {
        guard showStore != nil else { return }
        let now = wallNow()
        let cutoff = now.addingTimeInterval(-8 * 24 * 60 * 60)
        var windows = clear ? [] : showWindows.filter { ($0.end ?? .distantFuture) >= cutoff }
        if let last = windows.last, last.end == nil {
            if !recording { windows[windows.count - 1].end = now }
        } else if recording {
            windows.append(DiagnosticShowRecordingWindow(start: now, end: nil))
        }
        // Eight days covers seven whole local dates even across DST changes.
        // Bound pathological repeated manual toggling independently of camera activity.
        if windows.count > 512 { windows.removeFirst(windows.count - 512) }
        guard windows != showWindows, let data = try? JSONEncoder().encode(windows) else { return }
        showWindows = windows
        defaults.set(data, forKey: Self.showWindowsKey)
    }

    /// Human actions only: no timers, recordings, frame sampling or retained
    /// event array. State deduplication has one entry per fixed screen enum.
    func activity(_ kind: DiagnosticActivityKind, screen: DiagnosticActivityScreen,
                  action: DiagnosticActivityAction? = nil, state: DiagnosticActivityState = .init()) {
        guard enabled else { return }
        let now = activityNow()
        guard now.isFinite, now >= 0 else { return }
        if kind == .state, activityStates[screen] == state { return }
        if kind == .screen, activityScreen == screen, activityStates[screen] == state,
           let last = activityLastTime, now - last >= 0, now - last < 0.25 { return }
        // A bad observer cannot flood the file. Important issue markers bypass
        // this budget; ordinary human navigation stays far below 120/10 sec.
        if activityWindowStart == nil || now - (activityWindowStart ?? now) >= 10 || now < (activityWindowStart ?? now) {
            activityWindowStart = now; activityWindowCount = 0
        }
        guard kind == .issue || activityWindowCount < 120 else {
            activitySuppressed = min(1_000_000, activitySuppressed + 1)
            return
        }
        activityWindowCount += 1
        activitySequence = activitySequence == 1_000_000_000 ? 1 : activitySequence + 1
        var fields = state.fields
        fields["activity_screen"] = screen.rawValue
        fields["activity_sequence"] = String(activitySequence)
        fields["activity_uptime_ms"] = String(Int(min(9_000_000_000_000, now * 1_000)))
        if let action { fields["activity_action"] = action.rawValue }
        if let last = activityLastTime {
            fields["activity_gap_ms"] = String(Int(max(0, min(3_600_000, (now - last) * 1_000))))
        }
        if activitySuppressed > 0 { fields["activity_suppressed"] = String(activitySuppressed) }
        if kind == .screen {
            if let previous = activityScreen, previous != screen { fields["from_screen"] = previous.rawValue }
            activityScreen = screen
            if screen != .settings && screen != .diagnostics { activityContentScreen = screen }
        }
        // An exit or an action without a snapshot must not erase the last known
        // readiness/counts used when the owner marks a recent issue afterward.
        if kind == .state || !state.fields.isEmpty || activityStates[screen] == nil { activityStates[screen] = state }
        activityLastTime = now; activitySuppressed = 0
        record(kind.event, fields)
    }

    @discardableResult func markActivityIssue() -> Bool {
        guard enabled else { return false }
        let screen = activityContentScreen ?? activityScreen ?? .diagnostics
        let sequence = activitySequence
        activity(.issue, screen: screen, action: .markIssue, state: activityStates[screen] ?? .init())
        return activitySequence != sequence && !storageFailed
    }

    /// Camera-only attachments use an in-memory window from this profile
    /// activation. The device-wide log can contain other sellers' activity.
    var hasRecentCameraDetails: Bool {
        guard enabled, let last = previewHistory.last, last.session == profileSession() else { return false }
        return (0...600).contains(wallNow().timeIntervalSince(last.time))
    }

    func recentCameraDetails() throws -> String? {
        guard hasRecentCameraDetails else { return nil }
        let session = profileSession(), now = wallNow()
        var lines: [String] = []
        for row in previewHistory where row.session == session && (0...600).contains(now.timeIntervalSince(row.time)) {
            let entry: [String: Any] = ["event": DiagnosticCameraPreviewFields.event, "fields": row.fields,
                                        "time": Self.timestampFormatter.string(from: row.time)]
            let data = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
            lines.append(String(decoding: data, as: UTF8.self))
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    func record(_ event: String, _ fields: [String: String] = [:], sampleEvery: TimeInterval = 0) {
        guard enabled else { return }
        guard event.range(of: #"^[a-z][a-z0-9_.]{0,79}$"#, options: .regularExpression) != nil else { return }
        let now = Date()
        if sampleEvery > 0, let last = lastSamples[event], now.timeIntervalSince(last) < sampleEvery { return }
        if sampleEvery > 0 { lastSamples[event] = now }
        // Unknown fields and free-form values are dropped at the storage boundary.
        var safe: [String: String]
        if event == DiagnosticCameraPreviewFields.event {
            guard let preview = DiagnosticCameraPreviewFields.validated(fields) else { return }
            safe = preview
            let session = profileSession()
            if previewHistory.last?.session != session { previewHistory.removeAll() }
            if previewHistory.count == 12 { previewHistory.removeFirst() }
            previewHistory.append((session, wallNow(), preview))
        } else if DiagnosticReviewFields.events.contains(event) {
            guard let reviewed = DiagnosticReviewFields.validated(event, fields) else { return }
            safe = reviewed
        } else {
            safe = fields.filter { key, value in
                (keys.contains(key) || DiagnosticHealthFields.keys.contains(key)) &&
                    (!event.hasPrefix("health.") || DiagnosticHealthFields.keys.contains(key)) && value.count <= 80 &&
                    value.range(of: #"^[A-Za-z0-9_.-]{1,80}$"#, options: .regularExpression) != nil &&
                    DiagnosticScanFields.accepts(key, value) && DiagnosticPrinterFields.accepts(key, value, event: event) &&
                    DiagnosticHealthFields.accepts(key, value) && DiagnosticActivityFields.accepts(key, value, event: event) &&
                    DiagnosticCameraDeliveryFields.accepts(key, value, event: event)
            }
        }
        if event == "web.camera_delivery" { safe = DiagnosticCameraDeliveryFields.validated(safe) }
        if event.hasPrefix("activity.") {
            guard DiagnosticActivityKind(rawValue: String(event.dropFirst("activity.".count))) != nil,
                  safe["activity_screen"] != nil else { return }
        }
        failureReports?.record(event, safe)
        let entry: [String: Any] = ["schema": 1, "time": Self.timestampFormatter.string(from: now),
            "run": run, "event": event, "fields": safe]
        do {
            var data = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]); data.append(10)
            guard data.count <= maximumBytes else { return }
            #if DEBUG
            // Mirror the same filtered event, even if writing the local file fails.
            // Notice-level events are visible in Xcode and macOS Console while attached.
            let line = String(decoding: data.dropLast(), as: UTF8.self)
            Self.console.notice("[CardShowScanner] \(line, privacy: .public)")
            #endif
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let attributes = try? FileManager.default.attributesOfItem(atPath: current.path)
            let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
            if size + data.count > maximumBytes {
                if FileManager.default.fileExists(atPath: previous.path) { try FileManager.default.removeItem(at: previous) }
                if FileManager.default.fileExists(atPath: current.path) { try FileManager.default.moveItem(at: current, to: previous) }
            }
            if !FileManager.default.fileExists(atPath: current.path) { try Data().write(to: current, options: .atomic) }
            let handle = try FileHandle(forWritingTo: current)
            defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf: data)
            storageFailed = false
        } catch { storageFailed = true }
    }
    func failure(_ event: String, _ error: Error) {
        if let marketError = error as? MarketPricingFailure, case let .accessRejected(status) = marketError {
            record(event, ["domain": "market", "code": String(status), "reason": "access_rejected"]); return
        }
        let ns = error as NSError
        let domains: Set<String> = [NSCocoaErrorDomain, NSURLErrorDomain, "WKErrorDomain", "CardShowScanner.BridgeFailure"]
        record(event, ["domain": domains.contains(ns.domain) ? ns.domain : "other", "code": String(ns.code)])
    }
    /// Read only the two bounded diagnostic files on demand. No separate
    /// tracking database survives Clear or the log's normal rotation.
    func recentVisualChoiceCounts() throws -> (first: Int, alternate: Int) {
        var choices: [UUID: Bool] = [:]
        let marker = Data("recognition.choice".utf8)
        for url in [previous, current] where FileManager.default.fileExists(atPath: url.path) {
            let data = try Data(contentsOf: url)
            let lines: [Data.SubSequence] = data.split(separator: 10)
            for line in lines where line.range(of: marker) != nil {
                guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      let event = row["event"] as? String,
                      event == "recognition.choice" || event == "recognition.choice_undone",
                      let fields = row["fields"] as? [String: String],
                      let safe = DiagnosticReviewFields.validated(event, fields),
                      let id = safe["choice_id"].flatMap(UUID.init(uuidString:)) else { continue }
                if event == "recognition.choice_undone" { choices.removeValue(forKey: id) }
                else { choices[id] = safe["candidate_index"] == "0" }
            }
        }
        let first = choices.values.filter { $0 }.count
        return (first, choices.count - first)
    }
    func clear() throws {
        failureReports?.clear()
        previewHistory.removeAll()
        for url in [current, previous] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        lastSamples.removeAll(); storageFailed = false
        activityStates.removeAll(); activityScreen = nil; activityContentScreen = nil
        activitySequence = 0; activityLastTime = nil; activityWindowStart = nil
        activityWindowCount = 0; activitySuppressed = 0
        updateShowRecordingWindows(recording: enabled, clear: true)
    }
    func export() throws -> URL {
        try exportFile(event: "diagnostics.export")
    }

    func exportForCopy() throws -> URL {
        try exportFile(event: "diagnostics.copy")
    }

    private func exportFile(event: String) throws -> URL {
        record(event)
        let data = try reportData()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CardShowDiagnostics-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("CardShowScanner-diagnostics.jsonl")
        try data.write(to: url, options: .atomic)
        return url
    }

    private func reportData() throws -> Data {
        let bundle = Bundle.main
        let now = wallNow()
        let header: [String: Any] = ["schema": 1, "event": "diagnostics.environment", "time": Self.timestampFormatter.string(from: now),
            "app_version": bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            "build": bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "revision": bundle.object(forInfoDictionaryKey: "ScannerWorkflowRevision") as? String ?? "unknown",
            "os": ProcessInfo.processInfo.operatingSystemVersionString,
            "note": "Local app events, sanitized activity breadcrumbs, aggregate show counts and aggregate device health only. Excludes system console, raw OS reports, card/list contents, credentials, images, and raw web responses. Native process samples exclude WebKit processes."]
        var data = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]); data.append(10)
        updateShowRecordingWindows(recording: enabled)
        if !showWindows.isEmpty, let store = showStore?(), store.isLoaded {
            try appendShowTotals(from: store, asOf: now, to: &data)
        }
        for url in [previous, current] where FileManager.default.fileExists(atPath: url.path) {
            data.append(try Data(contentsOf: url))
        }
        return data
    }

    private func appendShowTotals(from store: ShowBudgetStore, asOf now: Date, to data: inout Data) throws {
        let calendar = store.calendar
        guard let firstDay = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: now)) else { return }
        var activityInCurrentWindow = false
        func capturedDay(_ date: Date) -> Date? {
            guard date >= firstDay, date <= now,
                  let window = showWindows.last(where: { date > $0.start }), date < (window.end ?? .distantFuture)
            else { return nil }
            if window.end == nil { activityInCurrentWindow = true }
            return calendar.startOfDay(for: date)
        }
        var days: [Date: DiagnosticShowDay] = [:]
        for scan in store.finishedInventoryScans {
            guard let day = capturedDay(scan.recordedAt) else { continue }
            days[day, default: .init()].include(scan)
        }
        for receipt in store.transactions {
            if let day = capturedDay(receipt.recordedAt) {
                switch receipt.kind {
                case .sale: days[day, default: .init()].sales += 1
                case .purchase: days[day, default: .init()].purchases += 1
                case .trade, .tradePayCustomer, .tradeReceiveCash: days[day, default: .init()].trades += 1
                }
            }
            if let reversal = receipt.reversedAt, let day = capturedDay(reversal) {
                days[day, default: .init()].reversals += 1
            }
        }
        guard !days.isEmpty else { return }
        func append(_ event: String, _ fields: [String: String]) throws {
            let entry: [String: Any] = ["schema": 1, "time": Self.timestampFormatter.string(from: now),
                "event": event, "fields": fields]
            data.append(try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]))
            data.append(10)
        }
        let dateFormat = ISO8601DateFormatter()
        dateFormat.formatOptions = [.withFullDate]
        dateFormat.timeZone = calendar.timeZone
        for (day, totals) in days.sorted(by: { $0.key < $1.key }) {
            var fields = totals.fields
            fields["local_day"] = dateFormat.string(from: day)
            try append("show.day_totals", fields)
        }
        if enabled && activityInCurrentWindow {
            let available = store.inventory.lazy.filter { $0.quantity > 0 }
            try append("show.inventory_snapshot", ["inventory_rows": String(available.count),
                "inventory_quantity": String(available.reduce(0) { $0 + $1.quantity })])
        }
    }
}
