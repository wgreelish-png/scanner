import Foundation
import WebKit
import SwiftUI
import AVFoundation
import ImageIO

/// A malformed optional overlay must not discard otherwise valid card crops.
/// Keep strict decoding for required scan fields, including the per-card JPEG.
struct BinderDisplayField<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws {
        value = try? decoder.singleValueContainer().decode(Value.self)
    }
}

/// Versioned app-owned wire format. Raw website payloads never enter persistence.
struct TCGBridgeEnvelope: Decodable {
    var nonce: String
    var kind: String
    var same: Bool?
    var accepted: Bool?
    var confidence: Double?
    var candidates: [TCGBridgeCandidate]?
    var message: String?
    var capturedImageBase64: String?
    var quad: BinderDisplayField<[[Double]]>?
    var priceTagImageBase64: String?
    var event: String?
    var stage: String?
    var errorKind: String?
    var backend: String?
    var plugin: String?
    var decision: String?
    var candidateIndex: Int?
    var comparisonID: Int?
    var elapsedMS: Double?
    var scanMS: Double?
    var captureMS: Double?
    var frames: Int?
    var downloadedBytes: Double?
    var cachedShards: Int?
    var cacheBackend: String?
    var cacheState: String?
    var cacheSource: String?
    var storagePersisted: Bool?
    var solid: Bool?
    var tracked: Bool?
    var borderRetry: Bool?
    var borderRetained: Bool?
    var scanStage: String?
    var rawQuads: Double?
    var rejectedQuads: Double?
    var candidateQuads: Double?
    var selectedBase: Double?
    var quadSource: String?
    var quadAspect: Double?
    var quadArea: Double?
    var quadSupport: Double?
    var meanLuma: Double?
    var lumaStd: Double?
    var matchDistance: Double?
    var matchGap: Double?
    var issueReason: String?
    var sampleAgeMS: Double?
    var resourceMode: String?
    var captureState: String?
    var targetFPS: Double?
    var cameraFPS: Double?
    var processingActive: Bool?
    var constraintState: String?
    var photoState: String?
    var deliveryState: String?
    var windowMS: Double?
    var cameraOnMS: Double?
    var deliveredFrames: Double?
    var frameWindowMS: Double?
    var deliveredFPS: Double?
    var captureMode: String?
    var photoLens: String?
    var quality: String?
    var cameraAction: String?
    var cameraFailure: String?
    var requestedFacing: String?
    var detectedFacing: String?
}

enum ScannerCaptureMode: String, CaseIterable, Sendable {
    case live, photo
    var title: String { self == .live ? "Live Scan" : "Photo Scan" }
}

enum PhotoScanState: String, CaseIterable, Sendable {
    case off, framing, processing, ready, noMatch, failed, cooling

    static func validated(_ envelope: TCGBridgeEnvelope) -> Self? {
        guard envelope.kind == "photoState", let value = envelope.photoState else { return nil }
        return Self(rawValue: value)
    }

    var isResting: Bool { self == .ready || self == .noMatch || self == .failed }
}

/// Shutter readiness requires a bridge acknowledgement, not just a UI selection.
enum ScannerPhotoCommandPolicy {
    static func allows(mode: ScannerCaptureMode, state: PhotoScanState, retake: Bool,
                       active: Bool, foreground: Bool, manual: Bool,
                       cooling: Bool, documentReady: Bool) -> Bool {
        mode == .photo && active && foreground && !manual && !cooling && documentReady
            && (retake ? state.isResting : state == .framing)
    }
}

enum ScannerCameraFacing: String, CaseIterable {
    case rear = "environment", front = "user"
    var title: String { self == .rear ? "Rear" : "Front" }
}

enum ScannerCameraAvailability { case waiting, ready, unavailable }

/// Only these codes can cross from the camera bridge into feedback or UI.
/// A rejected WebKit capture does not by itself establish an iOS denial.
enum ScannerCameraFailure: String, CaseIterable {
    case permission, constraints, busy, playback, unknown
    case wrongFacing = "wrong_facing"
    case notFound = "not_found"

    func guidance(for facing: ScannerCameraFacing, authorization: AVAuthorizationStatus) -> String {
        if authorization == .denied { return "Allow camera access in Settings → Privacy & Security → Camera, then retry." }
        if authorization == .restricted { return "Camera access is restricted on this device." }
        let side = facing.title
        switch self {
        case .permission: return "Camera access was blocked. Tap \(side) to retry."
        case .wrongFacing: return "Couldn’t confirm the \(side.lowercased()) camera. Tap \(side) to retry."
        case .constraints: return "\(side) camera settings weren’t supported. Retry or choose another camera."
        case .busy: return "\(side) camera couldn’t start. Close other camera apps, then retry."
        case .notFound: return "\(side) camera wasn’t found. Retry or choose another camera."
        case .playback: return "\(side) camera preview stopped. Tap \(side) to restart it."
        case .unknown: return "\(side) camera unavailable. Retry or choose another camera."
        }
    }
}

enum ScannerPreviewQuality: String {
    case unknown, steady, clear

    var title: String {
        switch self {
        case .unknown: "Focus"
        case .steady: "Hold steady"
        case .clear: "Clear"
        }
    }
}

/// WebKit owns the capture session. Its media-device labels can identify the
/// same physical camera after the website has camera permission.
enum ScannerPhotoCameraPreference {
    enum Focus { case fixed, auto, continuous }

    struct Lens {
        let label: String
        let focus: Focus
        let minimumFocusDistanceMM: Int
    }

    static func preferredLabel() -> String? {
        preferredLabel(wide: rearLens(.builtInWideAngleCamera), ultraWide: rearLens(.builtInUltraWideCamera))
    }

    /// Reconcile WebKit track labels in the phone's own language. Only names
    /// that identify a single side are useful. Never forward native device IDs.
    static func labelsByFacing() -> [ScannerCameraFacing: [String]] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .builtInTrueDepthCamera, .builtInDualCamera,
                          .builtInDualWideCamera, .builtInTripleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera],
            mediaType: .video, position: .unspecified)
        let cameras = discovery.devices
        return distinctLabels(rear: cameras.filter { $0.position == .back }.map(\.localizedName),
                              front: cameras.filter { $0.position == .front }.map(\.localizedName))
    }

    static func distinctLabels(rear: [String], front: [String]) -> [ScannerCameraFacing: [String]] {
        func unique(_ labels: [String], excluding others: [String]) -> [String] {
            var seen = Set(others)
            return labels.filter { !$0.isEmpty && seen.insert($0).inserted }
        }
        return [.rear: unique(rear, excluding: front), .front: unique(front, excluding: rear)]
    }

    static func preferredLabel(wide: Lens?, ultraWide: Lens?) -> String? {
        guard let wide else { return nil }
        // Keep the primary lens unless the ultra-wide can focus at card distance
        // and reaches at least 25% closer. An unknown distance is reported as -1.
        if wide.minimumFocusDistanceMM > 150, let ultraWide, ultraWide.focus == .continuous,
           !ultraWide.label.isEmpty, (1...150).contains(ultraWide.minimumFocusDistanceMM),
           Double(ultraWide.minimumFocusDistanceMM) <= Double(wide.minimumFocusDistanceMM) * 0.75 {
            return ultraWide.label
        }
        return wide.focus != .fixed && !wide.label.isEmpty ? wide.label : nil
    }

    private static func rearLens(_ type: AVCaptureDevice.DeviceType) -> Lens? {
        guard let device = AVCaptureDevice.default(type, for: .video, position: .back) else { return nil }
        let focus: Focus
        if device.isFocusModeSupported(.continuousAutoFocus) { focus = .continuous }
        else if device.isFocusModeSupported(.autoFocus) { focus = .auto }
        else { focus = .fixed }
        return Lens(label: device.localizedName, focus: focus, minimumFocusDistanceMM: device.minimumFocusDistance)
    }
}

enum ScannerTextRecognitionPolicy {
    static func allows(enabled: Bool, busy: Bool, mode: ScannerCaptureMode, photoState: PhotoScanState,
                       active: Bool, foreground: Bool, manual: Bool, cooling: Bool,
                       documentReady: Bool, reviewing: Bool) -> Bool {
        enabled && !busy && active && foreground && !manual && !cooling && documentReady && !reviewing
            && (mode == .live || photoState == .noMatch)
    }
}

/// Diagnostics have their own strict scalar schema. Neither recognition payloads
/// nor arbitrary webpage strings become diagnostic fields.
struct ScannerDiagnosticRecord {
    var event: String
    var fields: [String: String]
    var sampleEvery: TimeInterval

    static func validated(_ message: TCGBridgeEnvelope) -> Self? {
        if message.kind == "diagnostic", let event = message.event,
           ["recognition_plugin", "recognition_review", "ambiguous_review"].contains(event) {
            guard let elapsed = message.elapsedMS, elapsed.isFinite, (0...60_000).contains(elapsed) else { return nil }
            var fields = ["elapsed_ms": String(Int(elapsed.rounded()))]
            fields["plugin"] = message.plugin
            fields["decision"] = message.decision
            fields["capture_mode"] = message.captureMode
            if let index = message.candidateIndex { fields["candidate_index"] = String(index) }
            if let frames = message.frames { fields["frames"] = String(frames) }
            let name = "web." + event
            guard let safe = DiagnosticReviewFields.validated(name, fields) else { return nil }
            return Self(event: name, fields: safe, sampleEvery: 0)
        }
        let allowed: Set<String> = ["bridge_ready", "bridge_stopped", "startup_started", "modules_ready", "index_ready", "pack_ready", "pack_cache_warning",
            "backend_ready", "camera_requested", "camera_acquired", "video_playing", "scanner_ready", "startup_failed",
            "scan_stats", "border_retry", "recognition_snapshot", "scan_issue", "recognition_settled", "camera_interrupted", "camera_backgrounded", "camera_workload", "camera_delivery", "javascript_error", "javascript_rejection"]
        guard message.kind == "diagnostic", let event = message.event, allowed.contains(event) else { return nil }
        if event == "camera_delivery" {
            return Self(event: "web.camera_delivery", fields: cameraDeliveryFields(message), sampleEvery: 0)
        }
        var fields: [String: String] = [:]
        if event == "video_playing", message.captureMode == "photo", let lens = message.photoLens,
           DiagnosticCameraDeliveryFields.accepts("photo_lens", lens, event: "web.video_playing") {
            fields["photo_lens"] = lens
        }
        if event == "camera_workload" {
            for (key, value, allowed) in [
                ("resource_mode", message.resourceMode, ["normal", "reduced", "cooling"]),
                ("capture_state", message.captureState, ["live", "review", "manual", "prompt", "stopped"]),
                ("constraint_state", message.constraintState, ["pending", "applied", "unsupported", "failed", "inactive"])
            ] {
                if let value, allowed.contains(value) { fields[key] = value }
            }
            if let fps = message.targetFPS, [0.0, 1, 10, 30].contains(fps) { fields["target_fps"] = String(Int(fps)) }
            if let fps = message.cameraFPS, fps.isFinite, (0...240).contains(fps) {
                fields["camera_fps"] = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), fps)
            }
            if let active = message.processingActive { fields["processing_active"] = String(active) }
        }
        if let stage = message.stage, ["modules", "index", "pack", "backend", "camera", "video", "scan"].contains(stage) { fields["stage"] = stage }
        if let backend = message.backend, ["worker", "main"].contains(backend) { fields["backend"] = backend }
        if let kind = message.errorKind, ["NotAllowedError", "NotFoundError", "NotReadableError", "OverconstrainedError", "AbortError", "SecurityError", "TypeError", "RangeError", "Error"].contains(kind) { fields["reason"] = kind }
        for (key, value) in [("elapsed_ms", message.elapsedMS), ("scan_ms", message.scanMS), ("capture_ms", message.captureMS)] {
            if let value, value.isFinite, (0...86400000).contains(value) { fields[key] = String(Int(value)) }
        }
        if let bytes = message.downloadedBytes, bytes.isFinite, (0...10_000_000_000).contains(bytes) { fields["downloaded_bytes"] = String(Int64(bytes)) }
        if let shards = message.cachedShards, (0...1_000_000).contains(shards) { fields["cached_shards"] = String(shards) }
        if let backend = message.cacheBackend, ["native", "indexeddb", "unknown"].contains(backend) { fields["cache_backend"] = backend }
        if let state = message.cacheState, ["ok", "failed", "unavailable", "unknown"].contains(state) { fields["cache"] = state }
        if let source = message.cacheSource, ["cache", "download", "mixed", "unknown"].contains(source) { fields["source"] = source }
        if let persisted = message.storagePersisted { fields["persisted"] = String(persisted) }
        if let frames = message.frames, (0...1000000).contains(frames) { fields["frames"] = String(frames) }
        if event == "scan_issue" {
            if let reason = message.issueReason, ["top_loader", "dark_card", "wrong_border"].contains(reason) { fields["reason"] = reason }
        }
        if event == "scan_issue" || event == "recognition_snapshot" {
            if let age = message.sampleAgeMS, age.isFinite, (0...600_000).contains(age), age.rounded(.towardZero) == age { fields["sample_age_ms"] = String(Int(age)) }
        }
        let freshIssueSnapshot = message.sampleAgeMS.map { $0.isFinite && (0...15_000).contains($0) && $0.rounded(.towardZero) == $0 } ?? false
        if event == "scan_stats" || event == "border_retry" || event == "recognition_snapshot" || (event == "scan_issue" && freshIssueSnapshot) {
            if let solid = message.solid { fields["solid"] = String(solid) }
            if let tracked = message.tracked { fields["tracked"] = String(tracked) }
            if let retry = message.borderRetry { fields["border_retry"] = String(retry) }
            if let retained = message.borderRetained { fields["border_retained"] = String(retained) }
            if let stage = message.scanStage, ["none", "one", "quick", "full"].contains(stage) { fields["scan_stage"] = stage }
            if let source = message.quadSource, ["none", "detected", "selected"].contains(source) { fields["quad_source"] = source }
            for (key, value) in [("raw_quads", message.rawQuads), ("rejected_quads", message.rejectedQuads),
                                 ("candidate_quads", message.candidateQuads), ("selected_base", message.selectedBase)] {
                if let value, value.isFinite, (0...1_000_000).contains(value), value.rounded(.towardZero) == value { fields[key] = String(Int(value)) }
            }
            for (key, value, maximum) in [("quad_aspect", message.quadAspect, 1.0), ("quad_area", message.quadArea, 1.0),
                ("quad_support", message.quadSupport, 1.0), ("mean_luma", message.meanLuma, 255.0), ("luma_std", message.lumaStd, 128.0),
                ("match_distance", message.matchDistance, 100.0), ("match_gap", message.matchGap, 100.0)] {
                if let value, value.isFinite, (0...maximum).contains(value) {
                    fields[key] = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
                }
            }
        }
        return Self(event: "web." + event, fields: fields, sampleEvery: event == "scan_stats" ? 5 : event == "border_retry" ? 1 : 0)
    }

    /// RVFC counters describe video frames delivered for presentation. They do
    /// not measure display refresh, recognition throughput or whole-device CPU.
    /// The bridge aggregates while a camera stream is visible and flushes once
    /// on retirement; terminal windows must not be sampled away at storage.
    private static func cameraDeliveryFields(_ message: TCGBridgeEnvelope) -> [String: String] {
        guard let state = message.deliveryState, ["measured", "pending", "unavailable"].contains(state) else { return [:] }
        var fields = ["delivery_state": state]
        if let mode = message.captureMode, ScannerCaptureMode(rawValue: mode) != nil { fields["capture_mode"] = mode }
        // Without a monotonic browser clock, report unavailability rather than
        // inventing zero duration or using a wall-clock fallback.
        if state == "unavailable", message.windowMS == nil, message.cameraOnMS == nil { return fields }
        guard let window = message.windowMS, window.isFinite, (0...86_400_000).contains(window),
              let cameraOn = message.cameraOnMS, cameraOn.isFinite, (0...window).contains(cameraOn) else { return [:] }
        fields["delivery_window_ms"] = String(Int(window)); fields["camera_on_ms"] = String(Int(cameraOn))
        guard state == "measured" else { return fields }
        guard let frames = message.deliveredFrames, frames.isFinite, (0...1_000_000).contains(frames),
              frames.rounded(.towardZero) == frames,
              let frameWindow = message.frameWindowMS, frameWindow.isFinite, (1...86_400_000).contains(frameWindow),
              let fps = message.deliveredFPS, fps.isFinite, (0...240).contains(fps) else { return [:] }
        fields["delivered_frames"] = String(Int(frames))
        fields["frame_window_ms"] = String(Int(frameWindow))
        fields["delivered_fps"] = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), fps)
        return fields
    }
}

