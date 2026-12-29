import Foundation

struct CardIdentity: Codable, Hashable, Sendable {
    var game: String
    var productID: String
    var skuID: String?
    var printing: String
    var language: String = "English"
    var condition: String = "Near Mint"
}

struct CardPrinting: Codable, Hashable, Sendable {
    var label: String
    var skuID: String?
    var marketPrice: Decimal?
}

struct CardCandidate: Identifiable, Codable, Hashable, Sendable {
    var id: String { identity.productID + "|" + identity.printing + "|" + (identity.skuID ?? "") }
    var identity: CardIdentity
    var name: String
    var set: String
    var number: String
    var marketPrice: Decimal?
    var imageURL: URL?
    var confidence: Double
    var printings: [String]
    var printingQuotes: [CardPrinting]? = nil
    var requiresPrintingSelection: Bool? = nil
    var marketPriceMetadata: MarketPriceMetadata? = nil

    func withCondition(_ condition: String) -> Self {
        guard identity.condition != condition else { return self }
        var card = self
        card.identity.condition = condition
        card.identity.skuID = nil
        card.marketPrice = nil
        card.marketPriceMetadata = nil
        card.printingQuotes = nil
        return card
    }
}

enum ScannerRecognitionSource: String { case visual, text, hosted }

struct ScanResult: Identifiable {
    let id: UUID
    var candidates: [CardCandidate]
    var accepted: Bool
    var same: Bool
    var visible: Bool = true
    var capturedImageData: Data? = nil
    var priceTagImageData: Data? = nil
    // Text search suggestions are reviewed explicitly, never visual matches.
    var source: ScannerRecognitionSource = .visual
    // A weak pair can be reviewed only in response to the user's Compare tap.
    var requestedComparison = false
    // A binder photo delivers its recognized pockets together, in reading order.
    var binderIndex: Int? = nil
    var binderCount: Int? = nil
    var binderRemainder: [ScanResult] = []
    // Hybrid review also retains candidates supplied only by the local scanner.
    var hostedProductIDs: Set<String> = []
    var hostedBinderPageImage = false
    var heldLocalProductID: String? = nil
    var binderOutline: BinderOutline?
    var binderPreview: Data?
    var pageScanDate: Date?
    var binderPosition: BinderPosition?
    var variantFlagged = false

    var needsVariantReview: Bool {
        guard source != .text, let lead = candidates.first else { return false }
        return variantFlagged || (lead.confidence > 0 && candidates.dropFirst().contains {
            $0.identity.productID != lead.identity.productID && $0.confidence == lead.confidence
        })
    }
}

/// Tracks recognition episodes, independently of inventory identity and quantity.
struct RecognitionGate {
    private(set) var episode = UUID()
    private var sourceID: UUID?
    private var consumed = false
    var hasAdded: Bool { consumed }
    mutating func receive(_ result: ScanResult) {
        guard result.visible else { return }
        if result.id != sourceID {
            episode = UUID()
            consumed = false
        }
        sourceID = result.id
    }
    mutating func markAdded() { consumed = true }
    mutating func consumeAutomatic(_ result: ScanResult) -> Bool {
        guard !consumed, result.binderIndex == nil, result.source == .visual, !result.requestedComparison, result.visible, !result.same, result.accepted,
              let first = result.candidates.first, first.confidence >= 90, first.requiresPrintingSelection != true else { return false }
        consumed = true
        return true
    }
}

struct ExportRow {
    var card: CardCandidate
    var quantity: Int
}

enum CSVExportService {
    static func escape(_ text: String) -> String {
        // Spreadsheet formula protection, followed by RFC 4180 quoting.
        let risky = ["=", "+", "-", "@", "\t", "\r", "\n"].contains { text.hasPrefix($0) }
        let safe = risky ? "'" + text : text
        return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
    static func number(_ value: Decimal?) -> String {
        value.map { NSDecimalNumber(decimal: $0).stringValue } ?? ""
    }
    static func render(_ rows: [ExportRow]) -> String {
        let header = "Game,Name,Set,Number,Product ID,SKU ID,Printing,Language,Condition,Quantity,Market Price,Total Value"
        return ([header] + rows.map { row in
            let c = row.card
            return [c.identity.game, c.name, c.set, c.number, c.identity.productID,
                    c.identity.skuID ?? "", c.identity.printing, c.identity.language,
                    c.identity.condition, String(row.quantity), number(c.marketPrice),
                    number(c.marketPrice.map { $0 * Decimal(row.quantity) })]
                .map(escape).joined(separator: ",")
        }).joined(separator: "\r\n") + "\r\n"
    }
}

extension Decimal {
    var money: String { NSDecimalNumber(decimal: self).doubleValue.formatted(.currency(code: "USD")) }
}
