import Foundation
import Observation

/// Filtering is presentation only; saved lots, quantities and game identities
/// remain intact, including games outside the recognition-pack registry.
enum InventoryGameFilter {
    static func canonicalGame(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "Unknown Game" }
        if let category = TCGGameRegistry.categoryID(for: value),
           let name = TCGGameRegistry.name(for: category) { return name }
        return value
    }

    static func matches(_ item: ShowInventoryItem, game: String) -> Bool {
        guard !game.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        return normalized(canonicalGame(item.card.identity.game)) == normalized(canonicalGame(game))
    }

    static func filtered(_ inventory: [ShowInventoryItem], game: String) -> [ShowInventoryItem] {
        inventory.filter { matches($0, game: game) }
    }

    static func games(in inventory: [ShowInventoryItem], including selectedGame: String = "") -> [String] {
        var games: [String: String] = [:]
        for item in inventory where item.quantity > 0 {
            let game = canonicalGame(item.card.identity.game)
            let key = normalized(game)
            if games[key] == nil { games[key] = game }
        }
        if !selectedGame.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let selected = canonicalGame(selectedGame)
            // Preserve the exact saved picker value when a custom name differs
            // only in case or accents from the spelling in available stock.
            games[normalized(selected)] = selected
        }
        return games.values.sorted { left, right in
            let order = left.localizedStandardCompare(right)
            return order == .orderedSame ? left < right : order == .orderedAscending
        }
    }

    static func title(for selectedGame: String) -> String {
        selectedGame.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "All Games" : canonicalGame(selectedGame)
    }

    private static func normalized(_ game: String) -> String {
        game.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}

/// Show Inventory and Price Tags share only this display preference. Saving a
/// filter never modifies inventory or any scanner, pricing or printer setting.
@MainActor @Observable final class InventoryGamePreferences {
    static let shared: InventoryGamePreferences = {
        let arguments = ProcessInfo.processInfo.arguments
        let prefix = "--show-transactions-fixture-id="
        let token = arguments.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        let fixture = arguments.contains("--show-transactions-ui-fixture")
            ? token.flatMap { UUID(uuidString: $0)?.uuidString } : nil
        return InventoryGamePreferences(key: "inventoryGameFilter" + (fixture.map { ".fixture." + $0 } ?? ""))
    }()

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String
    private var selection: String

    var selectedGame: String {
        get { selection }
        set {
            let next = Self.selection(newValue)
            guard next != selection || defaults.string(forKey: key) != next else { return }
            selection = next
            defaults.set(next, forKey: key)
        }
    }

    init(defaults: UserDefaults = .standard, key: String = "inventoryGameFilter") {
        self.defaults = defaults
        self.key = key
        selection = Self.selection(defaults.string(forKey: key) ?? "")
    }

    private static func selection(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : InventoryGameFilter.canonicalGame(raw)
    }
}

/// Lots stay independent for costs, stickers and receipts. Only a confirmed
/// SKU and a matching catalog variant can share a display row.
struct ShowInventoryGroup: Identifiable {
    enum ID: Hashable {
        case lot(UUID)
        case sku(String, LeftoverStockReconciliation.Identity)

        init(_ item: ShowInventoryItem) {
            let card = item.recountCard, identity = card.identity
            guard card.requiresPrintingSelection != true, let sku = ShowInventoryCSVExport.storedSKU(for: card),
                  [identity.game, identity.productID, identity.printing, identity.condition, identity.language]
                    .allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                self = .lot(item.id)
                return
            }
            self = .sku(sku, .init(identity, purpose: .workingInventory))
        }
    }

    let id: ID
    let lots: [ShowInventoryItem]
    let representative: ShowInventoryItem
    let quantity: Int
    let oldest: Date
    let newest: Date
    let hasConflictingSKU: Bool

    var sku: String? {
        if case .sku(let value, _) = id { return value }
        return nil
    }

    var skuLabel: String? {
        guard let sku else { return nil }
        let card = representative.recountCard
        return hasConflictingSKU ? "SKU \(sku) · \(card.identity.game) · Product \(card.identity.productID)" : "SKU \(sku)"
    }

    var accessibilityID: String {
        (sku.map { $0 + "." } ?? "") + (lots.first?.id ?? representative.id).uuidString
    }

    fileprivate init?(id: ID, items: [ShowInventoryItem], hasConflictingSKU: Bool) {
        let ordered = items.sorted {
            $0.acquiredAt == $1.acquiredAt ? $0.id.uuidString < $1.id.uuidString : $0.acquiredAt < $1.acquiredAt
        }
        guard let first = ordered.first, let last = ordered.last else { return nil }
        self.id = id
        self.hasConflictingSKU = hasConflictingSKU
        lots = ordered
        representative = ordered.last(where: { $0.card.marketPrice != nil }) ?? last
        quantity = ordered.reduce(0) { $0 + $1.quantity }
        oldest = first.acquiredAt
        newest = last.acquiredAt
    }

    fileprivate func matches(_ query: String) -> Bool {
        if query.isEmpty { return true }
        if let sku, ("SKU " + sku).localizedCaseInsensitiveContains(query) { return true }
        return lots.contains {
            let card = $0.card
            return [card.name, card.set, card.number, card.identity.productID, card.identity.printing, card.identity.condition, card.identity.language]
                .joined(separator: " ").localizedCaseInsensitiveContains(query)
        }
    }
}