struct TCGBridgeCandidate: Decodable {
    var ref: String
    var name: String
    var number: String
    var set: String
    var imageURL: String?
    var confidence: Double
    var printing: String
    var skuID: String?
    var marketPrice: Decimal?
    var printings: [CardPrinting]
    var requiresPrintingSelection: Bool

    func normalized(game: String) throws -> CardCandidate {
        guard ref.range(of: #"^(p|t|ts|u):[0-9]{1,12}$"#, options: .regularExpression) != nil,
              !name.isEmpty, name.count <= 1000, number.count <= 1000, set.count <= 1000,
              !printing.isEmpty, printing.count <= 1000, printings.count <= 30,
              confidence.isFinite, (0...100).contains(confidence),
              marketPrice.map({ $0 >= 0 && !$0.isNaN }) ?? true,
              printings.allSatisfy({ !$0.label.isEmpty && $0.label.count <= 1000 && ($0.marketPrice.map { $0 >= 0 && !$0.isNaN } ?? true) }) else {
            throw BridgeFailure.invalidPayload
        }
        func validSKU(_ value: String?) -> Bool {
            value.map { $0.range(of: #"^[0-9]{1,20}$"#, options: .regularExpression) != nil } ?? true
        }
        guard validSKU(skuID), printings.allSatisfy({ validSKU($0.skuID) }) else { throw BridgeFailure.invalidPayload }
        let image = imageURL.flatMap { raw -> URL? in
            guard let url = URL(string: raw), url.scheme == "https", url.host?.isEmpty == false,
                  url.user == nil, url.password == nil else { return nil }
            return url
        }
        return CardCandidate(identity: CardIdentity(game: game, productID: ref, skuID: skuID, printing: printing,
            language: TCGGameRegistry.defaultLanguage(for: game)),
            name: name, set: set, number: number, marketPrice: marketPrice, imageURL: image,
            confidence: confidence, printings: Array(Set(printings.map(\.label))).sorted(),
            printingQuotes: printings, requiresPrintingSelection: requiresPrintingSelection)
    }
}

enum BridgeFailure: LocalizedError {
    case invalidPayload
    var errorDescription: String? { "The scanner returned an invalid or unsupported result. Retry scanning." }
}

/// Only the pending prompt may fetch this specific pair from its original
/// scanner document. Ordinary scan messages cannot opt into this path.
struct ScannerComparisonOffer: Equatable {
    let nonce: String
    let id: Int

    init?(_ prompt: TCGBridgeEnvelope) {
        guard prompt.kind == "manualSearchSuggested", let id = prompt.comparisonID,
              (1...Int(Int32.max)).contains(id) else { return nil }
        self.nonce = prompt.nonce
        self.id = id
    }

    func review(_ data: Data, game: String, priceTags: Bool) throws -> ScanResult {
        guard data.count <= 1_200_000 else { throw BridgeFailure.invalidPayload }
        let reply = try JSONDecoder().decode(TCGBridgeEnvelope.self, from: data)
        guard reply.nonce == nonce, reply.comparisonID == id, reply.kind == "scan",
              reply.same == false, reply.accepted == false, reply.candidates?.count == 2 else {
            throw BridgeFailure.invalidPayload
        }
        var normalizer = TCGBridgeNormalizer()
        guard var result = try normalizer.receive(reply, game: game, priceTagCaptureEnabled: priceTags) else {
            throw BridgeFailure.invalidPayload
        }
        result.requestedComparison = true
        return result
    }
}

struct NSPPhoto: Identifiable, Sendable {
    let id = UUID()
    let jpeg: Data
    let binder: Bool

    private struct Reply: Decodable {
        let kind: String
        let nonce: String
        let binder: Bool
        let jpeg: String
    }

    static func prepared(_ data: Data, nonce: String, binder: Bool) throws -> NSPPhoto {
        let maximumBase64 = binder ? 1_600_000 : 800_000
        let maximumSide = binder ? 2_048 : 1_600
        guard data.count <= maximumBase64 + 256 else { throw BridgeFailure.invalidPayload }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard reply.kind == "hostedPhoto", reply.nonce == nonce, reply.binder == binder,
              reply.jpeg.utf8.count <= maximumBase64,
              let jpeg = Data(base64Encoded: reply.jpeg), jpeg.starts(with: [0xff, 0xd8]),
              jpeg.suffix(2).elementsEqual([0xff, 0xd9]),
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, (2...maximumSide).contains(width),
              let height = info[kCGImagePropertyPixelHeight] as? Int, (2...maximumSide).contains(height) else {
            throw BridgeFailure.invalidPayload
        }
        return NSPPhoto(jpeg: jpeg, binder: binder)
    }
}

/// A single still, delivered as the reply to the active Binder Scan shutter.
/// No page, queue or crop is written to disk by the scanner.
struct ScannerBinderPage: Decodable {
    let nonce: String
    let kind: String
    let cards: [TCGBridgeEnvelope]
    let preview: BinderDisplayField<String>?
    let w: BinderDisplayField<Double>?
    let h: BinderDisplayField<Double>?

    /// The local edge fitter can extrapolate a corner just beyond a cropped
    /// page. Losing even one outline collapses every empty slot on that page.
    /// Bound only small sub-card overruns. Keep strict geometry validation
    /// for hosted results, malformed input and quads that collapse at the edge.
    private func localOutline(_ quad: [[Double]]?) -> BinderOutline? {
        guard let w = w?.value, let h = h?.value, w.isFinite, h.isFinite, w > 0, h > 0,
              let quad, quad.count == 4 else { return nil }
        let dx = min(8, w * 0.02), dy = min(8, h * 0.02)
        var clipped = [[Double]]()
        for point in quad {
            guard point.count == 2, point[0] >= -dx, point[0] <= w + dx,
                  point[1] >= -dy, point[1] <= h + dy else { return nil }
            clipped.append([max(0, min(w, point[0])), max(0, min(h, point[1]))])
        }
        return BinderOutline.parse(points: clipped, width: w, height: h)
    }

    static func review(_ data: Data, nonce: String, game: String) throws -> ScanResult? {
        guard data.count <= 2_500_000 else { throw BridgeFailure.invalidPayload }
        let page = try JSONDecoder().decode(Self.self, from: data)
        guard page.kind == "binderPage", page.nonce == nonce, page.cards.count <= 20 else {
            throw BridgeFailure.invalidPayload
        }
        let reviews = try page.cards.enumerated().map { offset, card -> ScanResult in
            // A live episode can span several observations. Each binder pocket
            // gets its own episode even when two adjacent products are identical.
            var normalizer = TCGBridgeNormalizer()
            guard card.kind == "scan", card.nonce == nonce, card.same == false,
                  card.comparisonID == nil, card.priceTagImageBase64 == nil,
                  let score = card.confidence, score >= 50,
                  let encoded = card.capturedImageBase64, encoded.utf8.count <= 80_000,
                  var result = try normalizer.receive(card, game: game),
                  let jpeg = result.capturedImageData, jpeg.starts(with: [0xff, 0xd8]),
                  let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
                  CGImageSourceGetCount(source) == 1, CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
                  let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = info[kCGImagePropertyPixelWidth] as? Int, (1...1200).contains(width),
                  let height = info[kCGImagePropertyPixelHeight] as? Int, (1...1200).contains(height)
            else { throw BridgeFailure.invalidPayload }
            result.binderIndex = offset + 1
            result.binderCount = page.cards.count
            result.binderOutline = page.localOutline(card.quad?.value)
            return result
        }
        guard var first = reviews.first else { return nil }
        if let encoded = page.preview?.value, encoded.utf8.count <= 480_000,
           let data = Data(base64Encoded: encoded), BinderOutline.imageAspect(data) != nil {
            first.binderPreview = data
        }
        first.binderRemainder = Array(reviews.dropFirst())
        return first
    }
}

struct TCGBridgeNormalizer {
    private var current: ScanResult?
    mutating func receive(_ envelope: TCGBridgeEnvelope, game: String, priceTagCaptureEnabled: Bool = false) throws -> ScanResult? {
        if envelope.kind == "hide" {
            current = nil
            return ScanResult(id: UUID(), candidates: [], accepted: false, same: true, visible: false)
        }
        guard envelope.kind == "scan" else { return nil }
        guard let same = envelope.same, let accepted = envelope.accepted,
              let confidence = envelope.confidence, confidence.isFinite, (0...100).contains(confidence) else {
            throw BridgeFailure.invalidPayload
        }
        if same {
            guard var result = current else { return nil }
            result.same = true; result.accepted = accepted
            result.candidates[0].confidence = confidence
            if !priceTagCaptureEnabled { result.priceTagImageData = nil }
            current = result; return result
        }
        guard let candidates = envelope.candidates, !candidates.isEmpty, candidates.count <= 5 else { throw BridgeFailure.invalidPayload }
        let normalized = try candidates.map { try $0.normalized(game: game) }
        guard Set(normalized.map { $0.identity.productID }).count == normalized.count else { throw BridgeFailure.invalidPayload }
        // An ambiguous result becoming accepted is not a second physical card.
        let episode: UUID
        if let current, current.candidates.first?.identity.productID == normalized.first?.identity.productID || (!current.accepted && accepted) {
            episode = current.id
        } else { episode = UUID() }
        var result = ScanResult(id: episode, candidates: normalized, accepted: accepted, same: false)
        result.variantFlagged = normalized.first?.requiresPrintingSelection == true
        if let encoded = envelope.capturedImageBase64, encoded.count <= 1_000_000 {
            result.capturedImageData = Data(base64Encoded: encoded)
        }
        if priceTagCaptureEnabled, let encoded = envelope.priceTagImageBase64, encoded.count <= 170_000,
           let jpeg = Data(base64Encoded: encoded), jpeg.starts(with: [0xff, 0xd8]) {
            result.priceTagImageData = jpeg
        }
        result.candidates[0].confidence = confidence
        current = result; return result
    }
}

/// WebKit permission applies only to this active scanner document, never the
/// account/pricing website, subframes, or requests for audio.
struct ScannerCameraRequestContext {
    var active: Bool
    var scheme: String
    var host: String
    var port: Int
    var mainFrame: Bool
    var cameraOnly: Bool
    var documentURL: URL?
    var expectedPageURL: URL

    var isTrusted: Bool {
        guard active, mainFrame, cameraOnly,
              expectedPageURL.scheme == "http", expectedPageURL.host == "127.0.0.1",
              let expectedPort = expectedPageURL.port,
              expectedPageURL.path == "/index.html", expectedPageURL.query == nil,
              expectedPageURL.user == nil, expectedPageURL.password == nil,
              scheme == "http", host == "127.0.0.1", port == expectedPort,
              let documentURL else { return false }
        return documentURL.scheme == "http" && documentURL.host == "127.0.0.1" &&
            documentURL.port == expectedPort && documentURL.path == "/index.html" &&
            documentURL.query == nil && documentURL.user == nil && documentURL.password == nil
    }
}

enum ScannerCameraPermissionAction: Equatable {
    case grant, requestNativeAccess, deny

    static func action(for status: AVAuthorizationStatus) -> Self {
        switch status {
        case .authorized: return .grant
        case .notDetermined: return .requestNativeAccess
        case .denied, .restricted: return .deny
        @unknown default: return .deny
        }
    }
}

/// Native iOS authorization is the source of truth. Sharing only an in-flight
/// request prevents two scanner instances from creating separate prompt flows.
@MainActor final class ScannerCameraAuthorizationCoordinator {
    static let shared = ScannerCameraAuthorizationCoordinator(
        readStatus: { AVCaptureDevice.authorizationStatus(for: .video) },
        requestAccess: {
            await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .video) { granted in continuation.resume(returning: granted) }
            }
        })
    private let readStatus: @MainActor () -> AVAuthorizationStatus
    private let requestAccess: @MainActor () async -> Bool
    private var inFlight: Task<Bool, Never>?
    private var requestID = UUID()

    init(readStatus: @escaping @MainActor () -> AVAuthorizationStatus,
         requestAccess: @escaping @MainActor () async -> Bool) {
        self.readStatus = readStatus; self.requestAccess = requestAccess
    }
    var authorizationStatus: AVAuthorizationStatus { readStatus() }

    func authorize() async -> Bool {
        switch ScannerCameraPermissionAction.action(for: readStatus()) {
        case .grant: return true
        case .deny: return false
        case .requestNativeAccess:
            if let inFlight {
                let granted = await inFlight.value
                return granted && readStatus() == .authorized
            }
            let id = UUID(); requestID = id
            let request = requestAccess
            let task = Task { @MainActor in await request() }
            inFlight = task
            let granted = await task.value
            if requestID == id { inFlight = nil }
            // Recheck in case access was revoked while the request completed.
            return granted && readStatus() == .authorized
        }
    }
}

/// Experimental module adapter, based on the user's supplied sources and permission.
/// Does not claim an official TCGTracking API contract.
enum ScannerIssueKind: String, CaseIterable {
    case topLoader = "top_loader"
    case darkCard = "dark_card"
    case wrongBorder = "wrong_border"
    var label: String {
        switch self {
        case .topLoader: return "Top Loader Not Recognized"
        case .darkCard: return "Dark Card Not Recognized"
        case .wrongBorder: return "Wrong Border or Match"
        }
    }
}

struct ScannerPageRecoveryPolicy {
    static func allowsRetry(error: Error, attempts: Int) -> Bool {
        let failure = error as NSError
        return attempts == 0 && failure.domain == NSURLErrorDomain &&
            [URLError.cannotConnectToHost.rawValue, URLError.networkConnectionLost.rawValue, URLError.timedOut.rawValue].contains(failure.code)
    }
}

/// A saved frozen review can finish pricing before its restarted page is ready.
/// Deliver its removal-wait transition once, when that page can handle it.
struct ScannerReviewReleaseQueue {
    private var ready = false
    private var pending: String?
    mutating func request(_ ref: String) -> String? {
        if ready { return ref }
        pending = ref; return nil
    }
    mutating func becameReady() -> String? {
        ready = true
        defer { pending = nil }
        return pending
    }
    mutating func restart() { ready = false; pending = nil }
    mutating func loading() { ready = false }
    mutating func discardPending() { pending = nil }
}

enum ScannerResourceMode: String, Equatable {
    case normal, reduced, cooling

