import Foundation
import ImageIO
import Vision

/// Transient, normalized observations from one camera image. Never persisted or
/// written to diagnostics. Vision coordinates have their origin at bottom left.
struct ScannerTextObservation: Sendable, Equatable {
    var text: String
    var confidence: Float
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    fileprivate var isUsable: Bool {
        confidence.isFinite && (0.25...1).contains(confidence) &&
            !text.isEmpty && text.count <= 200 &&
            [x, y, width, height].allSatisfy { $0.isFinite && (0...1).contains($0) } &&
            width > 0 && height > 0 && x + width <= 1.001 && y + height <= 1.001
    }
}

protocol ScannerTextRecognizing: Sendable {
    func recognize(_ image: Data) async throws -> [ScannerTextObservation]
}

enum ScannerTextRecognitionFailure: Error {
    case invalidImage
}

/// A single accurate on-device pass, outside the main actor and live frame loop.
struct ScannerTextRecognizer: ScannerTextRecognizing {
    func recognize(_ image: Data) async throws -> [ScannerTextObservation] {
        let operation = ScannerTextVisionOperation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                operation.start(image, continuation: continuation)
            }
        } onCancel: {
            operation.cancel()
        }
    }
}

/// The lock protects only cancellation and the currently executing Vision
/// request. Request construction, execution and result access share one queue.
private final class ScannerTextVisionOperation: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "scanner.text-recognition", qos: .utility)
    private let lock = NSLock()
    private var cancelled = false
    private var request: VNRecognizeTextRequest?

    func cancel() {
        lock.lock()
        cancelled = true
        let pending = request
        lock.unlock()
        pending?.cancel()
    }

    private func checkCancellation() throws {
        lock.lock()
        let stopped = cancelled
        lock.unlock()
        if stopped { throw CancellationError() }
    }

    func start(_ image: Data, continuation: CheckedContinuation<[ScannerTextObservation], Error>) {
        Self.queue.async { [self] in
            do {
                try checkCancellation()
                // Check compressed bytes and dimensions before image decoding.
                // Canvas-generated JPEGs are already oriented; no Photos access
                // or EXIF-dependent orientation guesses are needed here.
                guard !image.isEmpty, image.count <= 2_000_000,
                      let source = CGImageSourceCreateWithData(image as CFData,
                        [kCGImageSourceShouldCache: false] as CFDictionary),
                      CGImageSourceGetCount(source) == 1,
                      CGImageSourceGetType(source) as String? == "public.jpeg",
                      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
                      let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
                      (1...2048).contains(width.intValue), (1...2048).contains(height.intValue) else {
                    throw ScannerTextRecognitionFailure.invalidImage
                }
                let recognition = VNRecognizeTextRequest()
                recognition.recognitionLevel = .accurate
                recognition.preferBackgroundProcessing = true
                recognition.recognitionLanguages = ["en-US"]
                recognition.usesLanguageCorrection = false
                recognition.minimumTextHeight = 0.008
                lock.lock()
                request = recognition
                let stopped = cancelled
                lock.unlock()
                if stopped { throw CancellationError() }
                try VNImageRequestHandler(data: image, orientation: .up, options: [:]).perform([recognition])
                try checkCancellation()
                let observations = (recognition.results ?? []).prefix(128).compactMap { result -> ScannerTextObservation? in
                    guard let text = result.topCandidates(1).first else { return nil }
                    let box = result.boundingBox
                    return ScannerTextObservation(text: String(text.string.prefix(200)), confidence: text.confidence,
                        x: Double(box.minX), y: Double(box.minY), width: Double(box.width), height: Double(box.height))
                }
                lock.lock(); request = nil; lock.unlock()
                continuation.resume(returning: observations)
            } catch {
                lock.lock()
                request = nil
                let stopped = cancelled
                lock.unlock()
                continuation.resume(throwing: stopped ? CancellationError() : error)
            }
        }
    }
}

enum ScannerPriceTagReading: Equatable, Sendable {
    case detected(StickerPrice)
    case uncertain
}

