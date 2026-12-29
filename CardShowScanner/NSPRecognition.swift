import CoreFoundation
import Foundation

struct NSPDetection: Identifiable, Sendable {
    let id = UUID()
    let accepted: Bool
    let confidence: Double?
    let matches: [NSPMatch]
    var outline: BinderOutline? = nil

    // Compare the provider's actual scores for distinct products. The reported
    // distance gap does not always correspond to the first two ranked products.
    var hasConfidenceTie: Bool {
        guard let lead = matches.first?.confidence else { return false }
        return matches.dropFirst().contains { $0.confidence == lead }
    }

    var needsVariantReview: Bool {
        hasConfidenceTie || matches.first?.hasAmbiguousPrinting != false
    }
}

struct NSPMatch: Identifiable, Sendable {
    let productID: Int
    let name: String
    let set: String
    let groupID: Int?
    let number: String?
    let distance: Double?
    let printing: String?
    let printingState: String?
    let printings: [String]
    let confidence: Double?
    fileprivate let sourcePackKey: String

    var id: Int { productID }

    var hasAmbiguousPrinting: Bool {
        guard printing != nil else { return true }
        guard let state = printingState?.lowercased() else { return printings.count > 1 }
        return state != "single" && state != "detected"
    }

    func candidate(game: String, pack: NSPPack) -> CardCandidate? {
        guard let printing else { return nil }
        return candidate(game: game, pack: pack, printing: printing, number: "")
    }

    // Unresolved ranked products stay visible for review. A blank finish must
    // be resolved explicitly before the ordinary SKU and price lookup.
    func reviewSuggestion(game: String, pack: NSPPack) -> CardCandidate? {
        candidate(game: game, pack: pack, printing: printing ?? "", number: number ?? "")
    }

    private func candidate(game: String, pack: NSPPack, printing: String, number: String) -> CardCandidate? {
        guard pack.key == sourcePackKey, pack.localGame != nil,
              TCGGameRegistry.scannerKey(for: game) == pack.key else { return nil }
        return CardCandidate(
            identity: CardIdentity(game: game, productID: "p:\(productID)", skuID: nil, printing: printing,
                                   language: TCGGameRegistry.defaultLanguage(for: game)),
            name: name, set: set, number: number, marketPrice: nil, imageURL: nil,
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
                                confidence: score(card["confidence"]), matches: matches,
                                outline: BinderOutline.parse(points: card["quad"], width: envelope["w"], height: envelope["h"]))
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

        let finishes = finishOptions([fields, best], pack: pack, productID: productID, groupID: group.id)
        let distance = number(fields["d"]) ?? number(best["d"])
        return NSPMatch(productID: productID, name: name, set: set, groupID: group.id,
                        number: text(fields["number"]) ?? text(best["number"]),
                        distance: distance.flatMap { $0 >= 0 ? $0 : nil },
                        printing: finishes.primary, printingState: finishes.state, printings: finishes.options,
                        confidence: score(fields["confidence"]) ?? score(best["confidence"]), sourcePackKey: pack.key)
    }

    // Read labels only. Never convert a price key or an option into a detected
    // finish, and never use provider prices or SKU IDs for inventory.
    private static func finishOptions(_ sources: [Fields], pack: NSPPack, productID: Int, groupID: Int?)
        -> (primary: String?, state: String?, options: [String]) {
        func belongsToProduct(_ row: Fields) -> Bool {
            guard matchesPack(row, pack) else { return false }
            if let id = row["product_id"], !(id is NSNull), identifier(id) != productID { return false }
            if let id = row["group_id"], !(id is NSNull) {
                guard let value = identifier(id), groupID == nil || value == groupID else { return false }
            }
            return true
        }
        var labels: [String] = []
        var seen: Set<String> = []
        func append(_ raw: Any?) {
            guard labels.count < maximumPrintings, let label = text(raw),
                  seen.insert(label.lowercased()).inserted else { return }
            labels.append(label)
        }
        let finishes = sources.compactMap { $0["printing"] as? Fields }.filter(belongsToProduct)
        for finish in finishes { append(finish["label"]) }
        let conflict = labels.count > 1
        let primary = conflict ? nil : labels.first
        let states = finishes.compactMap { text($0["state"]) } + sources.compactMap { text($0["printing_state"]) }
        let ambiguous = conflict || states.contains { $0.lowercased() == "ambiguous" }
        for finish in finishes {
            guard let options = finish["options"] as? [Any] else { continue }
            for value in options.prefix(maximumPrintings) {
                if let option = value as? Fields {
                    if belongsToProduct(option) { append(option["label"]) }
                } else {
                    append(value)
                }
            }
        }
        for source in sources {
            guard let prices = source["printing_prices"] as? Fields else { continue }
            for label in prices.keys.sorted() where labels.count < maximumPrintings {
                guard let price = prices[label] as? Fields, belongsToProduct(price) else { continue }
                append(label)
            }
        }
        return (primary, ambiguous ? "ambiguous" : states.first, labels)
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