    static func policy(for state: DeviceResourceState) -> Self {
        // Apple recommends reducing demand at serious heat and, if possible,
        // stopping camera use at critical heat. These are OS-reported bands,
        // not an app-defined temperature or an OS-wide app-block threshold.
        switch state.thermal {
        case .critical: return .cooling
        case .fair, .serious: return .reduced
        case .nominal, .unknown: return state.lowPowerMode ? .reduced : .normal
        }
    }
}

@MainActor final class TCGTrackingScannerProvider: NSObject, ObservableObject, ScannerProvider, WKNavigationDelegate, WKUIDelegate {
    let label = "LIVE CAMERA • On-device recognition"
    private(set) var results: AsyncStream<ScanResult>
    private var continuation: AsyncStream<ScanResult>.Continuation
    let webView: WKWebView
    @Published private(set) var status = "Preparing TCGTracking…"
    @Published private(set) var downloadPreviewState: ScannerDownloadGateState = .idle
    @Published private(set) var manualSearchSuggested = false {
        didSet {
            if !manualSearchSuggested {
                comparisonOffer = nil
                comparisonDeadline?.cancel()
                comparisonDeadline = nil
            }
        }
    }
    private(set) var comparisonOffer: ScannerComparisonOffer?
    private var comparisonDeadline: Task<Void, Never>?
    @Published private(set) var captureMode = ScannerCaptureMode.live
    // Keep an explicit choice across camera restarts on this scanner only.
    // A fresh scanner must never inherit a previous selfie camera selection.
    @Published private(set) var cameraFacing: ScannerCameraFacing = .rear
    @Published private(set) var cameraFailure: ScannerCameraFailure?
    var cameraGuidance: String {
        (cameraFailure ?? .unknown).guidance(for: cameraFacing, authorization: AVCaptureDevice.authorizationStatus(for: .video))
    }
    @Published private(set) var cameraAvailability: ScannerCameraAvailability = .waiting {
        didSet {
            if cameraAvailability != .ready { clearFocusHint() }
            if cameraAvailability != .unavailable, cameraFailure != nil { cameraFailure = nil }
        }
    }
    @Published private(set) var previewQuality: ScannerPreviewQuality = .unknown
    @Published private(set) var focusNotice: String?
    private var focusNoticeTask: Task<Void, Never>?
    private var explicitCameraSelection = false
    @Published private(set) var photoState = PhotoScanState.off
    @Published private(set) var hostedPhoto: NSPPhoto?
    @Published private(set) var preparingHostedPhoto = false
    @Published private(set) var lastPhotoWasBinder = false
    @Published private(set) var textRecognitionEnabled = false
    @Published private(set) var textRecognitionBusy = false
    @Published private(set) var textRecognitionMessage: String?
    #if DEBUG
    var usesPhotoLayoutFixture = false
    var missNextPhotoFixture = false
    var singlePhotoFixture: Result<ScannerPhotoLayoutFixture.SinglePhoto, Error>?
    #endif
    private let textRecognizer: any ScannerTextRecognizing
    private let textCatalog: ScannerTextCatalogMatcher
    private var textTask: Task<Void, Never>?
    private var textDeadline: Task<Void, Never>?
    private var textRequestID = UUID()
    private var photoTextAttempted = false
    private var recognitionReviewHeld = false
    private var active = false
    private var manualSearchSuspended = false
    private var documentFailed = false
    private var bridgeInstalled = false
    private var resourceMode = ScannerResourceMode.normal
    private var resourceForeground = true
    private var deliveryDiagnosticsEnabled = true
    @Published private(set) var priceTagCaptureEnabled = false
    @Published private(set) var allowsPageWithoutTags = false
    private var resourceObservers: [NSObjectProtocol] = []
    private var resourceRequestID = UUID()
    private var resourcePauseDeadline: Task<Void, Never>?
    private var photoCommandID = UUID()
    private var photoCommandDeadline: Task<Void, Never>?
    private var hostedPhotoRequestID = UUID()
    private var hostedPhotoDeadline: Task<Void, Never>?
    private var hostedPhotoReusesStill = false
    private var photoAwaitingRetake = false
    private var photoRestingState = PhotoScanState.failed
    private var game = "Pokémon"
    private var nonce = UUID().uuidString
    private var normalizer = TCGBridgeNormalizer()
    private var pageTask: Task<Void, Never>?
    private lazy var downloadGate = ScannerDownloadGate(stateChanged: { [weak self] state in
        self?.downloadPreviewState = state
    })
    private var downloadRefreshSuspended = false
    private var downloadRefreshStatus: String?
    private var preparedDownloadAction: ScannerDownloadGateAction?
    private var pageNavigation: WKNavigation?
    private var recoveryAttempts = 0
    private var reviewRelease = ScannerReviewReleaseQueue()
    private var databaseLease: UUID?
    private struct ReferenceRequest: Sendable {
        let task: Task<Void, Never>
        let reply: ScannerRecognitionReply
    }
    private var referenceRequests: [UUID: ReferenceRequest] = [:]
    private let referenceArtwork = NSCache<NSURL, NSString>()
    private var collectorHandler: ScannerCollectorHandler?
    static let pageURL = LocalScannerServer.pageURL
    private var messageProxy: WeakScanMessageHandler?
    private static let deniedCameraStatus = "Camera access is off. In Settings → Privacy & Security → Camera, turn on \(AppIdentity.displayName), then tap Retry Live Scanner."
    private static let coolingStatus = "Cooling down… Scanning resumes when your iPhone is ready."

