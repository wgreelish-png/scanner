import Foundation

/// An inventory row can only be picked from the physical location captured at planning time.
struct ShowPickListRowID: Codable, Hashable, Sendable {
    let locationID: Int
    let inventoryID: Int
}

struct ShowPickListStockRow: Codable, Equatable, Identifiable, Sendable {
    let location: CardShowInventoryLocation
    let inventoryID: Int
    let card: CardCandidate
    let quantity: Int

    var id: ShowPickListRowID { .init(locationID: location.id, inventoryID: inventoryID) }

    init(location: CardShowInventoryLocation, row: CardShowInventoryRow) {
        self.location = location
        inventoryID = row.inventoryID
        card = row.card
        quantity = row.quantity
    }
}

struct ShowPickListTarget: Codable, Equatable, Identifiable, Sendable {
    let stock: ShowPickListStockRow
    let plannedQuantity: Int
    fileprivate(set) var pickedQuantity: Int

    var id: ShowPickListRowID { stock.id }
    var remainingQuantity: Int { plannedQuantity - pickedQuantity }

    init(stock: ShowPickListStockRow, plannedQuantity: Int? = nil, pickedQuantity: Int = 0) {
        self.stock = stock
        self.plannedQuantity = plannedQuantity ?? stock.quantity
        self.pickedQuantity = pickedQuantity
    }
}

/// The reviewed stock is shared across updates. Editing progress copies one
/// small count chunk when a previous version of the list is still displayed.
struct ShowPickListTargets: RandomAccessCollection, Equatable, Sendable {
    private static let chunkSize = 256
    private let reviewed: [ShowPickListTarget]
    private let positions: [ShowPickListRowID: Int]
    private var picked: [[Int]]
    let plannedQuantity: Int

    var startIndex: Int { reviewed.startIndex }
    var endIndex: Int { reviewed.endIndex }

    func index(after index: Int) -> Int { index + 1 }
    func index(before index: Int) -> Int { index - 1 }
    func index(_ index: Int, offsetBy distance: Int) -> Int { index + distance }
    func distance(from start: Int, to end: Int) -> Int { end - start }

    subscript(index: Int) -> ShowPickListTarget {
        var target = reviewed[index]
        target.pickedQuantity = picked[index / Self.chunkSize][index % Self.chunkSize]
        return target
    }

    fileprivate init(validating targets: [ShowPickListTarget]) throws {
        guard !targets.isEmpty else { throw ShowPickListFailure.emptyList }
        var byID: [ShowPickListRowID: Int] = [:]
        byID.reserveCapacity(targets.count)
        var locationNames: [Int: String] = [:]
        var quantity = 0
        for (index, target) in targets.enumerated() {
            let row = target.stock
            guard row.location.id > 0, CardShowInventoryDecoder.isValidLocationName(row.location.name),
                  row.inventoryID > 0, (1...1_000_000).contains(row.quantity),
                  (locationNames[row.location.id] ?? row.location.name) == row.location.name,
                  target.plannedQuantity > 0, target.plannedQuantity <= row.quantity,
                  ShowTransactionMath.validCard(row.card) else { throw ShowPickListFailure.invalidTarget }
            guard (0...target.plannedQuantity).contains(target.pickedQuantity) else { throw ShowPickListFailure.invalidPickedQuantity }
            guard byID.updateValue(index, forKey: row.id) == nil else { throw ShowPickListFailure.duplicateTarget }
            locationNames[row.location.id] = row.location.name
            let next = quantity.addingReportingOverflow(target.plannedQuantity)
            guard !next.overflow else { throw ShowPickListFailure.quantityOverflow }
            quantity = next.partialValue
        }
        reviewed = targets
        positions = byID
        picked = Self.chunks(in: targets, count: \.pickedQuantity)
        plannedQuantity = quantity
    }

    fileprivate func target(for id: ShowPickListRowID) -> ShowPickListTarget? {
        positions[id].map { self[$0] }
    }

    fileprivate mutating func setPickedQuantity(_ quantity: Int, for id: ShowPickListRowID) throws {
        guard let index = positions[id] else { throw ShowPickListFailure.unavailableTarget }
        guard (0...reviewed[index].plannedQuantity).contains(quantity) else { throw ShowPickListFailure.invalidPickedQuantity }
        picked[index / Self.chunkSize][index % Self.chunkSize] = quantity
    }