/// Display order only. Sorting never changes acquisition lots or receipt order.
enum ShowInventorySort: String, CaseIterable, Identifiable, Sendable {
    case nameAscending, nameDescending, marketDescending, marketAscending
    case quantityDescending, newestFirst, oldestFirst, setAndNumber

    var id: Self { self }

    init(preference: String) { self = Self(rawValue: preference) ?? .nameAscending }

    var title: String {
        switch self {
        case .nameAscending: return "Name: A–Z"
        case .nameDescending: return "Name: Z–A"
        case .marketDescending: return "Market: High to Low"
        case .marketAscending: return "Market: Low to High"
        case .quantityDescending: return "Quantity: Most First"
        case .newestFirst: return "Newest Added"
        case .oldestFirst: return "Oldest Added"
        case .setAndNumber: return "Set & Card Number"
        }
    }

    func sorted(_ items: [ShowInventoryItem]) -> [ShowInventoryItem] {
        items.sorted { precedes($0, $1, quantities: ($0.quantity, $1.quantity), dates: ($0.acquiredAt, $1.acquiredAt)) }
    }

    func groups(_ items: [ShowInventoryItem], search: String = "") -> [ShowInventoryGroup] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let byVariant = Dictionary(grouping: items.filter { $0.quantity > 0 }, by: ShowInventoryGroup.ID.init)
        var variantCounts: [String: Int] = [:]
        for case .sku(let sku, _) in byVariant.keys { variantCounts[sku, default: 0] += 1 }
        return byVariant.compactMap { id, rows -> ShowInventoryGroup? in
            let conflict: Bool
            if case .sku(let sku, _) = id { conflict = variantCounts[sku, default: 0] > 1 } else { conflict = false }
            guard let group = ShowInventoryGroup(id: id, items: rows, hasConflictingSKU: conflict), group.matches(query) else { return nil }
            return group
        }.sorted { left, right in
            let dates = self == .newestFirst ? (left.newest, right.newest) : (left.oldest, right.oldest)
            return precedes(left.representative, right.representative,
                            quantities: (left.quantity, right.quantity), dates: dates)
        }
    }

    private func precedes(_ left: ShowInventoryItem, _ right: ShowInventoryItem,
                          quantities: (Int, Int), dates: (Date, Date)) -> Bool {
        let order: ComparisonResult
        switch self {
        case .nameAscending: order = Self.text(left.card.name, right.card.name)
        case .nameDescending: order = Self.text(right.card.name, left.card.name)
        case .marketAscending, .marketDescending:
            switch (left.card.marketPrice, right.card.marketPrice) {
            case (nil, nil): order = .orderedSame
            case (nil, _): order = .orderedDescending
            case (_, nil): order = .orderedAscending
            case let (price?, other?):
                order = self == .marketAscending ? Self.compare(price, other) : Self.compare(other, price)
            }
        case .quantityDescending: order = Self.compare(quantities.1, quantities.0)
        case .newestFirst: order = Self.compare(dates.1, dates.0)
        case .oldestFirst: order = Self.compare(dates.0, dates.1)
        case .setAndNumber:
            let set = Self.text(left.card.set, right.card.set)
            order = set == .orderedSame ? Self.text(left.card.number, right.card.number) : set
        }
        if order != .orderedSame { return order == .orderedAscending }
        for (first, second) in [(left.card.name, right.card.name), (left.card.set, right.card.set),
                                (left.card.number, right.card.number)] {
            let tie = Self.text(first, second)
            if tie != .orderedSame { return tie == .orderedAscending }
        }
        if left.acquiredAt != right.acquiredAt { return left.acquiredAt < right.acquiredAt }
        return left.id.uuidString < right.id.uuidString
    }

    private static func text(_ left: String, _ right: String) -> ComparisonResult {
        left.localizedStandardCompare(right)
    }

    private static func compare<T: Comparable>(_ left: T, _ right: T) -> ComparisonResult {
        left == right ? .orderedSame : (left < right ? .orderedAscending : .orderedDescending)
    }
}