    init(textRecognizer: any ScannerTextRecognizing = ScannerTextRecognizer(),
         textCatalog: any CardCatalogSearching = CachedCardCatalog.shared) {
        self.textRecognizer = textRecognizer
        self.textCatalog = ScannerTextCatalogMatcher(catalog: textCatalog)
        let stream = AsyncStream<ScanResult>.makeStream(bufferingPolicy: .bufferingNewest(1))
        results = stream.stream; continuation = stream.continuation
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = false
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .default()
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        let proxy = WeakScanMessageHandler(owner: self); messageProxy = proxy
        config.userContentController.add(proxy, name: "scanResult")
        config.userContentController.addScriptMessageHandler(WeakReferenceMessageHandler(owner: self),
            contentWorld: .page, name: "cardShowReference")
        let collector = ScannerCollectorHandler(isActiveNonce: { [weak self] nonce in
            self?.allowsRecognitionReply(nonce: nonce) == true
        })
        collectorHandler = collector
        config.userContentController.addScriptMessageHandler(collector, contentWorld: .page, name: "cardShowCollector")
        referenceArtwork.countLimit = 16
        referenceArtwork.totalCostLimit = 4 * 1024 * 1024
        webView.navigationDelegate = self; webView.uiDelegate = self
        #if DEBUG
        webView.isInspectable = true
        #endif
        // SwiftUI extends the preview beneath the safe areas. WebKit must use
        // that same rectangle instead of adding its own top/bottom white inset.
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.underPageBackgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = false
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.showsHorizontalScrollIndicator = false
        webView.scrollView.isScrollEnabled = false
    }
    deinit {
        focusNoticeTask?.cancel()
        comparisonDeadline?.cancel()
        textTask?.cancel(); textDeadline?.cancel()
        let requests = Array(referenceRequests.values)
        for request in requests { request.task.cancel() }
        let collector = collectorHandler
        if !requests.isEmpty || collector != nil {
            Task { @MainActor in
                collector?.cancel()
                for request in requests { request.reply.finish() }
            }
        }
        resourcePauseDeadline?.cancel()
        photoCommandDeadline?.cancel()
        hostedPhotoDeadline?.cancel()
        for observer in resourceObservers { NotificationCenter.default.removeObserver(observer) }
    }
    func start(game: String) {
        stop()
        guard TCGGameRegistry.scannerKey(for: game) != nil else {
            status = "This game has no supported scanner configuration. Choose another game."
            return
        }
        databaseLease = ScannerDatabaseUpdater.shared.beginScannerUse()
        let stream = AsyncStream<ScanResult>.makeStream(bufferingPolicy: .bufferingNewest(1))
        results = stream.stream; continuation = stream.continuation
        let diagnosticGame: String
        switch TCGGameRegistry.scannerKey(for: game) {
        case "tcgp:3": diagnosticGame = "pokemon"
        case "tcgp:1": diagnosticGame = "magic"
        case "tcgp:2": diagnosticGame = "yugioh"
        default: diagnosticGame = TCGGameRegistry.categoryID(for: game).map { "tcgp_\($0)" } ?? "unsupported"
        }
        DiagnosticLog.shared.record("web.load_started", ["game": diagnosticGame])
        self.game = game; active = true; manualSearchSuspended = false; documentFailed = false; nonce = UUID().uuidString; normalizer = TCGBridgeNormalizer()
        observeResources()
        updatePhotoState(captureMode == .photo && resourceMode == .cooling ? .cooling : .off)
        recoveryAttempts = 0
        status = resourceMode == .cooling ? Self.coolingStatus : "Checking database download size…"
        #if DEBUG
        if usesPhotoLayoutFixture {
            webView.navigationDelegate = nil
            do {
                let html = try singlePhotoFixture?.get().previewHTML ?? ScannerPhotoLayoutFixture.previewHTML
                webView.loadHTMLString(html, baseURL: nil)
            } catch {
                status = "Unable to load the single-card test photo."
                updatePhotoState(.failed)
                return
            }
            synchronizePhotoState(.framing)
            cameraAvailability = .ready
            return
        }
        #endif
        beginDownloadPreview(action: .initialLoad)
    }
    private func loadBundledPage(restartingServer: Bool) {
        cameraAvailability = .waiting
        bridgeInstalled = false
        cancelReferenceRequests()
        reviewRelease.loading()
        pageTask?.cancel()
        let startupNonce = nonce
        pageTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                if restartingServer { try await LocalScannerServer.shared.restart() }
                try await LocalScannerServer.shared.ensureReachable()
                guard let self, self.active, self.nonce == startupNonce, !Task.isCancelled else { return }
                self.pageNavigation = self.webView.load(URLRequest(url: Self.pageURL))
                if self.pageNavigation == nil {
                    DiagnosticLog.shared.record("scanner.local_load_failed", ["reason": "navigation_unavailable"])
                    self.documentFailed = true
                    self.photoDocumentFailed()
                    self.status = "Scanner could not open. Tap Retry Live Scanner."
                }
            } catch {
                guard let self, self.active, self.nonce == startupNonce, !Task.isCancelled else { return }
                DiagnosticLog.shared.failure("scanner.local_start_failed", error)
                self.documentFailed = true
                self.photoDocumentFailed()
                self.status = "Local scanner could not start. Tap Retry Live Scanner."
            }
        }
    }
    func stop() {
        cameraAvailability = .waiting
        if active { DiagnosticLog.shared.record("web.stopped") }
        downloadGate.cancel()
        downloadRefreshSuspended = false; downloadRefreshStatus = nil
        preparedDownloadAction = nil
        invalidateTextRecognition()
        photoTextAttempted = false; recognitionReviewHeld = false; textRecognitionMessage = nil
        active = false; manualSearchSuspended = false; bridgeInstalled = false; nonce = UUID().uuidString; manualSearchSuggested = false
        cancelReferenceRequests()
        referenceArtwork.removeAllObjects()
        for observer in resourceObservers { NotificationCenter.default.removeObserver(observer) }
        resourceObservers.removeAll()
        resourceRequestID = UUID(); resourcePauseDeadline?.cancel(); resourcePauseDeadline = nil
        invalidatePhotoCommand()
        lastPhotoWasBinder = false
        updatePhotoState(.off)
        reviewRelease.restart()
        pageTask?.cancel(); pageTask = nil; pageNavigation = nil
        continuation.finish()
        webView.evaluateJavaScript("window.CardShowBridge?.stop()", completionHandler: nil)
        webView.stopLoading()
        normalizer = TCGBridgeNormalizer()
        if let databaseLease {
            ScannerDatabaseUpdater.shared.endScannerUse(databaseLease)
            self.databaseLease = nil
        }
    }
    private func observeResources() {
        resourceMode = ScannerResourceMode.policy(for: .current())
        resourceForeground = UIApplication.shared.applicationState == .active
        deliveryDiagnosticsEnabled = DiagnosticLog.shared.enabled
        let requestNonce = nonce
        for name in [ProcessInfo.thermalStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange,
                     UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification] {
            resourceObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.active, self.nonce == requestNonce else { return }
                    let mode = ScannerResourceMode.policy(for: .current())
                    let foreground = name == UIApplication.willResignActiveNotification ? false
                        : name == UIApplication.didBecomeActiveNotification ? true : self.resourceForeground
                    guard mode != self.resourceMode || foreground != self.resourceForeground else { return }
                    self.resourceMode = mode; self.resourceForeground = foreground
                    if mode == .cooling || !foreground {
                        if self.comparisonOffer != nil { self.resetRecognition() }
                        self.invalidateTextRecognition()
                        self.invalidatePhotoCommand()
                        self.cancelReferenceRequests()
                        self.updatePhotoState(self.captureMode == .photo && mode == .cooling ? .cooling : .off)
                    }
                    if mode == .cooling {
                        self.reviewRelease.loading()
                        self.status = Self.coolingStatus
                    }
                    if foreground, mode != .cooling, self.captureMode == .photo, self.documentFailed {
                        self.updatePhotoState(.failed)
                    }
                    self.dispatchResourceMode()
                    if foreground { self.continuePreparedDownload() }
                }
            })
        }
        resourceObservers.append(NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.active, self.nonce == requestNonce else { return }
                    let enabled = DiagnosticLog.shared.enabled
                    guard enabled != self.deliveryDiagnosticsEnabled else { return }
                    self.deliveryDiagnosticsEnabled = enabled
                    self.dispatchDeliveryDiagnostics()
                }
            })
    }
    private func dispatchDeliveryDiagnostics() {
        guard active, bridgeInstalled, !documentFailed, Self.allowed(webView.url) else { return }
        // Optional measurement must not restart, pause or retire the scanner.
        // The bridge rejects an old nonce and starts a fresh window on enable.
        webView.callAsyncJavaScript("return window.CardShowBridge?.setDeliveryDiagnostics(enabled, expectedNonce);",
            arguments: ["enabled": deliveryDiagnosticsEnabled, "expectedNonce": nonce], in: nil, in: .page) { _ in }
    }
    private func dispatchResourceMode() {
        guard active, !documentFailed else { return }
        // Metadata-only checks have no camera document to acknowledge a pause.
        // A warm cached result may also be waiting for foreground before load.
        guard downloadPreviewState.action != .initialLoad, preparedDownloadAction != .initialLoad else { return }
        let requestNonce = nonce
        let requestID = UUID(); resourceRequestID = requestID
        if (resourceMode == .cooling || !resourceForeground), resourcePauseDeadline == nil {
            resourcePauseDeadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.active, self.nonce == requestNonce, !Task.isCancelled else { return }
                self.retireFailedResourceUpdate()
            }
        }
        guard bridgeInstalled else { return }
        webView.callAsyncJavaScript("return window.CardShowBridge?.setResourceMode(mode, expectedNonce, foreground);",
            arguments: ["mode": resourceMode.rawValue, "expectedNonce": requestNonce, "foreground": resourceForeground], in: nil, in: .page) { [weak self] result in
                guard let self, self.active, self.nonce == requestNonce, self.resourceRequestID == requestID else { return }
                guard case .success(let accepted) = result, accepted as? Bool == true else {
                    self.retireFailedResourceUpdate()
                    return
                }
                self.resourcePauseDeadline?.cancel(); self.resourcePauseDeadline = nil
            }
    }
    private func retireFailedResourceUpdate() {
        // A failed or hung JS update must not leave capture working at its old
        // rate. This public WebKit control stops capture independently of JS.
        webView.setCameraCaptureState(.none, completionHandler: nil)
        stop(); documentFailed = true
        photoDocumentFailed()
        status = "Scanner paused. Tap Retry Live Scanner."
    }
    func clearCache() async throws {
        stop()
        try await Self.clearStoredCache()
    }
    static func clearStoredCache() async throws {
        do { try await ScannerDatabaseCache.shared.clear() }
        catch { DiagnosticLog.shared.failure("cache.native_clear_failed", error); throw error }
        let store = WKWebsiteDataStore.default()
        let types: Set<String> = [WKWebsiteDataTypeIndexedDBDatabases, WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
        let records = await store.dataRecords(ofTypes: types)
        let matching = records.filter { $0.displayName == "127.0.0.1" || $0.displayName == "tcgtracking.com" || $0.displayName.hasSuffix(".tcgtracking.com") }
        await store.removeData(ofTypes: types, for: matching)
        DiagnosticLog.shared.record("cache.cleared", ["records": String(matching.count)])
    }
    private static func allowed(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme == "http" && url.host == "127.0.0.1" && url.port == Int(LocalScannerServer.port) &&
            url.path == "/index.html" && url.query == nil && url.user == nil && url.password == nil
    }
    private func allowsRecognitionReply(nonce requestNonce: String) -> Bool {
        active && bridgeInstalled && !documentFailed && !manualSearchSuspended && resourceForeground &&
            resourceMode != .cooling && requestNonce == nonce && Self.allowed(webView.url)
    }

    fileprivate func receiveReference(_ message: WKScriptMessage, reply: ScannerRecognitionReply) {
        let frame = message.frameInfo
        guard message.webView === webView, frame.isMainFrame, frame.securityOrigin.protocol == "http",
              frame.securityOrigin.host == "127.0.0.1", frame.securityOrigin.port == Int(LocalScannerServer.port),
              Self.allowed(frame.request.url), let body = message.body as? [String: String], body.count == 2,
              let requestNonce = body["nonce"], allowsRecognitionReply(nonce: requestNonce),
              let ref = body["ref"], let url = ScannerReferenceArtwork.url(for: ref) else {
            reply.finish()
            return
        }
        if let cached = referenceArtwork.object(forKey: url as NSURL) {
            reply.finish(cached as String)
            return
        }
        guard referenceRequests.count < 6 else { reply.finish(); return }
        let id = UUID()
        let task = Task { [weak self] in
            let result = await ScannerReferenceArtwork.load(ref: ref)
            guard let self else { reply.finish(); return }
            guard self.referenceRequests.removeValue(forKey: id) != nil else { return }
            guard !Task.isCancelled, self.allowsRecognitionReply(nonce: requestNonce), let result else {
                reply.finish()
                return
            }
            self.referenceArtwork.setObject(result as NSString, forKey: url as NSURL, cost: result.utf8.count * 2)
            reply.finish(result)
        }
        referenceRequests[id] = ReferenceRequest(task: task, reply: reply)
    }

    private func cancelReferenceRequests() {
        collectorHandler?.cancel()
        let requests = referenceRequests
        referenceRequests.removeAll()
        for request in requests.values {
            request.task.cancel()
            request.reply.finish()
        }
    }
    func releaseReview(recognitionRef: String? = nil) {
        recognitionReviewHeld = false
        manualSearchSuggested = false
        // The frozen recognition can outlive a WebKit restart. Pass its identity
        // explicitly so removal waiting never attaches to a later camera guess.
        let validRef = recognitionRef.flatMap { value in
            value.range(of: #"^(p|t|ts|u):[0-9]{1,12}$"#, options: .regularExpression) != nil ? value : nil
        }
        guard let validRef else {
            webView.evaluateJavaScript("window.CardShowBridge?.releaseReview()", completionHandler: nil); return
        }
        guard active, let readyRef = reviewRelease.request(validRef) else { return }
        dispatchReviewRelease(readyRef)
    }
    private func dispatchReviewRelease(_ ref: String) {
        let data = try? JSONEncoder().encode(ref)
        let argument = data.flatMap { String(data: $0, encoding: .utf8) } ?? "null"
        webView.evaluateJavaScript("window.CardShowBridge?.releaseReview(\(argument))", completionHandler: nil)
    }
    func setSteadyCardBorder(_ enabled: Bool) {
        guard active, Self.allowed(webView.url) else { return }
        DiagnosticLog.shared.record("scanner.steady_border_changed", ["reason": enabled ? "enabled" : "disabled"])
        webView.evaluateJavaScript("window.CardShowBridge?.setSteadyCardBorder(\(enabled ? "true" : "false")); null;", completionHandler: nil)
    }
    var canSelectCamera: Bool {
        guard active, cameraAvailability != .waiting, resourceForeground, resourceMode != .cooling,
              !manualSearchSuspended, !manualSearchSuggested, !downloadRefreshSuspended,
              !recognitionReviewHeld, !textRecognitionBusy, !preparingHostedPhoto, hostedPhoto == nil else { return false }
        return captureMode == .live || photoState == .framing || photoState == .failed ||
            (cameraAvailability == .unavailable && photoState == .off)
    }

    var canRefocus: Bool {
        cameraAvailability == .ready && canSelectCamera && !documentFailed &&
            (captureMode == .live || photoState == .framing)
    }

    func refocusCamera() {
        guard canRefocus else { return }
        #if DEBUG
        if usesPhotoLayoutFixture { showFocusHint("Focusing…"); return }
        #endif
        guard bridgeInstalled, Self.allowed(webView.url) else { return }
        let requestNonce = nonce
        webView.callAsyncJavaScript("return window.CardShowBridge?.refocusCamera(0.5, 0.5, expectedNonce);",
            arguments: ["expectedNonce": requestNonce], in: nil, in: .page) { [weak self] result in
            guard let self, self.active, self.nonce == requestNonce, self.canRefocus else { return }
            if case .failure = result { self.showFocusHint("Try again") }
        }
    }

    private func clearFocusHint() {
        focusNoticeTask?.cancel()
        focusNoticeTask = nil
        if focusNotice != nil { focusNotice = nil }
        if previewQuality != .unknown { previewQuality = .unknown }
    }

    private func showFocusHint(_ text: String) {
        focusNoticeTask?.cancel()
        focusNotice = text
        focusNoticeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1.6)) } catch { return }
            self?.focusNotice = nil
        }
    }

    func receivePreviewEvent(_ message: TCGBridgeEnvelope) {
        if message.kind == "preview" {
            guard let raw = message.quality, let value = ScannerPreviewQuality(rawValue: raw),
                  value == .unknown || canRefocus else { return }
            previewQuality = value
            return
        }
        guard message.kind == "cameraEvent", let action = message.cameraAction,
              let requested = message.requestedFacing, let detected = message.detectedFacing,
              let mode = message.captureMode else { return }
        var event = ["camera_action": action, "requested_facing": requested, "detected_facing": detected,
                     "capture_mode": mode]
        event["camera_failure"] = message.cameraFailure
        guard let fields = DiagnosticCameraPreviewFields.validated(event) else { return }
        DiagnosticLog.shared.record(DiagnosticCameraPreviewFields.event, fields)
        guard requested == cameraFacing.rawValue, mode == captureMode.rawValue else { return }
        // Startup can fail before a preview exists, while refocus is disabled.
        if action == "unavailable" || action == "recovery_failed" {
            cameraFailure = fields["camera_failure"].flatMap(ScannerCameraFailure.init(rawValue:)) ?? .unknown
            return
        }
        guard canRefocus else { return }
        switch action {
        case "refocus_requested": showFocusHint("Focusing…")
        case "refocus_unsupported": showFocusHint("Unavailable")
        case "refocus_failed": showFocusHint("Try again")
        case "recovered": showFocusHint("Resumed")
        default: break
        }
    }

    /// Keep the mounted scanner and database for a working preview. Only a
    /// failed or missing document needs its owner to restart the result stream.
    @discardableResult func selectCamera(_ facing: ScannerCameraFacing, restart: () -> Void) -> Bool {
        guard canSelectCamera else { return false }
        let previous = cameraFacing, wasExplicit = explicitCameraSelection
        cameraAvailability = .waiting
        cameraFacing = facing
        explicitCameraSelection = true
        guard bridgeInstalled, !documentFailed, photoState != .failed, Self.allowed(webView.url) else {
            restart()
            return true
        }
        let requestNonce = nonce
        if captureMode == .photo { updatePhotoState(.off) }
        webView.callAsyncJavaScript("return window.CardShowBridge?.selectCamera(facing, expectedNonce);",
            arguments: ["facing": facing.rawValue, "expectedNonce": requestNonce], in: nil, in: .page) { [weak self] result in
            guard let self, self.active, self.nonce == requestNonce else { return }
            // A match or a pause can win the race with this tap. Leave that
            // review intact and reflect the side the bridge actually kept.
            if case .success(let accepted) = result, accepted as? Bool == true { return }
            self.cameraFacing = previous
            self.explicitCameraSelection = wasExplicit
            if self.cameraAvailability == .waiting { self.cameraAvailability = .ready }
            if self.photoState == .off, !self.documentFailed { self.synchronizePhotoState(.framing) }
        }
        return true
    }

    var canCapturePhoto: Bool { !textRecognitionBusy && allowsPhotoCommand(retake: false) }
    var supportsBinderPage: Bool { !priceTagCaptureEnabled || allowsPageWithoutTags }
    var canCaptureBinderPage: Bool { canCapturePhoto && supportsBinderPage }
    var canRetakePhoto: Bool { !textRecognitionBusy && allowsPhotoCommand(retake: true) }

    var canReadCardText: Bool {
        ScannerTextRecognitionPolicy.allows(enabled: textRecognitionEnabled, busy: textRecognitionBusy,
            mode: captureMode, photoState: photoState, active: active, foreground: resourceForeground,
            manual: manualSearchSuspended || manualSearchSuggested, cooling: resourceMode == .cooling,
            documentReady: bridgeInstalled && !documentFailed && Self.allowed(webView.url), reviewing: recognitionReviewHeld)
            && (captureMode == .live || !photoTextAttempted)
    }

    func setTextRecognitionEnabled(_ enabled: Bool) {
        guard textRecognitionEnabled != enabled else { return }
        textRecognitionEnabled = enabled
        DiagnosticLog.shared.record("scanner.text_option", ["phase": enabled ? "enabled" : "disabled"])
        if !enabled { invalidateTextRecognition(resume: true); textRecognitionMessage = nil }
        else if captureMode == .photo && photoState == .noMatch { readCardText() }
    }

    /// One user-requested live frame, or one failed still. Never called from a
    /// video-frame callback. Only bounded temporary JPEG data crosses WebKit.
    func readCardText() {
        guard canReadCardText else { return }
        if captureMode == .photo { photoTextAttempted = true }
        invalidateTextRecognition()
        let id = textRequestID, requestNonce = nonce, requestedMode = captureMode, requestedGame = game
        let started = ProcessInfo.processInfo.systemUptime
        textRecognitionBusy = true; textRecognitionMessage = nil; manualSearchSuggested = false
        status = "Reading card text on this iPhone…"
        DiagnosticLog.shared.record("scanner.text_started", ["source": requestedMode.rawValue])
        textDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            guard let self, self.isCurrentTextRequest(id, nonce: requestNonce) else { return }
            // An unresponsive page may still own a snapshot operation. Retire
            // it rather than letting a late result enter another capture.
            DiagnosticLog.shared.record("scanner.text_finished", ["phase": "timeout", "elapsed_ms": "20000"])
            self.webView.setCameraCaptureState(.none, completionHandler: nil)
            self.stop(); self.documentFailed = true; self.photoDocumentFailed()
            self.status = "Reading card text could not finish. Retry the scanner."
        }
        textTask = Task { [weak self] in
            guard let self else { return }
            var observations = 0
            do {
                let value = try await self.webView.callAsyncJavaScript(
                    "return await window.CardShowBridge?.captureTextImage(expectedNonce, operationID);",
                    arguments: ["expectedNonce": requestNonce, "operationID": id.uuidString], in: nil, contentWorld: .page)
                guard self.isCurrentTextRequest(id, nonce: requestNonce) else { return }
                guard let snapshot = value as? [String: Any], snapshot["source"] as? String == requestedMode.rawValue,
                      let base64 = snapshot["imageBase64"] as? String, base64.utf8.count <= 2_800_000,
                      let image = Data(base64Encoded: base64), image.count <= 2_000_000 else {
                    await self.finishTextRecognition(id, nonce: requestNonce, cards: [], observations: 0,
                        started: started, phase: "no_frame", message: requestedMode == .photo
                            ? "This photo could not provide readable text. Retake it or search manually."
                            : "Frame one card clearly, then try Read Card Text again.")
                    return
                }
                let text = try await self.textRecognizer.recognize(image)
                guard self.isCurrentTextRequest(id, nonce: requestNonce) else { return }
                observations = text.count
                let cards = try await self.textCatalog.candidates(from: text, game: requestedGame)
                guard self.isCurrentTextRequest(id, nonce: requestNonce) else { return }
                await self.finishTextRecognition(id, nonce: requestNonce, cards: cards, observations: observations,
                    started: started, phase: cards.isEmpty ? "no_match" : "suggestions",
                    message: cards.isEmpty ? "No catalog match from this text. Try another photo or search manually." : "Text suggestions ready. Check the card, printing and condition.")
            } catch {
                guard self.isCurrentTextRequest(id, nonce: requestNonce) else { return }
                // Vision errors and recognized text can contain private input.
                // Log only the bounded outcome and timings, never raw errors.
                await self.finishTextRecognition(id, nonce: requestNonce, cards: [], observations: observations,
                    started: started, phase: "unavailable", message: "Card text could not be matched. Try another photo or search manually.")
            }
        }
    }

    private func isCurrentTextRequest(_ id: UUID, nonce requestNonce: String) -> Bool {
        active && nonce == requestNonce && textRequestID == id && textRecognitionEnabled && textRecognitionBusy
            && resourceForeground && resourceMode != .cooling && !manualSearchSuspended && !documentFailed
            && !Task.isCancelled
    }

    private func finishTextRecognition(_ id: UUID, nonce requestNonce: String, cards: [CardCandidate], observations: Int,
                                       started: TimeInterval, phase: String, message: String) async {
        guard isCurrentTextRequest(id, nonce: requestNonce) else { return }
        let finished = try? await webView.callAsyncJavaScript(
            "return window.CardShowBridge?.finishTextRecognition(expectedNonce, operationID, matched);",
            arguments: ["expectedNonce": requestNonce, "operationID": id.uuidString, "matched": !cards.isEmpty],
            in: nil, contentWorld: .page)
        guard isCurrentTextRequest(id, nonce: requestNonce) else { return }
        let delivered = finished as? Bool == true
        if !delivered && phase != "no_frame" {
            DiagnosticLog.shared.record("scanner.text_finished", ["phase": "interrupted"])
            webView.setCameraCaptureState(.none, completionHandler: nil)
            stop(); documentFailed = true; photoDocumentFailed()
            status = "Card text could not finish. Retry the scanner."
            return
        }
        textDeadline?.cancel(); textDeadline = nil; textTask = nil; textRequestID = UUID(); textRecognitionBusy = false
        let suggestions = delivered ? Array(cards.prefix(5)) : []
        textRecognitionMessage = message
        status = textRecognitionMessage ?? message
        DiagnosticLog.shared.record("scanner.text_finished", ["phase": phase,
            "elapsed_ms": String(Int(max(0, min(20_000, (ProcessInfo.processInfo.systemUptime - started) * 1000)))),
            "observed_count": String(min(128, observations)), "candidates": String(suggestions.count)])
        guard !suggestions.isEmpty else { return }
        normalizer = TCGBridgeNormalizer(); recognitionReviewHeld = true
        if captureMode == .photo { photoAwaitingRetake = true; photoRestingState = .ready; updatePhotoState(.ready) }
        continuation.yield(ScanResult(id: UUID(), candidates: suggestions, accepted: false, same: false, source: .text))
    }

    private func invalidateTextRecognition(resume: Bool = false) {
        let previousID = textRequestID, wasBusy = textRecognitionBusy
        textRequestID = UUID(); textTask?.cancel(); textTask = nil; textDeadline?.cancel(); textDeadline = nil
        textRecognitionBusy = false
        if resume && wasBusy && active && bridgeInstalled && !documentFailed {
            let cancellationID = textRequestID, requestNonce = nonce
            textDeadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.active, self.nonce == requestNonce, self.textRequestID == cancellationID else { return }
                self.retireUnreleasedTextCapture()
            }
            webView.callAsyncJavaScript("return window.CardShowBridge?.finishTextRecognition(expectedNonce, operationID, false);",
                arguments: ["expectedNonce": requestNonce, "operationID": previousID.uuidString], in: nil, in: .page) { [weak self] result in
                    guard let self, self.active, self.nonce == requestNonce, self.textRequestID == cancellationID else { return }
                    self.textDeadline?.cancel(); self.textDeadline = nil
                    // False also means the bridge already retired this owner.
                    guard case .success(let value) = result, value is Bool else {
                        self.retireUnreleasedTextCapture(); return
                    }
                }
        }
    }

    private func retireUnreleasedTextCapture() {
        webView.setCameraCaptureState(.none, completionHandler: nil)
        stop(); documentFailed = true; photoDocumentFailed()
        status = "Scanner paused. Tap Retry Live Scanner."
    }

    func setPriceTagCaptureEnabled(_ enabled: Bool, allowPageWithoutTags: Bool = false) {
        let allowPage = enabled && allowPageWithoutTags
        if allowsPageWithoutTags != allowPage { allowsPageWithoutTags = allowPage }
        guard priceTagCaptureEnabled != enabled else { return }
        priceTagCaptureEnabled = enabled
        if enabled { clearHostedPhoto() }
        dispatchPriceTagCapture()
    }

    private func dispatchPriceTagCapture() {
        guard active, bridgeInstalled, !documentFailed, Self.allowed(webView.url) else { return }
        webView.callAsyncJavaScript("return window.CardShowBridge?.setPriceTagCapture(enabled, expectedNonce);",
            arguments: ["enabled": priceTagCaptureEnabled, "expectedNonce": nonce], in: nil, in: .page) { _ in }
    }

    @discardableResult func setCaptureMode(_ mode: ScannerCaptureMode) -> Bool {
        guard mode != captureMode else { return true }
        guard photoState != .processing, !textRecognitionBusy else { return false }
        invalidateTextRecognition()
        cancelReferenceRequests()
        photoTextAttempted = false; recognitionReviewHeld = false; textRecognitionMessage = nil
        invalidatePhotoCommand()
        captureMode = mode; photoAwaitingRetake = false; photoRestingState = .failed
        normalizer = TCGBridgeNormalizer(); manualSearchSuggested = false
        reviewRelease.discardPending()
        if mode == .photo && resourceMode == .cooling { updatePhotoState(.cooling) }
        else if mode == .photo && documentFailed { updatePhotoState(.failed) }
        else { updatePhotoState(.off) }
        DiagnosticLog.shared.record("scanner.capture_mode", ["phase": mode.rawValue])
        #if DEBUG
        if usesPhotoLayoutFixture && active && mode == .photo {
            synchronizePhotoState(.framing)
            return true
        }
        #endif
        guard active, bridgeInstalled, !documentFailed else { return true }
        dispatchPhotoCommand("setCaptureMode", mode: mode)
        return true
    }

    func capturePhoto() { beginPhoto(binder: false) }
    func captureBinderPage() { beginPhoto(binder: true) }

    private func beginPhoto(binder: Bool) {
        guard canCapturePhoto, !preparingHostedPhoto, !binder || supportsBinderPage else { return }
        lastPhotoWasBinder = binder
        photoTextAttempted = false; recognitionReviewHeld = false; textRecognitionMessage = nil
        photoAwaitingRetake = true; photoRestingState = .failed
        normalizer = TCGBridgeNormalizer(); reviewRelease.discardPending()
        updatePhotoState(.processing)
        status = binder ? "Finding cards on this page…" : "Capturing photo…"
        dispatchPhotoCommand(binder ? "captureBinderPage" : "capturePhoto")
    }

    /// Produces a preview locally. Even an explicit hosted shutter never starts an upload.
    func prepareHostedPhoto(binder: Bool, reuseStill: Bool) {
        let requestNonce = nonce
        #if DEBUG
        let fixtureReady = usesPhotoLayoutFixture && active && resourceForeground && resourceMode != .cooling &&
            !documentFailed && !manualSearchSuspended
        #else
        let fixtureReady = false
        #endif
        guard fixtureReady || allowsRecognitionReply(nonce: requestNonce) else { return }
        guard captureMode == .photo,
              !priceTagCaptureEnabled, !textRecognitionBusy, !preparingHostedPhoto else { return }
        if reuseStill {
            guard photoState == .ready || photoState == .noMatch, photoAwaitingRetake, lastPhotoWasBinder == binder else { return }
        } else {
            guard canCapturePhoto else { return }
            invalidatePhotoCommand()
            lastPhotoWasBinder = binder
            photoTextAttempted = false; recognitionReviewHeld = false; textRecognitionMessage = nil
            photoAwaitingRetake = true; photoRestingState = .failed
            normalizer = TCGBridgeNormalizer(); reviewRelease.discardPending()
            updatePhotoState(.processing)
            status = "Preparing photo…"
        }
        invalidateHostedPhoto()
        let id = hostedPhotoRequestID
        hostedPhotoReusesStill = reuseStill
        preparingHostedPhoto = true
        #if DEBUG
        if fixtureReady {
            let jpeg: Data?
            if !binder, let singlePhotoFixture {
                jpeg = try? singlePhotoFixture.get().jpeg
            } else {
                jpeg = ScannerPhotoLayoutFixture.binderPage(game: game).capturedImageData
            }
            let body: [String: Any] = ["kind": "hostedPhoto", "nonce": requestNonce, "binder": binder,
                "jpeg": jpeg?.base64EncodedString() ?? ""]
            if let data = try? JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes),
               let prepared = try? NSPPhoto.prepared(data, nonce: requestNonce, binder: binder) {
                finishHostedPhotoPreparation(prepared, reuseStill: reuseStill)
            } else {
                failHostedPhotoPreparation(reuseStill: reuseStill)
            }
            return
        }
        #endif
        hostedPhotoDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let self, self.hostedPhotoRequestID == id, self.nonce == requestNonce else { return }
            if reuseStill { self.failHostedPhotoPreparation(reuseStill: true) }
            else { self.failPhotoCommand() }
        }
        webView.callAsyncJavaScript("return window.CardShowBridge?.prepareHostedPhoto(expectedNonce, binder, reuseStill);",
            arguments: ["expectedNonce": requestNonce, "binder": binder, "reuseStill": reuseStill],
            in: nil, in: .page) { [weak self] reply in
                guard let self, self.hostedPhotoRequestID == id, self.nonce == requestNonce else { return }
                guard self.allowsRecognitionReply(nonce: requestNonce), self.captureMode == .photo,
                      !self.priceTagCaptureEnabled, !self.textRecognitionBusy,
                      reuseStill ? (self.photoState == .ready || self.photoState == .noMatch) : self.photoState == .processing else {
                    self.invalidateHostedPhoto()
                    return
                }
                do {
                    guard let body = try reply.get() as? [String: Any] else { throw BridgeFailure.invalidPayload }
                    let data = try JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes)
                    let prepared = try NSPPhoto.prepared(data, nonce: requestNonce, binder: binder)
                    self.finishHostedPhotoPreparation(prepared, reuseStill: reuseStill)
                } catch {
                    self.failHostedPhotoPreparation(reuseStill: reuseStill)
                }
        }
    }

    func clearHostedPhoto() {
        let interruptedShutter = preparingHostedPhoto && !hostedPhotoReusesStill
        invalidateHostedPhoto()
        if interruptedShutter, photoState == .processing {
            synchronizePhotoState(.failed)
        }
    }

    private func invalidateHostedPhoto() {
        hostedPhotoRequestID = UUID()
        hostedPhotoDeadline?.cancel(); hostedPhotoDeadline = nil
        if preparingHostedPhoto { preparingHostedPhoto = false }
        if hostedPhoto != nil { hostedPhoto = nil }
    }

    private func failHostedPhotoPreparation(reuseStill: Bool) {
        invalidateHostedPhoto()
        if !reuseStill { synchronizePhotoState(.failed) }
        status = "Could not prepare this photo. Take another photo to try again."
    }

    private func finishHostedPhotoPreparation(_ prepared: NSPPhoto, reuseStill: Bool) {
        hostedPhotoRequestID = UUID()
        hostedPhotoDeadline?.cancel(); hostedPhotoDeadline = nil
        if !reuseStill {
            recognitionReviewHeld = true
            synchronizePhotoState(.ready)
            status = "Photo ready to preview."
        }
        hostedPhoto = prepared
        preparingHostedPhoto = false
    }

    func retakePhoto() {
        guard canRetakePhoto else { return }
        prepareNextPhoto()
    }

    /// Once the review releases its still, begin the next preview while its
    /// sheet is closing. A bridge that is still hidden defers camera access.
    func prepareNextPhoto() {
        guard captureMode == .photo, !documentFailed, photoAwaitingRetake || photoState.isResting else { return }
        invalidateTextRecognition()
        cancelReferenceRequests()
        photoTextAttempted = false; recognitionReviewHeld = false; textRecognitionMessage = nil
        photoAwaitingRetake = false
        normalizer = TCGBridgeNormalizer(); reviewRelease.discardPending()
        if resourceMode != .cooling {
            updatePhotoState(.off)
            status = "Starting camera for another photo…"
        }
        dispatchPhotoCommand("retakePhoto")
    }

    /// Undo can reopen a saved selection after the next preview already began.
    func holdRestoredPhotoReview() {
        guard captureMode == .photo, !documentFailed, !photoAwaitingRetake else { return }
        invalidatePhotoCommand()
        photoAwaitingRetake = true; photoRestingState = .ready
        recognitionReviewHeld = true
        if resourceMode != .cooling, resourceForeground {
            updatePhotoState(.ready)
        }
        dispatchPhotoCommand("holdPhotoReview")
    }

    /// An explicit retry discards an interrupted photo before the next page is
    /// installed, so retry opens framing directly instead of a failed still.
    func preparePhotoRetry() {
        guard !active, captureMode == .photo else { return }
        invalidatePhotoCommand()
        photoAwaitingRetake = false; photoRestingState = .failed
        normalizer = TCGBridgeNormalizer(); updatePhotoState(.off)
    }

    private func allowsPhotoCommand(retake: Bool) -> Bool {
        #if DEBUG
        let fixtureDocumentReady = usesPhotoLayoutFixture
        #else
        let fixtureDocumentReady = false
        #endif
        let documentReady = !documentFailed && (fixtureDocumentReady || (bridgeInstalled && Self.allowed(webView.url)))
        return ScannerPhotoCommandPolicy.allows(mode: captureMode, state: photoState, retake: retake,
            active: active, foreground: resourceForeground, manual: manualSearchSuspended,
            cooling: resourceMode == .cooling, documentReady: documentReady)
    }

    private var photoReviewConfiguration: Any {
        if captureMode == .photo && photoAwaitingRetake { return photoRestingState.rawValue }
        return NSNull()
    }

    private func invalidatePhotoCommand() {
        invalidateHostedPhoto()
        photoCommandID = UUID(); photoCommandDeadline?.cancel(); photoCommandDeadline = nil
    }

    private func updatePhotoState(_ state: PhotoScanState) {
        if state != .framing { clearFocusHint() }
        if ![.ready, .noMatch, .processing].contains(state) { invalidateHostedPhoto() }
        guard photoState != state else { return }
        photoState = state
        DiagnosticLog.shared.record("scanner.photo_state", ["phase": state.rawValue])
    }

    private func dispatchPhotoCommand(_ operation: String, mode: ScannerCaptureMode? = nil) {
        #if DEBUG
        if usesPhotoLayoutFixture {
            guard active, !documentFailed else { return }
            switch operation {
            case "capturePhoto":
                if missNextPhotoFixture {
                    missNextPhotoFixture = false
                    synchronizePhotoState(.noMatch)
                    return
                }
                if let singlePhotoFixture {
                    do {
                        let match = try singlePhotoFixture.get().match(game: game)
                        synchronizePhotoState(.ready)
                        continuation.yield(match)
                    } catch {
                        synchronizePhotoState(.failed)
                    }
                    return
                }
                synchronizePhotoState(.ready)
                var match = ScannerPhotoLayoutFixture.match(game: game)
                if !priceTagCaptureEnabled && NSPAccount.shared.mode == .hybrid {
                    match.capturedImageData = ScannerPhotoLayoutFixture.binderPage(game: game).capturedImageData
                }
                continuation.yield(match)
            case "captureBinderPage":
                // Only a debug UI fixture can inject a saved, offline shutter reply.
                if let replay = ProcessInfo.processInfo.environment["POKEDEN_BINDER_REPLAY"] {
                    do {
                        let page = try ScannerBinderPage.review(Data(replay.utf8), nonce: "binder-replay", game: game)
                        finishBinderCapture(page)
                    } catch {
                        synchronizePhotoState(.failed)
                    }
                } else {
                    finishBinderCapture(ScannerPhotoLayoutFixture.binderPage(game: game))
                }
            case "retakePhoto": synchronizePhotoState(.framing)
            default: break
            }
            return
        }
        #endif
        guard active, bridgeInstalled, !documentFailed, Self.allowed(webView.url),
              ["setCaptureMode", "capturePhoto", "captureBinderPage", "retakePhoto", "holdPhotoReview"].contains(operation) else { return }
        invalidatePhotoCommand()
        let id = photoCommandID, requestNonce = nonce
        let timeout: Duration = operation == "holdPhotoReview" ? .seconds(1) : .seconds(30)
        photoCommandDeadline = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, self.active, self.nonce == requestNonce, self.photoCommandID == id else { return }
            self.failPhotoCommand()
        }
        var arguments: [String: Any] = ["expectedNonce": requestNonce]
        if let mode { arguments["mode"] = mode.rawValue }
        let code: String
        switch operation {
        case "setCaptureMode":
            code = "return await window.CardShowBridge?.setCaptureMode(mode, expectedNonce);"
        case "capturePhoto":
            arguments["includePreview"] = !priceTagCaptureEnabled && NSPAccount.shared.mode == .hybrid
            code = "return await window.CardShowBridge?.capturePhoto(expectedNonce, includePreview);"
        case "captureBinderPage":
            arguments["allowPageWithoutTags"] = allowsPageWithoutTags
            code = "return await window.CardShowBridge?.captureBinderPage(expectedNonce, allowPageWithoutTags);"
        default:
            code = "return await window.CardShowBridge?.\(operation)(expectedNonce);"
        }
        webView.callAsyncJavaScript(code, arguments: arguments, in: nil, in: .page) { [weak self] result in
            guard let self, self.active, self.nonce == requestNonce, self.photoCommandID == id else { return }
            self.photoCommandDeadline?.cancel(); self.photoCommandDeadline = nil
            if operation == "captureBinderPage" {
                guard self.captureMode == .photo, self.photoAwaitingRetake, self.resourceForeground,
                      self.resourceMode != .cooling, !self.documentFailed, !self.manualSearchSuspended else { return }
                guard self.supportsBinderPage,
                      case .success(let reply) = result, let page = reply as? [String: Any] else {
                    self.synchronizePhotoState(.failed)
                    return
                }
                do {
                    let data = try JSONSerialization.data(withJSONObject: page)
                    let first = try ScannerBinderPage.review(data, nonce: requestNonce, game: self.game)
                    self.finishBinderCapture(first)
                } catch {
                    self.synchronizePhotoState(.failed)
                }
                return
            }
            guard case .success(let accepted) = result, accepted as? Bool == true else {
                self.failPhotoCommand(); return
            }
        }
    }

    private func finishBinderCapture(_ first: ScanResult?) {
        guard let first else {
            // A page with several titles must never trigger single-card OCR.
            photoTextAttempted = true
            synchronizePhotoState(.noMatch)
            status = "No clear cards on this page. Retake the photo with the whole page in focus."
            return
        }
        synchronizePhotoState(.ready)
        recognitionReviewHeld = true
        continuation.yield(first)
    }

    private func failPhotoCommand() {
        // Retire uncertain page work before allowing a later photograph. This
        // also prevents a delayed result from becoming a card in another job.
        webView.setCameraCaptureState(.none, completionHandler: nil)
        stop(); documentFailed = true
        if captureMode == .photo {
            photoAwaitingRetake = true; photoRestingState = .failed; updatePhotoState(.failed)
        }
        status = "Photo Scan could not finish. Retry the scanner, then take another photo."
    }
    private func photoDocumentFailed() {
        invalidateTextRecognition()
        invalidatePhotoCommand()
        if captureMode == .photo { updatePhotoState(.failed) }
    }
    func comparePossibleMatches(_ offer: ScannerComparisonOffer) {
        guard comparisonOffer == offer, manualSearchSuggested, comparisonDeadline == nil else { return }
        guard allowsRecognitionReply(nonce: offer.nonce), captureMode == .live,
              !textRecognitionBusy, !recognitionReviewHeld else {
            resumeAfterManualSearchPrompt()
            return
        }
        comparisonDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, self.comparisonOffer == offer else { return }
            self.resetRecognition()
            DiagnosticLog.shared.record("scanner.comparison_timeout")
        }
        webView.callAsyncJavaScript("return window.CardShowBridge?.comparePossibleMatches(expectedNonce, comparisonID);",
            arguments: ["expectedNonce": offer.nonce, "comparisonID": offer.id], in: nil, in: .page) { [weak self] reply in
                guard let self, self.comparisonOffer == offer, self.comparisonDeadline != nil else { return }
                guard self.allowsRecognitionReply(nonce: offer.nonce), self.captureMode == .live,
                      !self.textRecognitionBusy, !self.recognitionReviewHeld else {
                    self.resetRecognition()
                    return
                }
                do {
                    guard let body = try reply.get() as? [String: Any] else {
                        self.expireComparison()
                        return
                    }
                    let data = try JSONSerialization.data(withJSONObject: body)
                    let result = try offer.review(data, game: self.game, priceTags: self.priceTagCaptureEnabled)
                    self.manualSearchSuggested = false
                    self.recognitionReviewHeld = true
                    self.normalizer = TCGBridgeNormalizer()
                    DiagnosticLog.shared.record("scanner.comparison_opened")
                    self.continuation.yield(result)
                } catch {
                    self.resetRecognition()
                    DiagnosticLog.shared.record("scanner.comparison_failed")
                }
        }
    }
    private func expireComparison() {
        guard comparisonOffer != nil else { return }
        resumeAfterManualSearchPrompt()
        status = "Comparison expired. Hold the card steady to try again."
    }
    func resumeAfterManualSearchPrompt() {
        guard active, manualSearchSuggested else { return }
        manualSearchSuggested = false
        DiagnosticLog.shared.record("scanner.manual_search_resumed")
        webView.evaluateJavaScript("window.CardShowBridge?.resumeAfterManualSearchPrompt()", completionHandler: nil)
    }
    func suspendForManualSearch() {
        guard active, !manualSearchSuspended else { return }
        invalidateTextRecognition()
        manualSearchSuspended = true; manualSearchSuggested = false
        cancelReferenceRequests()
        recognitionReviewHeld = false; textRecognitionMessage = nil
        invalidatePhotoCommand()
        if captureMode == .photo { updatePhotoState(.off) }
        normalizer = TCGBridgeNormalizer(); reviewRelease.discardPending()
        dispatchManualSearch("suspendForManualSearch")
    }
    func resumeAfterManualSearch() {
        guard active, manualSearchSuspended else { return }
        manualSearchSuspended = false
        guard !documentFailed else {
            if captureMode == .photo && resourceMode != .cooling { updatePhotoState(.failed) }
            return
        }
        DiagnosticLog.shared.record("scanner.manual_search_resumed")
        dispatchManualSearch("resumeAfterManualSearch")
    }
    private func dispatchManualSearch(_ operation: String) {
        #if DEBUG
        if usesPhotoLayoutFixture {
            if operation == "resumeAfterManualSearch" { synchronizePhotoState(.framing) }
            return
        }
        #endif
        guard bridgeInstalled, !documentFailed else { return }
        let requestNonce = nonce
        guard let data = try? JSONEncoder().encode(requestNonce), let argument = String(data: data, encoding: .utf8) else { return }
        // WebKit can finish an old queued evaluation after navigation. The JS
        // document checks its own nonce before applying a warm transition.
        webView.evaluateJavaScript("window.CardShowBridge?.\(operation)(\(argument)); null;") { [weak self] _, error in
            guard let self, self.active, self.nonce == requestNonce, error != nil else { return }
            self.documentFailed = true
            self.photoDocumentFailed()
            self.status = "Scanner could not resume. Tap Retry Live Scanner."
        }
    }
    func refreshDatabase() {
        guard active, resourceForeground, !textRecognitionBusy, !manualSearchSuspended,
              downloadPreviewState.action == nil else { return }
        downloadRefreshStatus = status
        suspendForManualSearch()
        downloadRefreshSuspended = true
        manualSearchSuggested = false
        status = "Checking database download size…"
        beginDownloadPreview(action: .refresh)
    }
    private func beginDownloadPreview(action: ScannerDownloadGateAction) {
        let requestNonce = nonce
        downloadGate.begin(game: game, action: action) { [weak self] in
            guard let self, self.active, self.nonce == requestNonce else { return }
            self.preparedDownloadAction = action
            self.continuePreparedDownload()
        }
    }
    private func continuePreparedDownload() {
        guard active, resourceForeground, let action = preparedDownloadAction else { return }
        preparedDownloadAction = nil
        switch action {
        case .initialLoad:
            status = resourceMode == .cooling ? Self.coolingStatus : "Starting bundled scanner…"
            loadBundledPage(restartingServer: false)
        case .refresh:
            releaseDownloadRefreshHold()
            manualSearchSuggested = false
            status = "Checking for database updates…"
            webView.evaluateJavaScript("window.CardShowBridge?.refreshDatabase(); null;", completionHandler: nil)
        }
    }
    func approveDownloadPreview() {
        guard active, resourceForeground else { return }
        downloadGate.approve()
    }
    func continueWithoutDownloadEstimate() {
        guard active, resourceForeground else { return }
        downloadGate.continueWithoutEstimate()
    }
    func retryDownloadPreview() {
        guard active, resourceForeground else { return }
        downloadGate.retry()
    }
    func cancelDownloadPreview() {
        let action = downloadPreviewState.action
        downloadGate.cancel()
        if action == .initialLoad { stop() }
        else if action == .refresh { releaseDownloadRefreshHold() }
    }
    private func releaseDownloadRefreshHold() {
        guard downloadRefreshSuspended else { return }
        let previousStatus = downloadRefreshStatus
        downloadRefreshSuspended = false; downloadRefreshStatus = nil
        resumeAfterManualSearch()
        if resourceMode == .cooling { status = Self.coolingStatus }
        else if let previousStatus { status = previousStatus }
    }
    func resetRecognition() {
        invalidateTextRecognition()
        clearHostedPhoto()
        cancelReferenceRequests()
        recognitionReviewHeld = false; textRecognitionMessage = nil
        manualSearchSuggested = false
        reviewRelease.discardPending()
        normalizer = TCGBridgeNormalizer()
        webView.evaluateJavaScript("window.CardShowBridge?.resetRecognition()", completionHandler: nil)
    }
    func markScanIssue(_ issue: ScannerIssueKind) {
        guard active, Self.allowed(webView.url) else { return }
        let requestNonce = nonce
        Task { [weak self] in
            guard let self, self.active, self.nonce == requestNonce else { return }
            do {
                let marked = try await self.webView.callAsyncJavaScript("return window.CardShowBridge?.markScanIssue(reason) === true;",
                    arguments: ["reason": issue.rawValue], in: nil, contentWorld: .page)
                guard self.active, self.nonce == requestNonce else { return }
                self.status = marked as? Bool == true
                    ? "Scan issue marked. Keep this card steady for a few seconds."
                    : "Scanner is not ready to mark an issue yet."
            } catch {
                guard self.active, self.nonce == requestNonce else { return }
                DiagnosticLog.shared.failure("scanner.issue_marker_failed", error)
                self.status = "Could not mark this issue. Scanning can continue."
            }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let permitted = active && action.targetFrame?.isMainFrame == true && Self.allowed(action.request.url)
        if !permitted { DiagnosticLog.shared.record("web.navigation_blocked") }
        decisionHandler(permitted ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard active, webView === self.webView, let navigation, navigation === pageNavigation, Self.allowed(webView.url) else { return }
        pageNavigation = nil
        let requestNonce = nonce
        let installedSuspended = manualSearchSuspended
        let installedCaptureMode = captureMode
        let installedPhotoReview = captureMode == .photo && photoAwaitingRetake
        let installedPriceTagCapture = priceTagCaptureEnabled
        let installedDeliveryDiagnostics = DiagnosticLog.shared.enabled
        deliveryDiagnosticsEnabled = installedDeliveryDiagnostics
        if recoveryAttempts > 0 { DiagnosticLog.shared.record("scanner.local_recovered", ["quantity": String(recoveryAttempts)]) }
        DiagnosticLog.shared.record("web.page_loaded")
        guard let url = Bundle.main.url(forResource: "TCGTrackingBridge", withExtension: "js"),
              let source = try? String(contentsOf: url, encoding: .utf8),
              let gameKey = TCGGameRegistry.scannerKey(for: game) else {
            documentFailed = true
            photoDocumentFailed()
            DiagnosticLog.shared.record("web.resource_missing")
            status = "Scanner adapter resource or game configuration is missing."; return
        }
        var config: [String: Any] = [
            "nonce": nonce, "game": gameKey, "autoStart": true, "cacheToken": LocalScannerServer.shared.cacheToken,
            "steadyCardBorder": UserDefaults.standard.object(forKey: "steadyCardBorder") as? Bool ?? true,
            "compareWeakMatches": true, "previewAssist": true,
            "manualSearchSuspended": manualSearchSuspended, "resourceMode": resourceMode.rawValue, "foreground": resourceForeground,
            "captureMode": captureMode.rawValue, "priceTagCaptureEnabled": installedPriceTagCapture,
            "diagnosticsEnabled": installedDeliveryDiagnostics, "photoReviewState": photoReviewConfiguration
        ]
        let labels = ScannerPhotoCameraPreference.labelsByFacing()
        config["cameraFacing"] = cameraFacing.rawValue
        config["explicitCameraSelection"] = explicitCameraSelection
        config["rearCameraLabels"] = labels[.rear] ?? []
        config["frontCameraLabels"] = labels[.front] ?? []
        if let label = ScannerPhotoCameraPreference.preferredLabel() {
            config["preferredPhotoCameraLabel"] = label
        }
        // Keep localized camera names in structured arguments. Installation
        // returns immediately while the bridge continues asynchronous startup.
        webView.callAsyncJavaScript(source + "\nwindow.CardShowBridge.install(configuration); return null;",
            arguments: ["configuration": config], in: nil, in: .page) { [weak self] result in
            guard let self, self.active, self.nonce == requestNonce else { return }
            if case let .failure(error) = result {
                self.documentFailed = true; self.photoDocumentFailed(); DiagnosticLog.shared.failure("web.injection_failed", error)
                self.cancelReferenceRequests()
                self.status = "Could not initialize bundled scanner modules. Retry Live Scanner."
            } else {
                self.bridgeInstalled = true
                self.dispatchResourceMode()
                if self.deliveryDiagnosticsEnabled != installedDeliveryDiagnostics { self.dispatchDeliveryDiagnostics() }
                if self.priceTagCaptureEnabled != installedPriceTagCapture { self.dispatchPriceTagCapture() }
                if self.captureMode != installedCaptureMode {
                    self.dispatchPhotoCommand("setCaptureMode", mode: self.captureMode)
                } else if installedPhotoReview && !self.photoAwaitingRetake {
                    self.dispatchPhotoCommand("retakePhoto")
                } else if !installedPhotoReview && self.photoAwaitingRetake {
                    self.dispatchPhotoCommand("holdPhotoReview")
                }
                // Pause/dismissal may have arrived after config was captured
                // but before this document installed its bridge callbacks.
                if self.manualSearchSuspended || installedSuspended {
                    self.dispatchManualSearch(self.manualSearchSuspended ? "suspendForManualSearch" : "resumeAfterManualSearch")
                }
            }
        }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        pageFailed(webView, navigation: navigation, error: error, event: "web.load_failed")
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        pageFailed(webView, navigation: navigation, error: error, event: "web.navigation_failed")
    }
    private func pageFailed(_ webView: WKWebView, navigation: WKNavigation?, error: Error, event: String) {
        guard active, webView === self.webView, let navigation, navigation === pageNavigation else { return }
        pageNavigation = nil
        let failure = error as NSError
        if failure.domain == NSURLErrorDomain && failure.code == URLError.cancelled.rawValue { return }
        DiagnosticLog.shared.failure(event, error)
        if ScannerPageRecoveryPolicy.allowsRetry(error: error, attempts: recoveryAttempts) {
            recoveryAttempts += 1
            DiagnosticLog.shared.record("scanner.local_retry", ["code": String(failure.code), "quantity": String(recoveryAttempts)])
            status = "Reconnecting scanner…"
            loadBundledPage(restartingServer: true)
        } else {
            documentFailed = true
            cancelReferenceRequests()
            photoDocumentFailed()
            DiagnosticLog.shared.record("scanner.local_load_failed", ["quantity": String(recoveryAttempts),
                "reason": recoveryAttempts > 0 ? "retry_exhausted" : "not_retryable"])
            status = "Scanner could not reconnect. Tap Retry Live Scanner."
        }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard active, webView === self.webView else { return }
        pageTask?.cancel(); pageTask = nil; pageNavigation = nil; manualSearchSuggested = false
        documentFailed = true
        bridgeInstalled = false
        cancelReferenceRequests()
        photoDocumentFailed()
        reviewRelease.restart()
        DiagnosticLog.shared.record("web.process_terminated")
        status = "Scanner process stopped. Tap Retry Live Scanner."
        continuation.yield(ScanResult(id: UUID(), candidates: [], accepted: false, same: true, visible: false))
    }
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        guard resourceMode != .cooling, !documentFailed else { decisionHandler(.deny); return }
        let scheme = origin.protocol, host = origin.host, port = origin.port
        let mainFrame = frame.isMainFrame, cameraOnly = type == .camera
        let context = ScannerCameraRequestContext(active: active, scheme: scheme, host: host, port: port,
            mainFrame: mainFrame, cameraOnly: cameraOnly, documentURL: webView.url, expectedPageURL: Self.pageURL)
        guard webView === self.webView, context.isTrusted else {
            DiagnosticLog.shared.record("camera.permission_request", ["reason": "untrusted"])
            decisionHandler(.deny); return
        }
        let authorization = ScannerCameraAuthorizationCoordinator.shared
        switch ScannerCameraPermissionAction.action(for: authorization.authorizationStatus) {
        case .grant:
            DiagnosticLog.shared.record("camera.permission_request", ["reason": "native_authorized"])
            decisionHandler(.grant)
        case .deny:
            status = Self.deniedCameraStatus
            DiagnosticLog.shared.record("camera.permission_request", ["reason": "native_denied"])
            decisionHandler(.deny)
        case .requestNativeAccess:
            let requestNonce = nonce
            DiagnosticLog.shared.record("camera.permission_request", ["reason": "native_requested"])
            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView, self.active, self.nonce == requestNonce,
                      webView === self.webView else { decisionHandler(.deny); return }
                let granted = await authorization.authorize()
                let current = ScannerCameraRequestContext(active: self.active, scheme: scheme, host: host, port: port,
                    mainFrame: mainFrame, cameraOnly: cameraOnly, documentURL: webView.url, expectedPageURL: Self.pageURL)
                guard self.nonce == requestNonce, webView === self.webView, current.isTrusted else {
                    decisionHandler(.deny); return
                }
                guard self.resourceMode != .cooling, !self.documentFailed else { decisionHandler(.deny); return }
                if !granted { self.status = Self.deniedCameraStatus }
                DiagnosticLog.shared.record("camera.permission_result", ["reason": granted ? "native_authorized" : "native_denied"])
                decisionHandler(granted ? .grant : .deny)
            }
        }
    }
    /// Apply a validated event after the message handler checks the page origin
    /// and nonce. Resting states are associated with an outstanding still.
    func synchronizePhotoState(_ state: PhotoScanState) {
        guard captureMode == .photo || state == .off else { return }
        if resourceMode == .cooling { updatePhotoState(captureMode == .photo ? .cooling : .off); return }
        guard resourceForeground, !manualSearchSuspended else { return }
        // A retained review may publish its resting state while a
        // return to framing is already queued (such as during install).
        if state.isResting, !photoAwaitingRetake, !documentFailed { return }
        if state == .framing, photoAwaitingRetake { return }
        if state == .processing {
            photoTextAttempted = false; recognitionReviewHeld = false; textRecognitionMessage = nil
            normalizer = TCGBridgeNormalizer(); photoAwaitingRetake = true; photoRestingState = .failed
        } else if state.isResting {
            photoAwaitingRetake = true; photoRestingState = state
        }
        updatePhotoState(state)
        switch state {
        case .off: break
        case .framing:
            photoTextAttempted = false; textRecognitionMessage = nil
            status = "Photo Scan ready."
        case .processing: status = "Scanning photo… Camera is off."
        case .ready: status = "Photo scanned. Review the card or take another photo."
        case .noMatch: status = "No card found in this photo. Retake it or search manually."
        case .failed: status = "Photo could not be scanned. Retake it or search manually."
        case .cooling: status = Self.coolingStatus
        }
        if state == .noMatch && !photoTextAttempted { readCardText() }
    }
    fileprivate func receive(_ message: WKScriptMessage) {
        guard active, message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.protocol == "http",
              message.frameInfo.securityOrigin.host == "127.0.0.1",
              message.frameInfo.securityOrigin.port == Int(LocalScannerServer.port),
              Self.allowed(webView.url) else { return }
        do {
            let data = try JSONSerialization.data(withJSONObject: message.body)
            guard data.count <= 1_200_000 else { throw BridgeFailure.invalidPayload }
            let envelope = try JSONDecoder().decode(TCGBridgeEnvelope.self, from: data)
            guard envelope.nonce == nonce else { return }
            if envelope.kind == "preview" || envelope.kind == "cameraEvent" {
                receivePreviewEvent(envelope)
                return
            }
            if envelope.kind == "diagnostic" { logDiagnostic(envelope); return }
            if let state = PhotoScanState.validated(envelope) {
                synchronizePhotoState(state)
                return
            }
            if envelope.kind == "photoState" { return }
            if captureMode == .photo && !resourceForeground && envelope.kind != "status" { return }
            if captureMode == .photo && envelope.kind == "scan" {
                guard photoAwaitingRetake, photoState == .processing || photoState == .ready else { return }
            }
            if resourceMode == .cooling && envelope.kind != "status" { return }
            if manualSearchSuspended && envelope.kind != "status" { return }
            // The one-shot text operation owns the snapshot/review boundary.
            if (textRecognitionBusy || recognitionReviewHeld) && ["scan", "hide", "manualSearchSuggested"].contains(envelope.kind) { return }
            if envelope.kind == "manualSearchSuggested" {
                guard captureMode == .live, !manualSearchSuggested else { return }
                comparisonOffer = ScannerComparisonOffer(envelope)
                manualSearchSuggested = true
                guard resourceForeground else { resumeAfterManualSearchPrompt(); return }
                DiagnosticLog.shared.record(comparisonOffer == nil ? "scanner.manual_search_suggested" : "scanner.comparison_offered")
                return
            }
            if envelope.kind == "comparisonExpired", let id = envelope.comparisonID, comparisonOffer?.id == id {
                expireComparison()
                return
            }
            if envelope.comparisonID != nil { return }
            if envelope.kind == "status" {
                if textRecognitionBusy { return }
                let cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
                status = cameraStatus == .denied || cameraStatus == .restricted
                    ? Self.deniedCameraStatus : resourceMode == .cooling ? Self.coolingStatus : String((envelope.message ?? "").prefix(1000))
                return
            }
            // The popup owns this unresolved attempt. A late recognition/hide
            // message must not present another screen while the user decides.
            if manualSearchSuggested && (envelope.kind == "scan" || envelope.kind == "hide") { return }
            if let result = try normalizer.receive(envelope, game: game, priceTagCaptureEnabled: priceTagCaptureEnabled) {
                recognitionReviewHeld = result.visible && !result.candidates.isEmpty
                continuation.yield(result)
            }
        } catch { DiagnosticLog.shared.failure("bridge.result_rejected", error); status = "Scanner result rejected: \(error.localizedDescription)" }
    }
    private func logDiagnostic(_ message: TCGBridgeEnvelope) {
        guard let record = ScannerDiagnosticRecord.validated(message) else { return }
        switch message.event {
        case "startup_started": cameraAvailability = .waiting
        case "camera_backgrounded" where !documentFailed: cameraAvailability = .waiting
        case "camera_interrupted": cameraAvailability = .unavailable
        case "scanner_ready": cameraAvailability = .ready
        case "startup_failed" where message.stage == "camera" || message.stage == "video":
            cameraAvailability = .unavailable
        default: break
        }
        if let event = message.event, ["startup_failed", "camera_interrupted", "javascript_error", "javascript_rejection"].contains(event) {
            documentFailed = true
            cancelReferenceRequests()
            photoDocumentFailed()
        }
        if message.event == "scanner_ready" { documentFailed = false }
        if let event = message.event, ["startup_started", "startup_failed", "camera_interrupted", "camera_backgrounded", "javascript_error", "javascript_rejection"].contains(event) {
            reviewRelease.loading()
        }
        if message.event == "scanner_ready", let ref = reviewRelease.becameReady() { dispatchReviewRelease(ref) }
        DiagnosticLog.shared.record(record.event, record.fields, sampleEvery: record.sampleEvery)
    }

}