    fileprivate mutating func restorePickedQuantities(_ counts: [ShowPickListRowID: Int]) throws {
        for (id, quantity) in counts {
            guard let index = positions[id] else { throw ShowPickListFailure.unavailableTarget }
            guard (0...reviewed[index].plannedQuantity).contains(quantity) else { throw ShowPickListFailure.invalidPickedQuantity }
        }
        picked = Self.chunks(in: reviewed) { counts[$0.id, default: 0] }
    }

    private static func chunks(in targets: [ShowPickListTarget], count: (ShowPickListTarget) -> Int) -> [[Int]] {
        stride(from: 0, to: targets.count, by: chunkSize).map { start in
            targets[start..<Swift.min(start + chunkSize, targets.count)].map(count)
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.elementsEqual(rhs) }
}

enum ShowPickListFailure: LocalizedError, Equatable, Sendable {
    case invalidName, emptyList, invalidTarget, duplicateTarget, unavailableTarget, invalidPickedQuantity, invalidDate, quantityOverflow
    case invalidMinimumPrice, invalidMaximumPrice, reversedPriceRange, conflictingGameAndSet

    var errorDescription: String? {
        switch self {
        case .invalidName: "Enter a pick list name with up to 200 characters."
        case .emptyList: "Choose at least one copy for this pick list."
        case .invalidTarget: "A card’s saved location, details, or planned quantity is invalid. Review the pick list and try again."
        case .duplicateTarget: "The pick list includes the same inventory row more than once."
        case .unavailableTarget: "This card is no longer on the pick list."
        case .invalidPickedQuantity: "Enter a picked quantity between zero and the number of planned copies."
        case .invalidDate: "The pick list’s creation date is invalid."
        case .quantityOverflow: "There are too many copies to total in one pick list."
        case .invalidMinimumPrice: "Enter a valid minimum market price in USD with up to two decimal places."
        case .invalidMaximumPrice: "Enter a valid maximum market price in USD with up to two decimal places."
        case .reversedPriceRange: "The maximum price must be at least the minimum price."
        case .conflictingGameAndSet: "Choose a set from the selected game."
        }
    }
}

struct ShowPickList: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let createdAt: Date
    let name: String
    private(set) var targets: ShowPickListTargets

    var plannedQuantity: Int { targets.plannedQuantity }

    init(id: UUID = UUID(), name: String, createdAt: Date = .now, targets: [ShowPickListTarget]) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 200,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw ShowPickListFailure.invalidName }
        guard createdAt.timeIntervalSince1970.isFinite else { throw ShowPickListFailure.invalidDate }
        self.id = id
        self.createdAt = createdAt
        self.name = name
        self.targets = try ShowPickListTargets(validating: targets)
    }

    private enum CodingKeys: String, CodingKey { case id, createdAt, name, targets }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: values.decode(UUID.self, forKey: .id), name: values.decode(String.self, forKey: .name),
                      createdAt: values.decode(Date.self, forKey: .createdAt),
                      targets: values.decode([ShowPickListTarget].self, forKey: .targets))
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(createdAt, forKey: .createdAt)
        try values.encode(name, forKey: .name)
        var rows = values.nestedUnkeyedContainer(forKey: .targets)
        for target in targets { try rows.encode(target) }
    }

    func target(for id: ShowPickListRowID) -> ShowPickListTarget? {
        targets.target(for: id)
    }

    mutating func setPickedQuantity(_ quantity: Int, for id: ShowPickListRowID) throws {
        try targets.setPickedQuantity(quantity, for: id)
    }

    mutating func restorePickedQuantities(_ counts: [ShowPickListRowID: Int]) throws {
        try targets.restorePickedQuantities(counts)
    }
}

/// Set labels may repeat in different games. Keep the game as part of the selection identity.
struct ShowPickListSet: Hashable, Identifiable, Sendable {
    let game: String
    let name: String
    fileprivate let gameKey: String
    var id: Self { self }

    init(game: String, name: String) {
        let game = InventoryGameFilter.canonicalGame(game)
        self.game = game
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        gameKey = Self.key(game)
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.gameKey == rhs.gameKey && lhs.name == rhs.name }

    func hash(into hasher: inout Hasher) {
        hasher.combine(gameKey)
        hasher.combine(name)
    }

    func belongs(to game: String) -> Bool {
        gameKey == Self.key(InventoryGameFilter.canonicalGame(game))
    }

    fileprivate static func key(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}

struct ShowPickListFilters: Sendable {
    private let set: ShowPickListSet?
    private let minimumPrice: Decimal?
    private let maximumPrice: Decimal?
    private let gameKey: String?