/// Reads the dedicated corner crop from one accepted card. A blank, clipped or
/// ambiguous read cannot prove a missing sticker.
enum ScannerPriceTagRecognizer {
    static func read(_ image: Data?, using recognizer: any ScannerTextRecognizing = ScannerTextRecognizer()) async -> ScannerPriceTagReading {
        guard let image, !image.isEmpty, !Task.isCancelled,
              let observations = try? await recognizer.recognize(image), !Task.isCancelled else { return .uncertain }
        return reading(from: observations)
    }

    static func reading(from observations: [ScannerTextObservation]) -> ScannerPriceTagReading {
        let rows = observations.prefix(128).filter(\.isUsable)
        let currencyRows = rows.filter { $0.text.contains("$") }
        guard currencyRows.count == 1, let priceRow = currencyRows.first,
              priceRow.x > 0.01, priceRow.x + priceRow.width < 0.99,
              priceRow.y > 0.01, priceRow.y + priceRow.height < 0.99 else { return .uncertain }

        let brand = #"poke\s*den(?:\s+collectibles)?"#
        let label = normalized(priceRow.text)
        let amount = label.replacingOccurrences(of: #"^(?:"# + brand + #")\s*\|?\s*|\s*\|?\s*(?:"# + brand + #")$"#,
            with: "", options: .regularExpression)
        let hasBrand = amount != label || rows.contains { row in
            guard row.confidence >= 0.60,
                  normalized(row.text).range(of: "^" + brand + "$", options: .regularExpression) != nil else { return false }
            let distance = abs((row.y + row.height / 2) - (priceRow.y + priceRow.height / 2))
            let gap = max(row.x - (priceRow.x + priceRow.width), priceRow.x - (row.x + row.width))
            return distance <= max(row.height, priceRow.height) / 2 && gap <= 0.14
        }
        // An explicit currency marker separates a sticker amount from card
        // numbers. Without the brand, require a large, high-confidence read.
        guard (hasBrand && priceRow.confidence >= 0.65) ||
              (priceRow.confidence >= 0.88 && priceRow.height >= 0.10),
              let value = price(in: amount) else { return .uncertain }
        if value == .individual(100), rows.contains(where: {
            normalized($0.text).range(of: #"^2\s*(?:for|/)$"#, options: .regularExpression) != nil
        }) { return .uncertain }
        return .detected(value)
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func price(in text: String) -> StickerPrice? {
        if text.range(of: #"^2(?:\s+for\s+|\s*/\s*)\$\s*1(?:\.00)?$"#, options: .regularExpression) != nil {
            return .twoForOne
        }
        guard text.range(of: #"^\$\s*[1-9][0-9]{0,8}(?:\.00)?$"#, options: .regularExpression) != nil,
              let whole = text.dropFirst().split(separator: ".").first,
              let dollars = Int64(whole.trimmingCharacters(in: .whitespaces)),
              dollars <= TagPricing.maximumCents / 100 else { return nil }
        return .individual(dollars * 100)
    }
}

struct ScannerTextHint: Equatable, Sendable {
    var name: String
    var number: String
}

/// Conservative layout hints, not a second visual matcher. Titles must be near
/// the top; collector numbers must be below them in the same horizontal region.
/// An unreadable collector number can produce a name-only *suggestion*, never
/// a verified identity. Bare damage/HP numbers are deliberately not collected.
enum ScannerTextHintParser {
    static func hints(from observations: [ScannerTextObservation]) -> [ScannerTextHint] {
        let rows = observations.prefix(128).filter(\.isUsable)
        let names = rows.compactMap { row -> (ScannerTextObservation, String)? in
            guard row.y >= 0.52,
                  let name = title(row.text) else { return nil }
            return (row, name)
        }.sorted {
            if abs($0.0.y - $1.0.y) > 0.025 { return $0.0.y > $1.0.y }
            if $0.0.confidence != $1.0.confidence { return $0.0.confidence > $1.0.confidence }
            return $0.0.x < $1.0.x
        }
        let numbers = rows.compactMap { row -> (ScannerTextObservation, String)? in
            guard row.y <= 0.42, let number = collector(row.text) else { return nil }
            return (row, number)
        }
        var hints: [ScannerTextHint] = []
        var seen = Set<String>()
        for (row, name) in names {
            let nearby = numbers.filter {
                let middle = $0.0.x + $0.0.width / 2
                return $0.0.y + $0.0.height < row.y - 0.15 &&
                    middle >= row.x - 0.15 && middle <= min(1, row.x + max(0.45, row.width + 0.18))
            }.sorted {
                // A collector near the lower left of its title is more useful
                // than a code in a neighboring binder pocket.
                let a = abs($0.0.x - row.x), b = abs($1.0.x - row.x)
                if abs(a - b) > 0.03 { return a < b }
                return $0.0.confidence > $1.0.confidence
            }
            let hint = ScannerTextHint(name: name, number: nearby.first?.1 ?? "")
            if seen.insert(name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))).inserted {
                hints.append(hint)
                if hints.count == 3 { break }
            }
        }
        return hints
    }

    private static func title(_ raw: String) -> String? {
        var value = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        value = value.replacingOccurrences(of: #"\s*(?:HP\s*\d{1,4}|\d{1,4}\s*HP)\s*$"#,
            with: "", options: [.regularExpression, .caseInsensitive])
        value = value.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "★☆•·")))
        guard (3...64).contains(value.count), value.split(separator: " ").count <= 8,
              value.unicodeScalars.filter({ CharacterSet.letters.contains($0) }).count >= 3,
              !value.contains("$"), !value.contains("/"),
              value.range(of: #"\b(?:for|during|opponent|weakness|resistance|evolves)\b"#,
                options: [.regularExpression, .caseInsensitive]) == nil,
              value.range(of: #"^(?:trainer|basic|stage\s*[0-9]*|supporter|stadium|item|ability|pokemon|pokémon)$"#,
                options: [.regularExpression, .caseInsensitive]) == nil,
              value.range(of: #"^[\p{L}\p{N}\s'’.,:!&()\-]+$"#, options: .regularExpression) != nil else { return nil }
        return value
    }

    private static func collector(_ raw: String) -> String? {
        let text = raw.uppercased()
        let patterns = [#"(?<![A-Z0-9])(?:[A-Z]{0,3}[0-9]{1,4})\s*/\s*(?:[A-Z]{0,3}[0-9]{2,4})(?![A-Z0-9])"#,
                        #"(?<![A-Z0-9])[A-Z0-9]{2,8}-[A-Z]{2}[0-9]{2,4}(?![A-Z0-9])"#]
        for pattern in patterns {
            if let range = text.range(of: pattern, options: .regularExpression) {
                return text[range].replacingOccurrences(of: " ", with: "")
            }
        }
        return nil
    }
}