@MainActor private final class WeakScanMessageHandler: NSObject, WKScriptMessageHandler {
    weak var owner: TCGTrackingScannerProvider?
    init(owner: TCGTrackingScannerProvider) { self.owner = owner }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) { owner?.receive(message) }
}

@MainActor final class ScannerRecognitionReply {
    private var handler: ((Any?, String?) -> Void)?

    init(_ handler: @escaping (Any?, String?) -> Void) { self.handler = handler }

    func finish(_ value: Any? = nil) {
        guard let handler else { return }
        self.handler = nil
        handler(value ?? NSNull(), nil)
    }
}

@MainActor private final class WeakReferenceMessageHandler: NSObject, WKScriptMessageHandlerWithReply {
    private weak var owner: TCGTrackingScannerProvider?

    init(owner: TCGTrackingScannerProvider) { self.owner = owner }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        let reply = ScannerRecognitionReply(replyHandler)
        guard let owner else { reply.finish(); return }
        owner.receiveReference(message, reply: reply)
    }
}

struct TCGScannerWebView: UIViewRepresentable {
    let provider: TCGTrackingScannerProvider
    func makeUIView(context: Context) -> WKWebView { provider.webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct CameraStatusView: View {
    @ObservedObject var provider: TCGTrackingScannerProvider
    var body: some View {
        Text(provider.status).font(.caption).multilineTextAlignment(.center)
            .frame(maxWidth: .infinity).accessibilityAddTraits(.updatesFrequently)
    }
}
