import CoreFoundation
import Foundation

struct NSPDetection: Identifiable, Sendable {
    let id = UUID()
    let accepted: Bool
    let confidence: Double?
    let matches: [NSPMatch]
}

struct NSPMatch: Identifiable, Sendable {
    let productID: Int
    let name: String
    let set: String
    let groupID: Int?
    let printing: String?
    let printingState: String?
    let printings: [String]
    let confidence: Double?
    fileprivate let sourcePackKey: String

    var id: Int { productID }

    func candidate(game: String, pack: NSPPack) -> CardCandidate? {
        guard let printing, pack.key == sourcePackKey, pack.localGame != nil,
              TCGGameRegistry.scannerKey(for: game) == pack.key else { return nil }
        // A hosted finish is a suggestion. Require manual printing confirmation
        // and leave SKU and pricing to the ordinary native catalog pipeline.
        return CardCandidate(
            identity: CardIdentity(game: game, productID: "p:\(productID)", skuID: nil, printing: printing,
                                   language: TCGGameRegistry.defaultLanguage(for: game)),
            name: name, set: set, number: "", marketPrice: nil, imageURL: nil,
            confidence: confidence ?? 0, printings: printings, requiresPrintingSelection: true
        )
    }
}

enum NSPRecognitionFailure: LocalizedError, Equatable {
    case invalidLimit, invalidResponse, unexpectedGame

    var errorDescription: String? {
        switch self {
        case .invalidLimit: "Choose between 1 and 20 cards for hosted recognition."
        case .invalidResponse: "Hosted NSP returned an unreadable scan response."
        case .unexpectedGame: "Hosted NSP returned a response for a different game."
        }
    }
}

enum NSPRecognition {
    private typealias Fields = [String: Any]
    private static let maximumResponseBytes = 2 * 1024 * 1024
    private static let maximumMatches = 5
    private static let maximumAlternativeEntries = 20
    private static let maximumPrintings = 30

    static func decode(_ data: Data, pack: NSPPack, maxCards: Int) throws -> [NSPDetection] {
        guard (1...20).contains(maxCards) else { throw NSPRecognitionFailure.invalidLimit }
        guard !data.isEmpty, data.count <= maximumResponseBytes,
              let envelope = (try? JSONSerialization.jsonObject(with: data)) as? Fields,
              boolean(envelope["ok"]) == true, let game = envelope["game"] as? String,
              let cards = envelope["cards"] as? [Any] else { throw NSPRecognitionFailure.invalidResponse }
        guard game == pack.key, matchesPack(envelope, pack) else { throw NSPRecognitionFailure.unexpectedGame }

        // Use a local ID per physical detection. The same product can occupy more than one pocket.
        return cards.prefix(maxCards).compactMap { raw in
            guard let card = raw as? Fields, let lead = match(card, pack) else { return nil }
            var matches = [lead]
            var seen: Set<Int> = [lead.productID]
            // The public sample elides top entries. Only use entries that carry
            // the same product and display fields as the documented lead.
            if let top = card["top"] as? [Any] {
                for raw in top.prefix(maximumAlternativeEntries) {
                    if matches.count == maximumMatches { break }
                    guard let fields = raw as? Fields, let alternative = match(fields, pack),
                          seen.insert(alternative.productID).inserted else { continue }
                    matches.append(alternative)
                }
            }
            return NSPDetection(accepted: boolean(card["accepted"]) == true,
                                confidence: score(card["confidence"]), matches: matches)
        }
    }

    private static func match(_ fields: Fields, _ pack: NSPPack) -> NSPMatch? {
        let best = fields["best"] as? Fields ?? [:]
        let product = agreedID("product_id", fields, best)
        let group = agreedID("group_id", fields, best)
        guard matchesPack(fields, pack), matchesPack(best, pack), product.agrees, group.agrees,
              let productID = product.id,
              let name = text(fields["name"]) ?? text(best["name"]),
              let set = text(fields["set"]) ?? text(best["set"]) else { return nil }

        let finish = (fields["printing"] as? Fields) ?? (best["printing"] as? Fields) ?? [:]
        let primary = text(finish["label"])
        var printings = primary.map { [$0] } ?? []
        var seen = Set(printings)
        for source in [best, fields] {
            guard let prices = source["printing_prices"] as? Fields else { continue }
            for key in prices.keys.sorted() where printings.count < maximumPrintings {
                guard prices[key] is Fields, let label = text(key), seen.insert(label).inserted else { continue }
                printings.append(label)
            }
        }
        return NSPMatch(productID: productID, name: name, set: set, groupID: group.id,
                        printing: primary, printingState: text(finish["state"]), printings: printings,
                        confidence: score(fields["confidence"]) ?? score(best["confidence"]), sourcePackKey: pack.key)
    }

    private static func matchesPack(_ fields: Fields, _ pack: NSPPack) -> Bool {
        if let game = fields["game"], !(game is NSNull), (game as? String) != pack.key { return false }
        if let category = fields["category_id"], !(category is NSNull) {
            guard let id = identifier(category), id == pack.categoryID else { return false }
        }
        return true
    }

    private static func agreedID(_ key: String, _ fields: Fields, _ best: Fields) -> (agrees: Bool, id: Int?) {
        var expected: Int?
        for raw in [fields[key], best[key]].compactMap({ $0 }) where !(raw is NSNull) {
            guard let value = identifier(raw), expected == nil || expected == value else { return (false, nil) }
            expected = value
        }
        return (true, expected)
    }

    private static func text(_ raw: Any?) -> String? {
        guard let raw = raw as? String, raw.utf8.count <= 1_024 else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return value
    }

    private static func identifier(_ raw: Any?) -> Int? {
        guard let value = number(raw), value >= 1, value <= 999_999_999_999,
              value.rounded(.towardZero) == value else { return nil }
        return Int(value)
    }

    private static func score(_ raw: Any?) -> Double? {
        guard let value = number(raw), (0...100).contains(value) else { return nil }
        return value
    }

    private static func number(_ raw: Any?) -> Double? {
        guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite else { return nil }
        return value.doubleValue
    }

    private static func boolean(_ raw: Any?) -> Bool? {
        guard let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }
}