    init(game: String? = nil, set: ShowPickListSet? = nil,
         minimumPrice: String = "", maximumPrice: String = "") throws {
        self.set = set
        let selectedGame = game.flatMap { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : InventoryGameFilter.canonicalGame(trimmed)
        }
        gameKey = selectedGame.map(ShowPickListSet.key)
        self.minimumPrice = try Self.price(minimumPrice, error: .invalidMinimumPrice)
        self.maximumPrice = try Self.price(maximumPrice, error: .invalidMaximumPrice)
        if let low = self.minimumPrice, let high = self.maximumPrice, low > high { throw ShowPickListFailure.reversedPriceRange }
        if let gameKey, let set, gameKey != set.gameKey { throw ShowPickListFailure.conflictingGameAndSet }
    }

    private static func price(_ text: String, error: ShowPickListFailure) throws -> Decimal? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard let cents = ShowBudgetMoney.parse(text) else { throw error }
        return ShowBudgetMoney.decimal(cents)
    }

    fileprivate func includes(_ row: CardShowInventoryRow) -> Bool {
        guard row.quantity > 0 else { return false }
        if minimumPrice != nil || maximumPrice != nil {
            guard let price = row.card.marketPrice, !price.isNaN, price >= 0 else { return false }
            if let minimumPrice, price < minimumPrice { return false }
            if let maximumPrice, price > maximumPrice { return false }
        }
        if let selectedGame = set?.gameKey ?? gameKey,
           selectedGame != ShowPickListSet.key(InventoryGameFilter.canonicalGame(row.card.identity.game)) { return false }
        if let set, set.name != row.card.set.trimmingCharacters(in: .whitespacesAndNewlines) { return false }
        return true
    }
}

/// Holds only location metadata and the stock arrays. Mapping to persisted
/// row snapshots is deferred until a caller requests matches.
struct ShowPickListCatalog: Sendable {
    private struct Inventory: Sendable {
        let location: CardShowInventoryLocation
        let fetchedAt: Date
        let rows: [CardShowInventoryRow]
    }

    private let inventories: [Inventory]

    init(snapshots: [CardShowInventorySnapshot] = []) {
        var latest: [Int: Inventory] = [:]
        for snapshot in snapshots {
            let id = snapshot.location.id
            if let existing = latest[id], existing.fetchedAt > snapshot.fetchedAt { continue }
            latest[id] = .init(location: snapshot.location, fetchedAt: snapshot.fetchedAt, rows: snapshot.rows)
        }
        inventories = latest.values.sorted {
            if $0.location.name == $1.location.name { return $0.location.id < $1.location.id }
            return Self.nameOrder($0.location.name, $1.location.name)
        }
    }

    var locations: [CardShowInventoryLocation] { inventories.map(\.location) }

    func games() -> [String] {
        var options: [String: String] = [:]
        for inventory in inventories {
            for row in inventory.rows where row.quantity > 0 {
                let game = InventoryGameFilter.canonicalGame(row.card.identity.game)
                let key = ShowPickListSet.key(game)
                if options[key] == nil { options[key] = game }
            }
        }
        return options.values.sorted(by: Self.nameOrder)
    }

    func sets() -> [ShowPickListSet] {
        var options: Set<ShowPickListSet> = []
        for inventory in inventories {
            for row in inventory.rows where row.quantity > 0 && !row.card.set.isEmpty {
                options.insert(ShowPickListSet(game: row.card.identity.game, name: row.card.set))
            }
        }
        return options.sorted {
            if $0.name == $1.name { return Self.nameOrder($0.game, $1.game) }
            return Self.nameOrder($0.name, $1.name)
        }
    }

    func rows(matching filters: ShowPickListFilters, isCancelled: () -> Bool = { false }) -> [ShowPickListStockRow] {
        var matches: [ShowPickListStockRow] = []
        for inventory in inventories {
            guard !isCancelled() else { return [] }
            for (index, row) in inventory.rows.enumerated() {
                if index.isMultiple(of: 256), isCancelled() { return [] }
                guard filters.includes(row) else { continue }
                matches.append(.init(location: inventory.location, row: row))
            }
        }
        return matches
    }

    private static func nameOrder(_ left: String, _ right: String) -> Bool {
        let order = left.localizedStandardCompare(right)
        return order == .orderedSame ? left < right : order == .orderedAscending
    }
}