struct ScannerTextCatalogMatcher: Sendable {
    private let catalog: any CardCatalogSearching
    init(catalog: any CardCatalogSearching = CachedCardCatalog.shared) { self.catalog = catalog }

    func candidates(from observations: [ScannerTextObservation], game: String) async throws -> [CardCandidate] {
        try Task.checkCancellation()
        let hints = ScannerTextHintParser.hints(from: observations)
        var matches: [CardCandidate] = []
        var seen = Set<String>()
        func append(_ cards: [CardCandidate]) {
            for var card in cards.prefix(5) where matches.count < 5 {
                guard card.identity.game == game, seen.insert(card.identity.productID).inserted else { continue }
                // Catalog hints must not inherit old quotes/SKUs or look like a
                // measured visual probability. Review resolves the printing.
                card.confidence = 0
                card.requiresPrintingSelection = true
                card.identity.skuID = nil
                card.marketPrice = nil
                card.marketPriceMetadata = nil
                card.printingQuotes = nil
                matches.append(card)
            }
        }
        // Prefer the combined identity before spending the bounded fallback
        // searches on title-only suggestions. Never search a number by itself.
        for hint in hints where !hint.number.isEmpty {
            try Task.checkCancellation()
            append(try await catalog.search(hint.name, game: game, limit: 5,
                filters: CardCatalogFilters(number: hint.number)))
            try Task.checkCancellation()
            if matches.count == 5 { return matches }
        }
        if !matches.isEmpty { return matches }
        for hint in hints {
            try Task.checkCancellation()
            append(try await catalog.search(hint.name, game: game, limit: 5))
            try Task.checkCancellation()
            if matches.count == 5 { break }
        }
        return matches
    }
}
