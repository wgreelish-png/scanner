import Foundation

extension ShowInventorySelectionKey {
    var transactionOrderKey: String { lotID.uuidString + "/" + location.rawValue }
}

struct ShowSaleAllocation: Equatable, Identifiable, Sendable {
    let inventoryID: UUID
    let quantity: Int
    let receivedCents: Int64
    var inventoryLocation: ShowInventoryLocation? = nil
    var id: ShowInventorySelectionKey { .init(lotID: inventoryID, location: inventoryLocation ?? .legacyDefault) }
}

/// Derived from immutable card references and the actual receipt total. Default
/// tags round each copy to a dollar; negotiated totals use one market percentage.
enum ShowSaleMath {
    static func suggestedTotal(_ lines: [ShowTransactionCardLine]) -> Int64? {
        guard !lines.isEmpty else { return nil }
        var total: Int64 = 0
        for line in lines {
            guard line.quantity > 0, let price = line.card.marketPrice, !price.isNaN, price >= 0 else { return nil }
            var raw = price, rounded = Decimal.zero
            NSDecimalRound(&rounded, &raw, 0, .plain)
            let value = rounded * Decimal(line.quantity) * 100
            guard !value.isNaN, value <= Decimal(ShowBudgetMoney.maximumCents) else { return nil }
            let cents = NSDecimalNumber(decimal: value).int64Value
            let sum = total.addingReportingOverflow(cents)
            guard ShowBudgetMoney.isValid(cents), !sum.overflow, ShowBudgetMoney.isValid(sum.partialValue) else { return nil }
            total = sum.partialValue
        }
        return total
    }

    static func marketTotal(_ lines: [ShowTransactionCardLine]) -> Decimal? {
        marketTotal(lines, card: \.card, quantity: \.quantity)
    }

    static func incomingMarketTotal(_ cards: [ShowIncomingCard]) -> Decimal? {
        marketTotal(cards, card: \.card, quantity: \.quantity)
    }

    /// A missing quote must never turn a partial market reference into the
    /// apparent price of all the cards being exchanged. A known zero is valid.
    private static func marketTotal<Row>(_ rows: [Row], card: KeyPath<Row, CardCandidate>,
                                         quantity: KeyPath<Row, Int>) -> Decimal? {
        guard !rows.isEmpty else { return nil }
        var total = Decimal.zero
        for row in rows {
            let copies = row[keyPath: quantity]
            guard copies > 0, let price = row[keyPath: card].marketPrice, !price.isNaN, price >= 0 else { return nil }
            total += price * Decimal(copies)
            guard !total.isNaN else { return nil }
        }
        return total
    }

    static func marketPercentage(_ lines: [ShowTransactionCardLine], receivedCents: Int64) -> Decimal? {
        guard ShowBudgetMoney.isValid(receivedCents), let market = marketTotal(lines), market > 0 else { return nil }
        let percentage = ShowBudgetMoney.decimal(receivedCents) / market * 100
        return percentage.isNaN ? nil : percentage
    }

    static func allocations(_ lines: [ShowTransactionCardLine], receivedCents: Int64) -> [ShowSaleAllocation]? {
        let keys = lines.map { $0.selectionKey().transactionOrderKey }
        guard ShowBudgetMoney.isValid(receivedCents), Set(keys).count == lines.count,
              let market = marketTotal(lines) else { return nil }
        if suggestedTotal(lines) == receivedCents {
            var result: [ShowSaleAllocation] = []
            for line in lines {
                guard let value = suggestedTotal([line]) else { return nil }
                result.append(ShowSaleAllocation(inventoryID: line.inventoryID, quantity: line.quantity,
                                                 receivedCents: value, inventoryLocation: line.inventoryLocation))
            }
            return result
        }
        guard market > 0 else { return nil }
        var cents: [Int64] = [], fractions: [Decimal] = []
        var allocated: Int64 = 0
        for line in lines {
            guard let price = line.card.marketPrice else { return nil }
            let exact = Decimal(receivedCents) * price * Decimal(line.quantity) / market
            guard !exact.isNaN, exact >= 0, exact <= Decimal(receivedCents) else { return nil }
            var raw = exact, floor = Decimal.zero
            NSDecimalRound(&floor, &raw, 0, .down)
            let value = NSDecimalNumber(decimal: floor).int64Value
            cents.append(value); fractions.append(exact - floor); allocated += value
        }
        let remainder = receivedCents - allocated
        guard remainder >= 0, remainder <= Int64(lines.count) else { return nil }
        let order = lines.indices.sorted {
            fractions[$0] == fractions[$1]
                ? keys[$0] < keys[$1]
                : fractions[$0] > fractions[$1]
        }
        for index in order.prefix(Int(remainder)) { cents[index] += 1 }
        return lines.indices.map { ShowSaleAllocation(inventoryID: lines[$0].inventoryID,
            quantity: lines[$0].quantity, receivedCents: cents[$0], inventoryLocation: lines[$0].inventoryLocation) }
    }
}

enum ShowTransactionKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case sale, trade, tradePayCustomer, tradeReceiveCash, purchase
    var id: String { rawValue }
    var title: String {
        switch self {
        case .sale: return "Sale"
        case .trade: return "Trade"
        case .tradePayCustomer: return "Trade + Pay Customer"
        case .tradeReceiveCash: return "Trade + Receive Cash"
        case .purchase: return "Purchase"
        }
    }
    var budgetKind: ShowBudgetEntryKind {
        switch self { case .sale: return .sale; case .purchase: return .purchase; default: return .trade }
    }
}

enum ShowTransactionFailure: LocalizedError, Equatable, Sendable {
    case invalidDraft, invalidInventory, insufficientStock, inventoryLocationConflict, transactionNotFound
    case incomingListAlreadyUsed, legacyListOutcomeExists, inventoryLinkedEntry, dependentStockUsed
    case invalidCost, costAllocationRequired, inventoryReconciled, inventoryRescanned, ownedListAlreadyAdded

    var errorDescription: String? {
        switch self {
        case .invalidDraft: return "Review the transaction type, card quantities, values, and cash direction before recording."
        case .invalidInventory: return "The saved show inventory could not be validated. Your saved data has been kept."
        case .insufficientStock: return "Some selected cards are no longer available in that quantity. Review your show inventory."
        case .inventoryLocationConflict: return "Show inventory was already started from another location. Continue using the original location."
        case .transactionNotFound: return "This transaction is no longer available. Reopen Transaction History and retry."
        case .incomingListAlreadyUsed: return "This incoming list already belongs to a recorded transaction. Review or undo it in Transaction History."
        case .legacyListOutcomeExists: return "This list already has a purchase, trade, or cash receipt. Review its existing outcome before recording another transaction."
        case .inventoryLinkedEntry: return "This cash entry also moved cards. Undo the complete transaction in Transaction History."
        case .dependentStockUsed: return "Cards acquired by this transaction were used in a later transaction. Undo those transactions first."
        case .invalidCost: return "Enter a valid total cost for the remaining copies. Sold receipts keep their recorded cost."
        case .costAllocationRequired: return "Review the incoming card costs. Entered costs must fit the actual total, and remaining cards need usable allocation weights."
        case .ownedListAlreadyAdded: return "This list has already been added as owned inventory. Use a new list for a purchase or trade so the same cards are not added twice."
        case .inventoryRescanned: return "This transaction predates a local inventory rescan. Its receipt is still available, but undo would change the new stock count."
        case .inventoryReconciled: return "A later website import changed this card’s stock. No inventory or cash was reversed. Review the current inventory and this transaction’s receipt."
        }
    }
}

struct ShowInventoryLocation: RawRepresentable, Codable, Hashable, CaseIterable, Identifiable, Sendable {
    let rawValue: String
    static let topLoaders = Self(stored: "topLoaders")
    static let binder = Self(stored: "binder")
    static let unassigned = Self(stored: "unassigned")
    /// Older books encode Toploaders as a missing allocation. Never reinterpret those copies.
    static let legacyDefault = Self.topLoaders
    static let allCases = [topLoaders, binder, unassigned]
    var id: Self { self }

    private init(stored: String) { rawValue = stored }
    init?(rawValue: String) {
        self.init(stored: rawValue)
        guard Self.allCases.contains(self) || websiteID != nil || localID != nil else { return nil }
    }
    static func local(_ id: UUID) -> Self { Self(stored: "local:" + id.uuidString) }
    var localID: UUID? {
        guard rawValue.hasPrefix("local:"), let id = UUID(uuidString: String(rawValue.dropFirst(6))),
              self == .local(id) else { return nil }
        return id
    }
    /// Dynamic keys share the existing dictionary encoding for quantities, tags and journal replay.
    var usesAllocationKey: Bool { self != .topLoaders && self != .binder }

    /// Only the two pre-existing physical scopes can have legacy website bindings.
    func permitsWebsite(_ id: Int) -> Bool {
        id > 0 && (!usesAllocationKey || websiteID == id)
    }
    static func website(_ id: Int) -> Self { Self(stored: "website:" + String(id)) }
    var websiteID: Int? {
        guard rawValue.hasPrefix("website:"), let id = Int(rawValue.dropFirst(8)), id > 0,
              rawValue == "website:" + String(id) else { return nil }
        return id
    }
    var title: String {
        ShowWebsiteLocations.cachedName(for: self) ?? defaultTitle
    }
    var defaultTitle: String {
        if let websiteID { return "Location #\(websiteID)" }
        if let localID { return "Local " + String(localID.uuidString.prefix(8)) }
        if self == .unassigned { return "Unassigned" }
        return self == .topLoaders ? "Toploaders" : "Binder"
    }
    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        guard let location = Self(rawValue: try value.decode(String.self)) else { throw ShowTransactionFailure.invalidInventory }
        self = location
    }
    func encode(to encoder: Encoder) throws {
        guard Self(rawValue: rawValue) != nil else { throw ShowTransactionFailure.invalidInventory }
        var value = encoder.singleValueContainer()
        try value.encode(rawValue)
    }
}

/// Legacy Top Loaders are the unallocated balance; existing Binder counts keep their original encoding.
protocol ShowLocatedStock {
    var quantity: Int { get set }
    var binderQuantity: Int? { get set }
    var websiteQuantities: [String: Int]? { get set }
}

extension ShowLocatedStock {
    var hasValidAllocations: Bool {
        guard quantity >= 0, binderQuantity.map({ $0 > 0 && $0 <= quantity }) ?? true,
              websiteQuantities?.isEmpty != true else { return false }
        var unassigned = quantity - (binderQuantity ?? 0)
        for (key, count) in websiteQuantities ?? [:] {
            guard ShowInventoryLocation(rawValue: key)?.usesAllocationKey == true, count > 0, count <= unassigned else { return false }
            unassigned -= count
        }
        return true
    }

    func quantity(in location: ShowInventoryLocation) -> Int {
        if location == .binder { return binderQuantity ?? 0 }
        if location != .topLoaders { return websiteQuantities?[location.rawValue] ?? 0 }
        return (websiteQuantities ?? [:]).values.reduce(quantity - (binderQuantity ?? 0), -)
    }
    var allocatedLocations: Set<ShowInventoryLocation> {
        var locations = Set((websiteQuantities ?? [:]).keys.compactMap(ShowInventoryLocation.init(rawValue:)))
        if (binderQuantity ?? 0) > 0 { locations.insert(.binder) }
        if quantity(in: .topLoaders) > 0 { locations.insert(.topLoaders) }
        return locations
    }

    /// Earlier physical copies carry the indivisible remainder cents. Binder
    /// remains first and Top Loaders last, preserving the historical split.
    func allocatedCost(_ total: Int64?, in location: ShowInventoryLocation) throws -> Int64? {
        guard let total else { return nil }
        let count = quantity(in: location)
        let before: Int
        if location == .binder { before = 0 }
        else if location == .topLoaders { before = quantity - count }
        else {
            before = (websiteQuantities ?? [:]).reduce(binderQuantity ?? 0) { sum, entry in
                entry.key < location.rawValue ? sum + entry.value : sum
            }
        }
        let first = try ShowCostBasisMath.consumedCost(totalCostCents: total, quantity: quantity, consumedQuantity: before)
        let last = try ShowCostBasisMath.consumedCost(totalCostCents: total, quantity: quantity, consumedQuantity: before + count)
        guard let first, let last else { return nil }
        return last - first
    }

    mutating func setBinderQuantity(_ count: Int) { binderQuantity = count == 0 ? nil : count }
    mutating func changeQuantity(by delta: Int, in location: ShowInventoryLocation) {
        if location == .binder { setBinderQuantity((binderQuantity ?? 0) + delta) }
        else if location != .topLoaders {
            let count = (websiteQuantities?[location.rawValue] ?? 0) + delta
            if count == 0 {
                websiteQuantities?.removeValue(forKey: location.rawValue)
                if websiteQuantities?.isEmpty == true { websiteQuantities = nil }
            } else {
                if websiteQuantities == nil { websiteQuantities = [:] }
                websiteQuantities?[location.rawValue] = count
            }
        }
        quantity += delta
    }

    mutating func restrict(to location: ShowInventoryLocation, quantity count: Int) {
        quantity = 0; binderQuantity = nil; websiteQuantities = nil
        changeQuantity(by: count, in: location)
    }

    mutating func setAllocation(_ counts: [ShowInventoryLocation: Int]) {
        quantity = 0; binderQuantity = nil; websiteQuantities = nil
        for (location, count) in counts where count > 0 { changeQuantity(by: count, in: location) }
    }
}

struct ShowInventoryItem: Codable, Equatable, Identifiable, Sendable, ShowLocatedStock {
    var id: UUID
    var card: CardCandidate
    var quantity: Int
    var sourceInventoryID: Int?
    var sourceLocationID: Int?
    var acquiredByTransactionID: UUID?
    /// Import-created copies have unknown acquisition cost and their own audit origin.
    var acquiredByReconciliationID: UUID?
    /// Explicitly added already-owned stock, independent of show cash or a purchase.
    var acquiredByListAdditionID: UUID? = nil
    var acquiredByRescanID: UUID? = nil
    var acquiredAt: Date
    /// Total actual cost of the copies still in this lot. Nil means unknown.
    var remainingCostCents: Int64?
    /// A website-managed copy adopted from a local purchase/trade lot. The
    /// original lot and receipt remain immutable acquisition provenance.
    var adoptedFromInventoryID: UUID? = nil
    var binderQuantity: Int? = nil

    var websiteQuantities: [String: Int]? = nil

    mutating func restore(_ state: ShowCostStockState) {
        quantity = state.quantity
        binderQuantity = state.binderQuantity
        websiteQuantities = state.websiteQuantities
        remainingCostCents = state.remainingCostCents
    }

    func projected(in location: ShowInventoryLocation) -> Self? {
        let count = quantity(in: location)
        guard count > 0 else { return nil }
        var item = self
        if count < quantity { item.remainingCostCents = try? allocatedCost(remainingCostCents, in: location) }
        item.restrict(to: location, quantity: count)
        return item
    }

    /// Evidence from a complete physical recount. The acquisition card is an immutable receipt snapshot.
    var recountedSKU: String? = nil
    /// A scan identified only part of this lot. Keep later counts from assigning
    /// a different SKU to it without publishing a SKU for the whole lot.
    var observedRescanSKU: String? = nil
    var recountMatchingCard: CardCandidate {
        var candidate = recountCard
        if recountedSKU == nil, let observedRescanSKU { candidate.identity.skuID = observedRescanSKU }
        return candidate
    }
    var recountCard: CardCandidate {
        guard let recountedSKU else { return card }
        var effective = card
        effective.identity.skuID = recountedSKU
        return effective
    }

    var isLocalAcquisition: Bool { acquiredByTransactionID != nil || acquiredByListAdditionID != nil || acquiredByRescanID != nil }

    var originTitle: String {
        sourceInventoryID != nil || sourceLocationID != nil || acquiredByReconciliationID != nil
            ? "TCGTracking" : "Acquired locally"
    }

    init(id: UUID = UUID(), card: CardCandidate, quantity: Int, sourceInventoryID: Int? = nil,
         sourceLocationID: Int? = nil, acquiredByTransactionID: UUID? = nil, acquiredAt: Date = Date(),
         remainingCostCents: Int64? = nil, acquiredByReconciliationID: UUID? = nil,
         adoptedFromInventoryID: UUID? = nil, acquiredByListAdditionID: UUID? = nil,
         location: ShowInventoryLocation = .legacyDefault) {
        self.id = id; self.card = card; self.quantity = quantity; self.sourceInventoryID = sourceInventoryID
        self.sourceLocationID = sourceLocationID; self.acquiredByTransactionID = acquiredByTransactionID
        self.acquiredAt = acquiredAt
        self.remainingCostCents = remainingCostCents
        self.acquiredByReconciliationID = acquiredByReconciliationID
        self.adoptedFromInventoryID = adoptedFromInventoryID
        self.acquiredByListAdditionID = acquiredByListAdditionID
        restrict(to: location, quantity: quantity)
    }
}

extension CardCandidate {
    var showRescanIdentity: CardIdentity {
        var key = identity
        // Preserve the key from historical count snapshots and pending-draft hashes.
        key.skuID = nil
        return key
    }
}

/// The seller's accounting of copies missing from a physical count. Only
/// stillOwned affects the replacement quantity. Sold is a note, never cash.
struct ShowCountDecision: Codable, Equatable, Sendable {
    var stillOwned: Int = 0
    var sold: Int = 0
    var misplaced: Int = 0

    func isValid(forMissing quantity: Int) -> Bool {
        // Bound each field before adding values decoded from a saved file.
        guard (0...ShowBudgetBook.maximumQuantity).contains(quantity),
              (0...quantity).contains(stillOwned), (0...quantity).contains(sold),
              (0...quantity).contains(misplaced) else { return false }
        return stillOwned + sold + misplaced <= quantity
    }
}

/// Index the variant evidence before changing any stock. A disappearing second
/// SKU must not make a previously ambiguous scan look unambiguous during replay.
struct ShowRescanMatching {
    typealias Variant = LeftoverStockReconciliation.Identity

    enum Identifier: Hashable { case confirmed(String), catalog(String) }
    struct Key: Hashable {
        let variant: Variant
        let identifier: Identifier?
    }
    struct Retention {
        let lot: ShowInventoryItem
        let quantity: Int
    }
    struct Plan {
        var retained: [Retention] = []
        var additions: [ShowIncomingCard] = []
        var confirmations: [UUID: String] = [:]
        var observations: [UUID: String] = [:]

        /// Reapply the exact per-lot choices both at commit and journal replay.
        /// Manual keeps cannot compete for scan matches or create extra lots.
        mutating func apply(_ decisions: [UUID: ShowCountDecision], in location: ShowInventoryLocation) throws {
            guard !decisions.isEmpty else { return }
            var found = 0
            for index in retained.indices {
                let entry = retained[index], id = entry.lot.id
                guard let decision = decisions[id] else { continue }
                let missing = entry.lot.quantity(in: location) - entry.quantity
                guard decision != ShowCountDecision(), decision.isValid(forMissing: missing) else {
                    throw ShowBudgetFailure.invalidBook
                }
                found += 1
                guard decision.stillOwned > 0 else { continue }
                retained[index] = Retention(lot: entry.lot, quantity: entry.quantity + decision.stillOwned)
                // The scans cover only part of the resulting lot. Preserve the
                // observed SKU for matching without publishing it for every copy.
                if let sku = confirmations.removeValue(forKey: id), entry.lot.observedRescanSKU == nil {
                    observations[id] = sku
                }
            }
            guard found == decisions.count else { throw ShowBudgetFailure.invalidBook }
        }
    }

    private var codes: [Variant: Set<Identifier>] = [:]
    private var variantsByCode: [String: Set<Variant>] = [:]

    init(scanned: [ShowIncomingCard], inventory: [ShowInventoryItem]) {
        for scan in scanned { index(scan.card) }
        for item in inventory where item.quantity > 0 { index(item.recountMatchingCard) }
    }

    static func identifier(_ card: CardCandidate) -> Identifier? {
        if let sku = ShowInventoryCSVExport.storedSKU(for: card) { return .confirmed(sku) }
        // Native catalog variant IDs and malformed legacy values can match the
        // same explicit token within their variant, but never a TCGplayer SKU.
        guard let raw = card.identity.skuID, !raw.isEmpty else { return nil }
        return .catalog(raw)
    }

    mutating func index(_ card: CardCandidate) {
        guard let id = Self.identifier(card) else { return }
        let variant = Variant(card.identity, purpose: .workingInventory)
        codes[variant, default: []].insert(id)
        if case .confirmed(let sku) = id { variantsByCode[sku, default: []].insert(variant) }
    }

    func key(for card: CardCandidate) -> Key {
        let variant = Variant(card.identity, purpose: .workingInventory)
        if let id = Self.identifier(card) { return Key(variant: variant, identifier: id) }
        if variant.isComplete, let ids = codes[variant], ids.count == 1, case .confirmed(let sku)? = ids.first,
           variantsByCode[sku]?.count == 1 { return Key(variant: variant, identifier: .confirmed(sku)) }
        return Key(variant: variant, identifier: nil)
    }

    func canRetain(_ id: Key) -> Bool {
        id.identifier != nil || (id.variant.isComplete && (codes[id.variant] ?? []).isEmpty)
    }

    func orderedScans(_ rows: [ShowIncomingCard]) -> [ShowIncomingCard] {
        rows.filter { $0.card.identity.skuID?.isEmpty == false } + rows.filter { $0.card.identity.skuID?.isEmpty != false }
    }

    func plan(scanned: [ShowIncomingCard], inventory: [ShowInventoryItem], location: ShowInventoryLocation) -> Plan {
        let ordered = orderedScans(scanned).map { (row: $0, key: key(for: $0.card)) }
        var remaining: [Key: Int] = [:], exact: [Key: Int] = [:], consumed: [Key: Int] = [:]
        for (row, id) in ordered {
            remaining[id, default: 0] += row.quantity
            if ShowInventoryCSVExport.storedSKU(for: row.card) != nil { exact[id, default: 0] += row.quantity }
        }
        let lots = inventory.map { item in
            (item: item, known: item.recountedSKU != nil || item.card.identity.skuID?.isEmpty == false,
             reserved: item.observedRescanSKU != nil,
             whole: item.quantity(in: location) == item.quantity, tie: item.id.uuidString)
        }.sorted { lhs, rhs in
            if lhs.known != rhs.known { return lhs.known }
            if !lhs.known, lhs.reserved != rhs.reserved { return lhs.reserved }
            if !lhs.known, lhs.whole != rhs.whole { return lhs.whole }
            if (lhs.item.remainingCostCents == nil) != (rhs.item.remainingCostCents == nil) { return lhs.item.remainingCostCents != nil }
            if lhs.item.acquiredAt != rhs.item.acquiredAt { return lhs.item.acquiredAt < rhs.item.acquiredAt }
            return lhs.tie < rhs.tie
        }
        var result = Plan()
        for entry in lots {
            let item = entry.item
            let id = key(for: item.recountMatchingCard)
            let count = canRetain(id) ? min(item.quantity(in: location), remaining[id, default: 0]) : 0
            let identified = min(exact[id, default: 0], count)
            if identified > 0, !entry.known, case .confirmed(let sku)? = id.identifier {
                if item.quantity(in: location) == item.quantity && identified == count {
                    result.confirmations[item.id] = sku
                } else if item.observedRescanSKU == nil {
                    result.observations[item.id] = sku
                }
            }
            remaining[id, default: 0] -= count
            exact[id, default: 0] -= identified
            consumed[id, default: 0] += count
            result.retained.append(Retention(lot: item, quantity: count))
        }
        for (scan, id) in ordered {
            var row = scan
            let retained = min(row.quantity, consumed[id, default: 0])
            consumed[id, default: 0] -= retained
            row.quantity -= retained
            if row.quantity > 0 { result.additions.append(row) }
        }
        return result
    }
}

struct ShowRescanDetectedTag: Codable, Equatable, Sendable {
    let tag: StickerPrice
    let copies: Int

    fileprivate static func supports(_ tag: StickerPrice) -> Bool {
        guard let cents = tag.integerPriceCents else { return true }
        return cents > 0 && cents % 100 == 0 && ShowBudgetMoney.isValid(cents)
    }
}

/// Evidence from one physical sticker and the market quote for that scan.
/// An unread sticker never supplies printed-tag evidence.
struct ShowMarketStickerRead: Codable, Equatable, Sendable {
    enum Disposition: Equatable, Sendable { case keep, replace, review }

    let sticker: StickerPrice
    let marketCents: Int64?

    init?(reading: ScannerPriceTagReading?, marketPrice: Decimal?) {
        guard case let .detected(sticker)? = reading, ShowRescanDetectedTag.supports(sticker) else { return nil }
        self.sticker = sticker
        if let marketPrice, !marketPrice.isNaN, marketPrice >= 0 {
            let cents = OfferCalculator.cents(marketPrice) * 100
            marketCents = !cents.isNaN && cents <= Decimal(ShowBudgetMoney.maximumCents)
                ? NSDecimalNumber(decimal: cents).int64Value : nil
        } else {
            marketCents = nil
        }
    }

    fileprivate var isValid: Bool {
        ShowRescanDetectedTag.supports(sticker) && (marketCents.map(ShowBudgetMoney.isValid) ?? true)
    }

    var disposition: Disposition {
        guard isValid, let marketCents else { return .review }
        // A 2 for $1 label represents 50 cents per physical copy.
        return abs((sticker.integerPriceCents ?? 50) - marketCents) <= 100 ? .keep : .replace
    }

    fileprivate static func groups(_ reads: [ShowMarketStickerRead]) -> [ShowRescanDetectedTag] {
        let counts = reads.reduce(into: [Int64?: Int]()) { $0[$1.sticker.integerPriceCents, default: 0] += 1 }
        return counts.map { cents, copies in
            ShowRescanDetectedTag(tag: cents.map(StickerPrice.individual) ?? .twoForOne, copies: copies)
        }.sorted { ($0.tag.integerPriceCents ?? 0) < ($1.tag.integerPriceCents ?? 0) }
    }
}

struct ShowRescanTagRow: Codable, Equatable, Identifiable, Sendable {
    var id: UUID { inventoryID }
    let inventoryID: UUID
    let approvedTag: StickerPrice?
    var keep = 0
    var replace = 0
    var review = 0
    // Optional so reports saved before detected amounts were recorded still open.
    var detectedTags: [ShowRescanDetectedTag]? = nil
    // Absent on older reports whose comparison was to the approved tag.
    var marketReads: [ShowMarketStickerRead]? = nil
    // Copies counted with checking off still contribute to inventory.
    var uncheckedCopies: Int? = nil

    var checkedQuantity: Int { keep + replace + review }
    var stockQuantity: Int { checkedQuantity + (uncheckedCopies ?? 0) }

    var matchingStickers: [ShowRescanDetectedTag] {
        if let marketReads { return ShowMarketStickerRead.groups(marketReads.filter { $0.disposition == .keep }) }
        guard keep > 0, let approvedTag else { return [] }
        return (detectedTags ?? []).filter { $0.tag == approvedTag }
    }

    var replacementStickers: [ShowRescanDetectedTag] {
        if let marketReads { return ShowMarketStickerRead.groups(marketReads.filter { $0.disposition == .replace }) }
        guard replace > 0, let approvedTag else { return [] }
        return (detectedTags ?? []).filter { $0.tag != approvedTag }
    }

    var reviewStickers: [ShowRescanDetectedTag] {
        if let marketReads { return ShowMarketStickerRead.groups(marketReads.filter { $0.disposition == .review }) }
        return approvedTag == nil ? detectedTags ?? [] : []
    }

    var replacementMarketPrice: Decimal? {
        guard let cents = marketReads?.last(where: { $0.disposition == .replace })?.marketCents else { return nil }
        return ShowBudgetMoney.decimal(cents)
    }

    static func marketResult(inventoryID: UUID, quantity: Int, approvedTag: StickerPrice? = nil,
                             uncheckedCopies: Int = 0,
                             reads: [ShowMarketStickerRead]) -> Self {
        let keep = reads.lazy.filter { $0.disposition == .keep }.count
        let replace = reads.lazy.filter { $0.disposition == .replace }.count
        let detected = ShowMarketStickerRead.groups(reads)
        return Self(inventoryID: inventoryID, approvedTag: approvedTag, keep: keep, replace: replace,
            review: quantity - uncheckedCopies - keep - replace,
            detectedTags: detected.isEmpty ? nil : detected, marketReads: reads,
            uncheckedCopies: uncheckedCopies == 0 ? nil : uncheckedCopies)
    }

    fileprivate func validateDetectedTags(quantity: Int) throws {
        if let marketReads {
            guard marketReads.count <= min(checkedQuantity, ShowBudgetBook.maximumInventoryItems),
                  marketReads.allSatisfy(\.isValid) else { throw ShowBudgetFailure.invalidBook }
            let expected = Self.marketResult(inventoryID: inventoryID, quantity: quantity, approvedTag: approvedTag,
                uncheckedCopies: uncheckedCopies ?? 0, reads: marketReads)
            guard self == expected else { throw ShowBudgetFailure.invalidBook }
            return
        }
        guard let detectedTags else { return }
        let limit = min(quantity, ShowBudgetBook.maximumInventoryItems)
        guard !detectedTags.isEmpty, detectedTags.count <= limit,
              Set(detectedTags.map { $0.tag.integerPriceCents }).count == detectedTags.count,
              detectedTags.allSatisfy({ (1...quantity).contains($0.copies) && ShowRescanDetectedTag.supports($0.tag) })
        else { throw ShowBudgetFailure.invalidBook }
        let total = detectedTags.reduce(0) { $0 + $1.copies }
        guard total <= quantity else { throw ShowBudgetFailure.invalidBook }
        if let approvedTag {
            let matching = detectedTags.first { $0.tag == approvedTag }?.copies ?? 0
            guard keep == matching, replace == total - matching else { throw ShowBudgetFailure.invalidBook }
        }
    }
}

struct ShowRescanTagReport: Codable, Equatable, Sendable {
    let rescanID: UUID
    let rows: [ShowRescanTagRow]

    /// Check the snapshot at the rescan ledger position, before later sales,
    /// acquisitions and imports change the available stock.
    func validate(stock: [UUID: ShowCostStockState]) throws {
        guard rows.count <= ShowBudgetBook.maximumInventoryItems,
              Set(rows.map(\.inventoryID)).count == rows.count,
              rows.count == stock.values.filter({ $0.quantity > 0 }).count else { throw ShowBudgetFailure.invalidBook }
        for row in rows {
            let limit = 0...ShowBudgetBook.maximumQuantity
            let validPrice = row.approvedTag.map(ShowRescanDetectedTag.supports) ?? true
            guard limit.contains(row.keep), limit.contains(row.replace), limit.contains(row.review),
                  limit.contains(row.uncheckedCopies ?? 0), row.uncheckedCopies == nil || row.marketReads != nil,
                  row.marketReads != nil || row.approvedTag != nil || (row.keep == 0 && row.replace == 0),
                  validPrice, let state = stock[row.inventoryID], state.quantity > 0,
                  row.stockQuantity == state.quantity else { throw ShowBudgetFailure.invalidBook }
            try row.validateDetectedTags(quantity: state.quantity)
        }
    }
}

struct ShowInventoryTagResult: Codable, Equatable, Sendable {
    let operationID: UUID
    let recordedAt: Date
    let row: ShowRescanTagRow
}

struct ShowRescanTagCheck {
    let readings: [UUID: ScannerPriceTagReading]
    let approvedTags: [UUID: StickerPrice]
    var reviewUnobservedRows = true
    var uncheckedRowIDs: Set<UUID> = []

    func reviewsUnobservedRow(_ id: UUID) -> Bool {
        reviewUnobservedRows && !uncheckedRowIDs.contains(id)
    }

    /// The recount's matching context includes conflicting SKUs that may have
    /// been retired. Each camera read describes only the first copy on its row.
    func report(rescanID: UUID, scanned: [ShowIncomingCard], inventory: [ShowInventoryItem],
                matching: ShowRescanMatching? = nil, decisions: [UUID: ShowCountDecision] = [:]) -> ShowRescanTagReport {
        let matching = matching ?? ShowRescanMatching(scanned: scanned, inventory: inventory)
        let scansByIdentity = Dictionary(grouping: matching.orderedScans(scanned), by: { matching.key(for: $0.card) })
        let lotsByIdentity = Dictionary(grouping: inventory, by: { matching.key(for: $0.recountMatchingCard) })
        var byLot: [UUID: ShowRescanTagRow] = [:]
        for (identity, lots) in lotsByIdentity {
            let scans = scansByIdentity[identity] ?? []
            var scanIndex = 0
            var used = 0
            for lot in lots {
                var reads: [ShowMarketStickerRead] = []
                var unchecked = decisions[lot.id]?.stillOwned ?? 0
                var remaining = lot.quantity - unchecked
                while remaining > 0 && scanIndex < scans.count {
                    let scan = scans[scanIndex]
                    let quantity = min(remaining, scan.quantity - used)
                    let reading = used == 0 ? readings[scan.id] : nil
                    if let read = ShowMarketStickerRead(reading: reading, marketPrice: scan.card.marketPrice) {
                        reads.append(read)
                    }
                    if !reviewsUnobservedRow(scan.id) { unchecked += quantity - (reading == nil ? 0 : 1) }
                    remaining -= quantity
                    used += quantity
                    if used == scan.quantity {
                        scanIndex += 1
                        used = 0
                    }
                }
                if !reviewUnobservedRows { unchecked += remaining }
                byLot[lot.id] = .marketResult(inventoryID: lot.id, quantity: lot.quantity,
                    approvedTag: target(for: lot.id), uncheckedCopies: unchecked, reads: reads)
            }
        }
        return ShowRescanTagReport(rescanID: rescanID, rows: inventory.compactMap { byLot[$0.id] })
    }

    private func target(for id: UUID) -> StickerPrice? {
        guard let tag = approvedTags[id] else { return nil }
        // A $0 saved asking price produces a write-in sticker.
        return tag == .individual(0) ? nil : tag
    }
}

struct ShowInventorySeed: Codable, Equatable, Sendable {
    var sourceInventoryID: Int
    var card: CardCandidate
    var quantity: Int
}

/// One atomic addition of previously owned cards. Source row IDs are retained
/// after sale/import adoption so retrying a list cannot recreate physical stock.
struct ShowOwnedInventoryAddition: Codable, Equatable, Identifiable, Sendable {
    enum Source: String, Codable, Equatable, Sendable { case showScan }

    // A single reviewed count can be added or replaced at the same scan size.
    static func maximumRows(for source: Source?) -> Int {
        source == .showScan ? ShowBudgetBook.maximumInventoryItems : ShowBudgetBook.maximumTransactionCards
    }

    enum TagRead: Codable, Equatable, Sendable {
        case detected(StickerPrice)
        case uncertain

        init(_ reading: ScannerPriceTagReading?) {
            if case let .detected(tag)? = reading, ShowRescanDetectedTag.supports(tag) { self = .detected(tag) }
            else { self = .uncertain }
        }

        var isValid: Bool {
            if case let .detected(tag) = self { return ShowRescanDetectedTag.supports(tag) }
            return true
        }

        var detectedTags: [ShowRescanDetectedTag]? {
            // A photograph checks one physical copy even when the row's
            // quantity was edited or additional copies were entered manually.
            if case let .detected(tag) = self { return [.init(tag: tag, copies: 1)] }
            return nil
        }

        var reading: ScannerPriceTagReading {
            if case let .detected(tag) = self { return .detected(tag) }
            return .uncertain
        }
    }

    struct Row: Codable, Equatable, Sendable {
        let sourceRowID: UUID
        let inventoryID: UUID
        let card: CardCandidate
        let quantity: Int
        // A legacy or unchecked addition has no read associated with it.
        var tagRead: TagRead? = nil
        var comparedTagsToMarket: Bool? = nil
        var binderPosition: BinderPosition? = nil

        var tagResult: ShowRescanTagRow? {
            guard let tagRead else { return nil }
            if comparedTagsToMarket == true {
                let reads = ShowMarketStickerRead(reading: tagRead.reading, marketPrice: card.marketPrice).map { [$0] } ?? []
                return .marketResult(inventoryID: inventoryID, quantity: quantity, reads: reads)
            }
            return ShowRescanTagRow(inventoryID: inventoryID, approvedTag: nil, review: quantity,
                detectedTags: tagRead.detectedTags)
        }
    }
    let id: UUID
    let listID: UUID
    let listName: String
    let recordedAt: Date
    let rows: [Row]
    var source: Source? = nil

    var physicalLocation: ShowInventoryLocation? = nil
    var location: ShowInventoryLocation {
        get { physicalLocation ?? .legacyDefault }
        set { physicalLocation = newValue == .legacyDefault ? nil : newValue }
    }


    func validate() throws {
        guard !listName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, listName.count <= 500,
              recordedAt.timeIntervalSince1970.isFinite,
              !rows.isEmpty, rows.count <= Self.maximumRows(for: source),
              Set(rows.map(\.sourceRowID)).count == rows.count,
              Set(rows.map(\.inventoryID)).count == rows.count,
              rows.allSatisfy({ (1...ShowBudgetBook.maximumQuantity).contains($0.quantity) && ShowTransactionMath.validCard($0.card) &&
                  ($0.binderPosition?.isValid ?? true) &&
                  ($0.tagRead?.isValid ?? true) && ($0.comparedTagsToMarket != true || $0.tagRead != nil) }) else {
            throw ShowTransactionFailure.invalidInventory
        }
    }
}

struct ShowOwnedInventoryAdditionSummary: Equatable, Sendable {
    let addedQuantity: Int
    let addedLots: Int
    let alreadyAddedQuantity: Int
    let addedQuantitiesByLocation: [ShowInventoryLocation: Int]

    init(addedQuantitiesByLocation: [ShowInventoryLocation: Int], addedLots: Int, alreadyAddedQuantity: Int) {
        self.addedQuantitiesByLocation = addedQuantitiesByLocation
        self.addedQuantity = addedQuantitiesByLocation.values.reduce(0, +)
        self.addedLots = addedLots
        self.alreadyAddedQuantity = alreadyAddedQuantity
    }

    init(addedQuantity: Int, addedLots: Int, alreadyAddedQuantity: Int) {
        self.init(addedQuantitiesByLocation: addedQuantity > 0 ? [.legacyDefault: addedQuantity] : [:],
                  addedLots: addedLots, alreadyAddedQuantity: alreadyAddedQuantity)
    }
}

struct ShowIncomingCard: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var card: CardCandidate
    var quantity: Int
    /// Row total from the actual cash/trade offer, including per-card overrides.
    var costWeightCents: Int64?
    /// An explicitly reviewed total cost for this row, rather than a weight.
    var allocatedCostCents: Int64?
    /// A saved list can place different physical rows in different inventories.
    /// Unassigned rows use the receiving operation's selected destination.
    var inventoryLocation: ShowInventoryLocation?
    var binderPosition: BinderPosition?
    init(id: UUID = UUID(), card: CardCandidate, quantity: Int = 1,
         costWeightCents: Int64? = nil, allocatedCostCents: Int64? = nil,
         inventoryLocation: ShowInventoryLocation? = nil, binderPosition: BinderPosition? = nil) {
        self.id = id; self.card = card; self.quantity = quantity
        self.costWeightCents = costWeightCents; self.allocatedCostCents = allocatedCostCents
        self.inventoryLocation = inventoryLocation
        self.binderPosition = binderPosition
    }
}

struct ShowTransactionSelection: Codable, Equatable, Sendable {
    var inventoryID: UUID
    var quantity: Int
    var allocatedProceedsCents: Int64? = nil
    /// Nil on old receipts: use the transaction's default location.
    var inventoryLocation: ShowInventoryLocation? = nil

    func resolvedLocation(fallback: ShowInventoryLocation = .legacyDefault) -> ShowInventoryLocation {
        inventoryLocation ?? fallback
    }

    func selectionKey(fallback: ShowInventoryLocation = .legacyDefault) -> ShowInventorySelectionKey {
        .init(lotID: inventoryID, location: resolvedLocation(fallback: fallback))
    }
}

/// Checkout always identifies a physical lot and a location, independent of
/// the current search, picker filter or destination for incoming cards.
/// This is an in-memory draft. Only recording a transaction moves stock.
struct ShowTransactionCart: Equatable {
    typealias Key = ShowInventorySelectionKey
    let sourceID: ShowInventorySource.ID?
    private(set) var quantities: [Key: Int] = [:]
    private(set) var expectedStockVersions: [Key: Int] = [:]
    private(set) var selections: [ShowTransactionSelection] = []
    private(set) var lines: [ShowTransactionCardLine] = []
    var count: Int { quantities.values.reduce(0, +) }

    @MainActor init(store: ShowBudgetStore, quantities: [Key: Int] = [:],
                    expectedStockVersions: [Key: Int]? = nil, sourceID: ShowInventorySource.ID? = nil) {
        self.sourceID = sourceID
        update(quantities, in: store)
        if let expectedStockVersions {
            // A selection made earlier in Inventory must still represent those
            // copies. Never bless missing versions by resampling on presentation.
            self.expectedStockVersions = expectedStockVersions.filter { quantities[$0.key] != nil }
        }
    }

    @MainActor mutating func update(_ quantities: [Key: Int], in store: ShowBudgetStore) {
        guard self.quantities != quantities else { return }
        let added = Set(quantities.keys).subtracting(self.quantities.keys)
        var cards = Dictionary(uniqueKeysWithValues: lines.map { ($0.selectionKey(), $0.card) })
        expectedStockVersions = expectedStockVersions.filter { quantities[$0.key] != nil }
        if !added.isEmpty {
            let lotIDs = Set(added.map(\.lotID))
            let stock = Dictionary(uniqueKeysWithValues: store.inventory.lazy
                .filter { lotIDs.contains($0.id) }.map { ($0.id, $0.card) })
            for key in added {
                cards[key] = stock[key.lotID]
                expectedStockVersions[key] = store.labelStockVersion(for: key.lotID, location: key.location).index
            }
        }
        self.quantities = quantities
        // Keep the existing order for deterministic cost and proceeds rounding.
        selections = quantities.sorted { $0.key.transactionOrderKey < $1.key.transactionOrderKey }.map { key, quantity in
            ShowTransactionSelection(inventoryID: key.lotID, quantity: quantity, inventoryLocation: key.location)
        }
        lines = selections.compactMap { selection in
            guard let card = cards[selection.selectionKey()] else { return nil }
            return ShowTransactionCardLine(inventoryID: selection.inventoryID, card: card,
                quantity: selection.quantity, inventoryLocation: selection.inventoryLocation)
        }
    }

    /// Quantity edits preserve the original stock version. A changed lot must
    /// be deliberately removed and reselected, even after an exact-count undo.
    @MainActor func staleKeys(in store: ShowBudgetStore,
                              locations: Set<ShowInventoryLocation>? = nil) -> Set<Key> {
        guard !quantities.isEmpty else { return [] }
        guard store.isLoaded else { return Set(quantities.keys) }
        let enabled = locations ?? Set(ShowWebsiteLocations.shared.availableLocations)
        let known = Set(lines.map { $0.selectionKey() })
        return Set(quantities.keys.filter { key in
            let copies = quantities[key, default: 0]
            return !known.contains(key) || !enabled.contains(key.location) || copies <= 0 ||
                store.labelStockVersion(for: key.lotID, location: key.location).index != expectedStockVersions[key] ||
                store.availableInventoryQuantity(forLotID: key.lotID, source: sourceID, location: key.location) < copies
        })
    }
}

struct ShowTransactionDraft: Codable, Equatable, Sendable {
    var id: UUID
    var kind: ShowTransactionKind
    var incomingListID: UUID?
    var incomingListName: String?
    var incoming: [ShowIncomingCard]
    var outgoing: [ShowTransactionSelection]
    var incomingValueCents: Int64
    var outgoingValueCents: Int64
    var saleReceivedCents: Int64
    var makeEven: Bool
    var note: String
    var feeCents: Int64

    var physicalLocation: ShowInventoryLocation? = nil
    var location: ShowInventoryLocation {
        get { physicalLocation ?? .legacyDefault }
        set { physicalLocation = newValue == .legacyDefault ? nil : newValue }
    }

    init(id: UUID = UUID(), kind: ShowTransactionKind, incomingListID: UUID? = nil,
         incomingListName: String? = nil, incoming: [ShowIncomingCard] = [],
         outgoing: [ShowTransactionSelection] = [], incomingValueCents: Int64 = 0,
         outgoingValueCents: Int64 = 0, saleReceivedCents: Int64 = 0,
         makeEven: Bool = false, note: String = "", feeCents: Int64 = 0, location: ShowInventoryLocation = .legacyDefault) {
        self.id = id; self.kind = kind; self.incomingListID = incomingListID
        self.incomingListName = incomingListName; self.incoming = incoming; self.outgoing = outgoing
        self.incomingValueCents = incomingValueCents; self.outgoingValueCents = outgoingValueCents
        self.saleReceivedCents = saleReceivedCents; self.makeEven = makeEven; self.note = note
        self.feeCents = feeCents
        self.location = location
    }

    var stockLocations: Set<ShowInventoryLocation> {
        var affected = Set(incoming.map { $0.inventoryLocation ?? location })
        affected.formUnion(outgoing.map { $0.resolvedLocation(fallback: location) })
        return affected
    }

    var usesLocatedOutgoing: Bool { outgoing.contains { $0.inventoryLocation != nil } }

    func validate() throws {
        guard incoming.count <= ShowBudgetBook.maximumTransactionCards,
              outgoing.count <= ShowBudgetBook.maximumTransactionCards else { throw ShowBudgetFailure.capacityExceeded }
        guard [incomingValueCents, outgoingValueCents, saleReceivedCents, feeCents].allSatisfy(ShowBudgetMoney.isValid),
              feeCents <= saleReceivedCents, kind == .sale || feeCents == 0,
              note.count <= 1_000,
              Set(incoming.map(\.id)).count == incoming.count,
              Set(outgoing.map { $0.selectionKey(fallback: location) }).count == outgoing.count,
              incoming.allSatisfy({ (1...ShowBudgetBook.maximumQuantity).contains($0.quantity) && ShowTransactionMath.validCard($0.card) &&
                  ($0.binderPosition?.isValid ?? true) &&
                  ($0.costWeightCents.map(ShowBudgetMoney.isValid) ?? true) && ($0.allocatedCostCents.map(ShowBudgetMoney.isValid) ?? true) }),
              outgoing.allSatisfy({ (1...ShowBudgetBook.maximumQuantity).contains($0.quantity) &&
                  ($0.allocatedProceedsCents.map(ShowBudgetMoney.isValid) ?? true) && (kind == .sale || $0.allocatedProceedsCents == nil) }),
              incomingListName.map({ incomingListID != nil && !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.count <= 250 }) ?? true else {
            throw ShowTransactionFailure.invalidDraft
        }
        switch kind {
        case .sale:
            guard incoming.isEmpty, incomingListID == nil, incomingListName == nil,
                  incomingValueCents == 0, !outgoing.isEmpty, !makeEven else { throw ShowTransactionFailure.invalidDraft }
        case .purchase:
            guard !incoming.isEmpty, outgoing.isEmpty, outgoingValueCents == 0,
                  saleReceivedCents == 0, !makeEven else { throw ShowTransactionFailure.invalidDraft }
        case .trade, .tradePayCustomer, .tradeReceiveCash:
            guard !incoming.isEmpty, !outgoing.isEmpty, saleReceivedCents == 0 else { throw ShowTransactionFailure.invalidDraft }
            switch kind {
            case .trade:
                guard makeEven || incomingValueCents == outgoingValueCents else { throw ShowTransactionFailure.invalidDraft }
            case .tradePayCustomer:
                guard !makeEven, incomingValueCents > outgoingValueCents else { throw ShowTransactionFailure.invalidDraft }
            case .tradeReceiveCash:
                guard !makeEven, outgoingValueCents > incomingValueCents else { throw ShowTransactionFailure.invalidDraft }
            default: break
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, incomingListID, incomingListName, incoming, outgoing, incomingValueCents,
             outgoingValueCents, saleReceivedCents, makeEven, note, feeCents, physicalLocation
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        kind = try values.decode(ShowTransactionKind.self, forKey: .kind)
        incomingListID = try values.decodeIfPresent(UUID.self, forKey: .incomingListID)
        incomingListName = try values.decodeIfPresent(String.self, forKey: .incomingListName)
        incoming = try values.decode([ShowIncomingCard].self, forKey: .incoming)
        outgoing = try values.decode([ShowTransactionSelection].self, forKey: .outgoing)
        incomingValueCents = try values.decode(Int64.self, forKey: .incomingValueCents)
        outgoingValueCents = try values.decode(Int64.self, forKey: .outgoingValueCents)
        saleReceivedCents = try values.decode(Int64.self, forKey: .saleReceivedCents)
        makeEven = try values.decode(Bool.self, forKey: .makeEven)
        note = try values.decode(String.self, forKey: .note)
        feeCents = try values.decodeIfPresent(Int64.self, forKey: .feeCents) ?? 0
        physicalLocation = try values.decodeIfPresent(ShowInventoryLocation.self, forKey: .physicalLocation)
    }
}

struct ShowTransactionAmounts: Equatable, Sendable {
    let paidCents: Int64
    let receivedCents: Int64
    let reinvestedCents: Int64
    let savedCents: Int64
    /// Positive means the seller gave up value to make an uneven trade even.
    let concessionCents: Int64
}

enum ShowTransactionMath {
    static func calculate(_ draft: ShowTransactionDraft, saleReinvestmentPercent: Int = 65) throws -> ShowTransactionAmounts {
        try draft.validate()
        guard (0...100).contains(saleReinvestmentPercent) else { throw ShowTransactionFailure.invalidDraft }
        var paid: Int64 = 0, received: Int64 = 0, reinvested: Int64 = 0, concession: Int64 = 0
        switch draft.kind {
        case .sale:
            received = draft.saleReceivedCents
            let product = received.multipliedReportingOverflow(by: Int64(saleReinvestmentPercent))
            guard !product.overflow else { throw ShowBudgetFailure.arithmeticOverflow }
            let rounded = product.partialValue.addingReportingOverflow(50)
            guard !rounded.overflow else { throw ShowBudgetFailure.arithmeticOverflow }
            reinvested = rounded.partialValue / 100
        case .purchase: paid = draft.incomingValueCents
        case .trade:
            if draft.makeEven { concession = draft.outgoingValueCents - draft.incomingValueCents }
        case .tradePayCustomer: paid = draft.incomingValueCents - draft.outgoingValueCents
        case .tradeReceiveCash:
            received = draft.outgoingValueCents - draft.incomingValueCents
            reinvested = received
        }
        return ShowTransactionAmounts(paidCents: paid, receivedCents: received,
            reinvestedCents: reinvested, savedCents: received - reinvested, concessionCents: concession)
    }

    static func validCard(_ card: CardCandidate) -> Bool {
        let fields = [card.identity.game, card.identity.productID, card.identity.printing, card.identity.language,
                      card.identity.condition, card.name, card.set, card.number]
        return !card.identity.productID.isEmpty && !card.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            fields.allSatisfy { $0.count <= 2_000 } && card.confidence.isFinite &&
            (card.marketPrice.map { !$0.isNaN && $0 >= 0 } ?? true) && card.printings.count <= 100 &&
            card.printings.allSatisfy { $0.count <= 2_000 } && (card.printingQuotes?.count ?? 0) <= 100
    }
}

struct ShowTransactionCardLine: Codable, Equatable, Sendable {
    var inventoryID: UUID
    var card: CardCandidate
    var quantity: Int
    var inventoryLocation: ShowInventoryLocation? = nil

    func selectionKey(fallback: ShowInventoryLocation = .legacyDefault) -> ShowInventorySelectionKey {
        .init(lotID: inventoryID, location: inventoryLocation ?? fallback)
    }
}

struct ShowTransactionReceipt: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var showID: UUID
    var showName: String
    var kind: ShowTransactionKind
    var recordedAt: Date
    var incomingListID: UUID?
    var incomingListName: String?
    var incoming: [ShowTransactionCardLine]
    var outgoing: [ShowTransactionCardLine]
    var incomingValueCents: Int64
    var outgoingValueCents: Int64
    var paidCents: Int64
    var receivedCents: Int64
    var reinvestedCents: Int64
    var savedCents: Int64
    var concessionCents: Int64
    var reversedAt: Date?
    var draft: ShowTransactionDraft
    /// Nil on historical receipts: current inventory costs never backfill history.
    var accounting: ShowTransactionAccounting? = nil

    var totalCostCents: Int64? { accounting?.totalCostCents }
    var feeCents: Int64 { accounting?.feeCents ?? draft.feeCents }
    var profitCents: Int64? { accounting?.profitCents }

    /// The receipt keeps each new lot ID in incoming, while the original
    /// destination is on the corresponding draft row. Keep this projection
    /// separate from the stored receipt for backwards compatibility.
    var acquiredLinesWithLocations: [ShowTransactionCardLine] {
        incoming.enumerated().map { index, line in
            var located = line
            if draft.incoming.indices.contains(index) {
                located.inventoryLocation = draft.incoming[index].inventoryLocation ?? draft.location
            }
            return located
        }
    }

    func validate(saleReinvestmentPercent: Int) throws {
        let amounts = try ShowTransactionMath.calculate(draft, saleReinvestmentPercent: saleReinvestmentPercent)
        guard id == draft.id, kind == draft.kind, recordedAt.timeIntervalSince1970.isFinite,
              reversedAt.map({ $0.timeIntervalSince1970.isFinite && $0 >= recordedAt }) ?? true,
              !showName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, showName.count <= 120,
              incomingListID == draft.incomingListID, incomingListName == draft.incomingListName,
              incomingValueCents == draft.incomingValueCents, outgoingValueCents == draft.outgoingValueCents,
              paidCents == amounts.paidCents, receivedCents == amounts.receivedCents,
              reinvestedCents == amounts.reinvestedCents, savedCents == amounts.savedCents,
              concessionCents == amounts.concessionCents, incoming.count == draft.incoming.count,
              outgoing.count == draft.outgoing.count,
              Set(incoming.map(\.inventoryID)).count == incoming.count,
              Set(incoming.map(\.inventoryID)).isDisjoint(with: outgoing.map(\.inventoryID)) else { throw ShowBudgetFailure.invalidBook }
        for (line, original) in zip(incoming, draft.incoming) {
            guard line.card == original.card, line.quantity == original.quantity,
                  line.inventoryLocation == nil else { throw ShowBudgetFailure.invalidBook }
        }
        let usesLocatedOutgoing = draft.usesLocatedOutgoing
        for (line, original) in zip(outgoing, draft.outgoing) {
            let location = usesLocatedOutgoing ? original.resolvedLocation(fallback: draft.location) : nil
            guard line.inventoryID == original.inventoryID, line.quantity == original.quantity,
                  line.inventoryLocation == location,
                  ShowTransactionMath.validCard(line.card) else { throw ShowBudgetFailure.invalidBook }
        }
        if let accounting { try accounting.validate(receipt: self, saleReinvestmentPercent: saleReinvestmentPercent) }
        else if draft.feeCents != 0 || draft.usesLocatedOutgoing { throw ShowBudgetFailure.invalidBook }
    }
}

struct ShowCostLineAccounting: Codable, Equatable, Identifiable, Sendable {
    let inventoryID: UUID
    let quantity: Int
    let totalCostCents: Int64?
    let proceedsCents: Int64?
    let feeCents: Int64?
    let profitCents: Int64?
    var id: UUID { inventoryID }

    func replacingInventoryID(_ id: UUID) -> Self {
        .init(inventoryID: id, quantity: quantity, totalCostCents: totalCostCents,
              proceedsCents: proceedsCents, feeCents: feeCents, profitCents: profitCents)
    }
}

/// Recorded numbers are independent of future prices and remaining-stock edits.
struct ShowTransactionAccounting: Codable, Equatable, Sendable {
    enum Policy: String, Codable, Sendable { case carryForwardV1 }
    let policy: Policy
    let totalCostCents: Int64?
    let feeCents: Int64
    let profitCents: Int64?
    let proceedsCents: Int64?
    let buyingFundsDeltaCents: Int64
    var incoming: [ShowCostLineAccounting]
    let outgoing: [ShowCostLineAccounting]

    func validate(receipt: ShowTransactionReceipt, saleReinvestmentPercent: Int) throws {
        guard incoming.count == receipt.incoming.count, outgoing.count == receipt.outgoing.count else {
            throw ShowBudgetFailure.invalidBook
        }
        // Journal replay separately checks the consumed costs against the stock
        // at the time of the transaction. Receipt math uses only those amounts.
        let amounts = try ShowTransactionMath.calculate(receipt.draft, saleReinvestmentPercent: saleReinvestmentPercent)
        var expected = try ShowTransactionMath.accounting(receipt.draft, amounts: amounts,
            outgoingCards: receipt.outgoing, costs: outgoing.map(\.totalCostCents))
        expected.incoming = zip(expected.incoming, receipt.incoming).map { cost, line in cost.replacingInventoryID(line.inventoryID) }
        guard self == expected else { throw ShowBudgetFailure.invalidBook }
    }
}

struct ShowInventoryCostAdjustment: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let inventoryID: UUID
    let quantity: Int
    let previousCostCents: Int64?
    let totalCostCents: Int64?
    let recordedAt: Date

    func validate() throws {
        guard (1...ShowBudgetBook.maximumQuantity).contains(quantity),
              previousCostCents.map(ShowBudgetMoney.isValid) ?? true,
              totalCostCents.map(ShowBudgetMoney.isValid) ?? true,
              previousCostCents != totalCostCents, recordedAt.timeIntervalSince1970.isFinite else {
            throw ShowTransactionFailure.invalidCost
        }
    }
}

struct ShowProfitSummary: Equatable, Sendable {
    let salesCents: Int64
    let sellingFeesCents: Int64
    let soldCostCents: Int64
    /// Includes known sale profits and realized trade cash profits.
    let knownProfitCents: Int64
    let tradeCashProfitCents: Int64
    let unknownCostQuantity: Int
    let unknownCostLineCount: Int
    let uncostedSaleCount: Int
    let incompleteTransactionCount: Int
    var uncostedTradeCount: Int = 0
    var isComplete: Bool { incompleteTransactionCount == 0 && uncostedSaleCount == 0 && uncostedTradeCount == 0 }
}

extension ShowTransactionMath {
    static func preview(_ draft: ShowTransactionDraft, inventory: [ShowInventoryItem],
                        saleReinvestmentPercent: Int = 65) throws -> ShowTransactionAccounting {
        let amounts = try calculate(draft, saleReinvestmentPercent: saleReinvestmentPercent)
        guard Set(inventory.map(\.id)).count == inventory.count else { throw ShowTransactionFailure.invalidInventory }
        var remaining = Dictionary(uniqueKeysWithValues: inventory.map { ($0.id, $0) })
        var outgoingCards: [ShowTransactionCardLine] = []
        var costs: [Int64?] = []
        let usesLocatedOutgoing = draft.usesLocatedOutgoing
        for row in draft.outgoing {
            let location = row.resolvedLocation(fallback: draft.location)
            guard var item = remaining[row.inventoryID], item.quantity(in: location) >= row.quantity else {
                throw ShowTransactionFailure.insufficientStock
            }
            let cost = try ShowCostBasisMath.consumedCost(totalCostCents: item.remainingCostCents,
                quantity: item.quantity, consumedQuantity: row.quantity)
            costs.append(cost)
            outgoingCards.append(.init(inventoryID: item.id, card: item.card, quantity: row.quantity,
                                       inventoryLocation: usesLocatedOutgoing ? location : nil))
            // A lot has one cost pool. Repeated lines consume that pool in
            // saved order so no two locations claim the same remainder cent.
            item.changeQuantity(by: -row.quantity, in: location)
            if let cost { item.remainingCostCents = item.remainingCostCents.map { $0 - cost } }
            remaining[row.inventoryID] = item
        }
        return try accounting(draft, amounts: amounts, outgoingCards: outgoingCards, costs: costs)
    }

    fileprivate static func accounting(_ draft: ShowTransactionDraft, amounts: ShowTransactionAmounts,
                                      outgoingCards: [ShowTransactionCardLine], costs: [Int64?]) throws -> ShowTransactionAccounting {
        guard costs.count == draft.outgoing.count, outgoingCards.count == costs.count,
              costs.allSatisfy({ $0.map(ShowBudgetMoney.isValid) ?? true }) else { throw ShowTransactionFailure.invalidCost }
        let outgoingCost = try sumKnown(costs)
        let incomingCost: Int64?
        let profit: Int64?
        if draft.kind == .purchase {
            incomingCost = amounts.paidCents; profit = nil
        } else if draft.kind == .sale {
            incomingCost = nil
            profit = outgoingCost.map { amounts.receivedCents - draft.feeCents - $0 }
        } else {
            let trade = try ShowCostBasisMath.carriedTradeCost(outgoingCostCents: outgoingCost,
                paidCents: amounts.paidCents, receivedCents: amounts.receivedCents)
            incomingCost = trade.incomingCostCents; profit = trade.profitCents
        }
        let incomingCosts = draft.incoming.isEmpty ? [] : try ShowCostBasisMath.incomingCosts(draft.incoming, totalCostCents: incomingCost)
        let incoming = zip(draft.incoming, incomingCosts).map { row, cost in
            ShowCostLineAccounting(inventoryID: row.id, quantity: row.quantity, totalCostCents: cost,
                                  proceedsCents: nil, feeCents: nil, profitCents: nil)
        }
        var proceeds: [Int64]? = nil, fees: [Int64]? = nil
        if draft.kind == .sale {
            if draft.outgoing.contains(where: { $0.allocatedProceedsCents != nil }) {
                guard draft.outgoing.allSatisfy({ $0.allocatedProceedsCents != nil }),
                      try sumKnown(draft.outgoing.map(\.allocatedProceedsCents)) == amounts.receivedCents else {
                    throw ShowTransactionFailure.invalidDraft
                }
                proceeds = draft.outgoing.compactMap(\.allocatedProceedsCents)
            } else if outgoingCards.count == 1 { proceeds = [amounts.receivedCents] }
            else if amounts.receivedCents == 0 { proceeds = outgoingCards.map { _ in 0 } }
            else { proceeds = ShowSaleMath.allocations(outgoingCards, receivedCents: amounts.receivedCents)?.map(\.receivedCents) }
            if let proceeds {
                fees = try ShowCostBasisMath.allocate(totalCents: draft.feeCents,
                    keys: outgoingCards.map { $0.selectionKey().transactionOrderKey }, weights: proceeds.map { Decimal($0) })
            } else if draft.feeCents == 0 {
                fees = outgoingCards.map { _ in 0 }
            }
        }
        let outgoing = draft.outgoing.indices.map { index in
            let received = proceeds?[index], fee = fees?[index], cost = costs[index]
            let lineProfit: Int64?
            if let received, let fee, let cost { lineProfit = received - fee - cost }
            else { lineProfit = nil }
            return ShowCostLineAccounting(inventoryID: draft.outgoing[index].inventoryID,
                quantity: draft.outgoing[index].quantity, totalCostCents: cost,
                proceedsCents: received, feeCents: fee, profitCents: lineProfit)
        }
        return ShowTransactionAccounting(policy: .carryForwardV1,
            totalCostCents: draft.kind == .purchase ? incomingCost : outgoingCost,
            feeCents: draft.feeCents, profitCents: profit,
            proceedsCents: draft.kind == .purchase ? nil : amounts.receivedCents,
            buyingFundsDeltaCents: amounts.reinvestedCents - amounts.paidCents - draft.feeCents,
            incoming: incoming, outgoing: outgoing)
    }

    /// Repeated locations for a split lot share a single journal transition.
    /// Replay and live recording use the same ordered per-location math.
    static func outgoingStockChanges(_ draft: ShowTransactionDraft, accounting: ShowTransactionAccounting?,
                                     inventory: [UUID: ShowCostStockState], restoring: Bool = false) throws -> [ShowCostStockChange] {
        guard accounting.map({ $0.outgoing.count == draft.outgoing.count }) ?? restoring else {
            throw ShowBudgetFailure.invalidBook
        }
        var before: [ShowCostStockState] = []
        var after: [UUID: ShowCostStockState] = [:]
        for (index, row) in draft.outgoing.enumerated() {
            guard (1...ShowBudgetBook.maximumQuantity).contains(row.quantity) else { throw ShowTransactionFailure.invalidDraft }
            let location = row.resolvedLocation(fallback: draft.location)
            guard let state = after[row.inventoryID] ?? inventory[row.inventoryID] else {
                throw ShowTransactionFailure.insufficientStock
            }
            if after[row.inventoryID] == nil { before.append(state) }
            let delta = restoring ? row.quantity : -row.quantity
            let quantity = state.quantity.addingReportingOverflow(delta)
            guard !quantity.overflow, quantity.partialValue <= ShowBudgetBook.maximumQuantity else {
                throw ShowBudgetFailure.arithmeticOverflow
            }
            guard restoring || state.quantity(in: location) >= row.quantity else {
                throw ShowTransactionFailure.insufficientStock
            }
            var cost: Int64?
            // Undo of a legacy unknown-cost sale cannot infer the cost of its
            // returned copies from a later price assigned to remaining stock.
            if let remaining = state.remainingCostCents, let consumed = accounting?.outgoing[index].totalCostCents {
                let sum = remaining.addingReportingOverflow(restoring ? consumed : -consumed)
                guard !sum.overflow, ShowBudgetMoney.isValid(sum.partialValue) else { throw ShowBudgetFailure.arithmeticOverflow }
                cost = sum.partialValue
            }
            after[row.inventoryID] = state.changing(to: quantity.partialValue, cost: cost, in: location)
        }
        return before.compactMap { state in after[state.id].map { .init(before: state, after: $0) } }
    }

    private static func sumKnown(_ values: [Int64?]) throws -> Int64? {
        guard values.allSatisfy({ $0 != nil }) else { return nil }
        var total: Int64 = 0
        for case let value? in values {
            guard ShowBudgetMoney.isValid(value) else { throw ShowTransactionFailure.invalidCost }
            let result = total.addingReportingOverflow(value)
            guard !result.overflow, ShowBudgetMoney.isValid(result.partialValue) else { throw ShowBudgetFailure.arithmeticOverflow }
            total = result.partialValue
        }
        return total
    }
}

struct ShowCostStockState: Codable, Equatable, Identifiable, Sendable, ShowLocatedStock {
    let id: UUID
    var quantity: Int
    var remainingCostCents: Int64?
    var binderQuantity: Int?
    var websiteQuantities: [String: Int]?

    init(_ item: ShowInventoryItem) {
        binderQuantity = item.binderQuantity
        websiteQuantities = item.websiteQuantities
        id = item.id; quantity = item.quantity; remainingCostCents = item.remainingCostCents
    }
    init(id: UUID, quantity: Int, remainingCostCents: Int64?, binderQuantity: Int? = nil) {
        self.binderQuantity = binderQuantity == 0 ? nil : binderQuantity
        self.id = id; self.quantity = quantity; self.remainingCostCents = remainingCostCents
    }
    init(id: UUID, quantity: Int, remainingCostCents: Int64?, location: ShowInventoryLocation) {
        self.init(id: id, quantity: quantity, remainingCostCents: remainingCostCents)
        restrict(to: location, quantity: quantity)
    }
    func changing(to quantity: Int, cost: Int64?, in location: ShowInventoryLocation) -> Self {
        var next = self
        next.changeQuantity(by: quantity - self.quantity, in: location)
        next.remainingCostCents = cost
        return next
    }
    func clearing(_ location: ShowInventoryLocation) throws -> Self {
        let count = quantity(in: location)
        let consumed = try allocatedCost(remainingCostCents, in: location)
        let cost = remainingCostCents.flatMap { total in consumed.map { total - $0 } }
        return changing(to: quantity - count, cost: cost, in: location)
    }

    func deleting(_ selections: [ShowCostLedgerMutation.Deletion]) throws -> Self {
        var next = self
        var locations = Set<ShowInventoryLocation>()
        for selection in selections {
            let location = selection.location
            let available = quantity(in: location)
            guard selection.lotID == id, locations.insert(location).inserted,
                  available == selection.expectedAvailable, selection.quantity > 0, selection.quantity <= available else {
                throw ShowTransactionFailure.insufficientStock
            }
            // Price each selected group against the same original lot, including its share of remainder cents.
            let cost = try allocatedCost(remainingCostCents, in: location)
            let removed = try ShowCostBasisMath.consumedCost(totalCostCents: cost, quantity: available,
                consumedQuantity: selection.quantity)
            if let remaining = next.remainingCostCents, let removed { next.remainingCostCents = remaining - removed }
            next.changeQuantity(by: -selection.quantity, in: location)
        }
        return next
    }

    func validate() throws {
        guard (0...ShowBudgetBook.maximumQuantity).contains(quantity),
              hasValidAllocations,
              remainingCostCents.map(ShowBudgetMoney.isValid) ?? true,
              quantity != 0 || remainingCostCents == nil || remainingCostCents == 0 else {
            throw ShowTransactionFailure.invalidInventory
        }
    }
}

struct ShowCostStockChange: Codable, Equatable, Sendable {
    let before: ShowCostStockState?
    let after: ShowCostStockState

    var changesQuantity: Bool { before?.quantity != after.quantity }
    func changesQuantity(in location: ShowInventoryLocation) -> Bool {
        (before?.quantity(in: location) ?? 0) != after.quantity(in: location)
    }
}

/// Each stock/cost command has one checked before/after mutation. This allows
/// validation of consumed costs against the lot at recording, including edits
/// and out-of-order Undo, without reconstructing historical unknown costs.
struct ShowCostLedgerMutation: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case record, undo, adjustment, reconciliation, listAddition, rescan, move, clear, deletion
        var resetsInventory: Bool { self == .rescan || self == .clear }
    }
    struct Deletion: Codable, Equatable, Sendable {
        let lotID: UUID
        let location: ShowInventoryLocation
        let quantity: Int
        let expectedAvailable: Int
    }
    let kind: Kind
    let operationID: UUID
    let recordedAt: Date
    let changes: [ShowCostStockChange]
    var finishedScan: ShowInventoryScanCompletion? = nil
    var scanSource: ShowInventoryScanSnapshot? = nil
    var baselineCountAtRescan: Int? = nil
    var confirmedRescanSKUs: [UUID: String]? = nil
    var observedRescanSKUs: [UUID: String]? = nil
    var deletions: [Deletion]? = nil

    var physicalLocation: ShowInventoryLocation? = nil
    var location: ShowInventoryLocation {
        get { physicalLocation ?? .legacyDefault }
        set { physicalLocation = newValue == .legacyDefault ? nil : newValue }
    }


    static func capturing(kind: Kind, operationID: UUID, recordedAt: Date, itemIDs: [UUID],
                          before: [ShowInventoryItem], after: [ShowInventoryItem]) throws -> Self {
        let old = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0) })
        let new = Dictionary(uniqueKeysWithValues: after.map { ($0.id, $0) })
        let changes = try itemIDs.map { id -> ShowCostStockChange in
            guard let item = new[id] else { throw ShowBudgetFailure.invalidBook }
            return .init(before: old[id].map(ShowCostStockState.init), after: .init(item))
        }
        return .init(kind: kind, operationID: operationID, recordedAt: recordedAt, changes: changes)
    }
}

extension ShowBudgetBook {
    var usesLocatedOutgoing: Bool {
        transactions.contains { $0.draft.usesLocatedOutgoing || $0.outgoing.contains { $0.inventoryLocation != nil } }
    }

    func validateCostLedger() throws {
        guard costLedgerBaseline.count <= Self.maximumInventoryItems, costMutations.count <= Self.maximumCostMutations else {
            throw ShowBudgetFailure.capacityExceeded
        }
        guard Set(costLedgerBaseline.map(\.id)).count == costLedgerBaseline.count,
              Set(legacyTransactionIDs).count == legacyTransactionIDs.count,
              Set(legacyReversedTransactionIDs).count == legacyReversedTransactionIDs.count else {
            throw ShowBudgetFailure.duplicateIdentity
        }
        let legacy = Set(legacyTransactionIDs), legacyReversed = Set(legacyReversedTransactionIDs)
        let stock = Dictionary(uniqueKeysWithValues: inventory.map { ($0.id, $0) })
        let receipts = Dictionary(uniqueKeysWithValues: transactions.map { ($0.id, $0) })
        let adjustments = Dictionary(uniqueKeysWithValues: costAdjustments.map { ($0.id, $0) })
        let reconciliations = Dictionary(uniqueKeysWithValues: inventoryReconciliations.map { ($0.id, $0) })
        let listAdditions = Dictionary(uniqueKeysWithValues: inventoryListAdditions.map { ($0.id, $0) })
        let reinvestmentPercents = Dictionary(uniqueKeysWithValues: shows.flatMap(\.entries).compactMap { entry in
            entry.transactionID.map { ($0, entry.reinvestmentPercent) }
        })
        guard legacy.isSubset(of: Set(receipts.keys)), legacyReversed.isSubset(of: legacy),
              legacyReversed.allSatisfy({ receipts[$0]?.reversedAt != nil }) else { throw ShowBudgetFailure.invalidBook }
        for receipt in transactions {
            guard (receipt.accounting == nil) == legacy.contains(receipt.id) else { throw ShowBudgetFailure.invalidBook }
        }
        var states: [UUID: ShowCostStockState] = [:]
        for state in costLedgerBaseline {
            try state.validate()
            guard let item = stock[state.id], state.remainingCostCents == nil,
                  item.acquiredByReconciliationID == nil, item.acquiredByListAdditionID == nil, item.acquiredByRescanID == nil,
                  item.acquiredByTransactionID.map({ legacy.contains($0) }) ?? true else { throw ShowBudgetFailure.invalidBook }
            states[state.id] = state
        }
        let baselinePositions = Dictionary(uniqueKeysWithValues: costLedgerBaseline.enumerated().map { ($0.element.id, $0.offset) })
        let baselineIDs = Set(baselinePositions.keys)
        guard inventory.allSatisfy({ item in
            let needsBaseline = item.acquiredByReconciliationID == nil && item.acquiredByListAdditionID == nil && item.acquiredByRescanID == nil &&
                (item.acquiredByTransactionID.map({ legacy.contains($0) }) ?? true)
            return baselineIDs.contains(item.id) == needsBaseline
        }) else { throw ShowBudgetFailure.invalidBook }
        var recorded = Set<UUID>(), undone = Set<UUID>(), adjusted = Set<UUID>()
        var reconciled = Set<UUID>(), reconciliationOrder: [UUID] = []
        var addedLists = Set<UUID>(), additionOrder: [UUID] = []
        var recordPositions = Dictionary(uniqueKeysWithValues: legacy.map { ($0, -1) })
        var websiteUndoBoundaries: [ShowInventoryLocation?: ShowWebsiteUndoBoundary] = [:]
        var scopedSourceRows: [ShowInventoryLocation: [ShowInventorySeed]] = [:]
        var scopedOperations: [ShowInventoryLocation: Set<UUID>] = [:]
        var previousSourceRows = try initialWebsiteSourceRows()
        var legacyLocalOverlap: [UUID: Int] = [:]
        var latestRescans: [ShowInventoryLocation: UUID] = [:]
        for mutation in costMutations where mutation.kind.resetsInventory {
            latestRescans[mutation.location] = mutation.kind == .rescan ? mutation.operationID : nil
        }
        for location in stockLocations {
            if let report = rescanTagReport(in: location), report.rescanID != latestRescans[location] {
                throw ShowBudgetFailure.invalidBook
            }
        }
        var confirmedByLot: [UUID: String] = [:]
        var observedByLot: [UUID: String] = [:]
        var confirmedPositions: [UUID: Int] = [:]
        var rescans = Set<UUID>()
        var rescanListIDs = Set<UUID>()
        var lastRescanPositions: [ShowInventoryLocation: Int] = [:]
        var moves = Set<UUID>()
        var clears = Set<UUID>()
        var deletionIDs = Set<UUID>()
        var activeReceipts = legacy.subtracting(legacyReversed)
        for (mutationIndex, mutation) in costMutations.enumerated() {
            let scanAddition = mutation.kind == .listAddition && listAdditions[mutation.operationID]?.source == .showScan
            let inventoryChange = mutation.kind == .reconciliation || mutation.kind == .deletion || mutation.kind.resetsInventory || scanAddition
            let maximumChanges = inventoryChange ? Self.maximumInventoryItems : Self.maximumTransactionCards * 2
            guard mutation.recordedAt.timeIntervalSince1970.isFinite,
                  (mutation.kind == .deletion) == (mutation.deletions != nil),
                  mutation.kind == .rescan || (mutation.scanSource == nil && mutation.baselineCountAtRescan == nil),
                  (mutation.confirmedRescanSKUs == nil && mutation.observedRescanSKUs == nil) || (mutation.kind == .rescan && mutation.scanSource?.matchingPolicy == .skuAware),
                  mutation.kind == .rescan || mutation.kind == .listAddition || mutation.finishedScan == nil,
                  mutation.baselineCountAtRescan.map({ (0...costLedgerBaseline.count).contains($0) }) ?? true,
                  mutation.changes.count <= maximumChanges,
                  Set(mutation.changes.map { $0.after.id }).count == mutation.changes.count else {
                throw ShowBudgetFailure.invalidBook
            }
            for change in mutation.changes {
                try change.after.validate()
                if let before = change.before { try before.validate() }
                guard change.before?.id == nil || change.before?.id == change.after.id,
                      states[change.after.id] == change.before else { throw ShowBudgetFailure.invalidBook }
            }
            let expected: [ShowCostStockChange]
            switch mutation.kind {
            case .listAddition:
                guard addedLists.insert(mutation.operationID).inserted,
                      let addition = listAdditions[mutation.operationID], addition.recordedAt == mutation.recordedAt,
                      addition.location == mutation.location else {
                    throw ShowBudgetFailure.invalidBook
                }
                if let finished = mutation.finishedScan {
                    guard addition.source == .showScan else { throw ShowBudgetFailure.invalidBook }
                    try finished.validate(rowCount: addition.rows.count, copies: addition.rows.reduce(0) { $0 + $1.quantity })
                    guard finished.tags == ShowInventoryFinishedTagCounts(addition: addition) else {
                        throw ShowBudgetFailure.invalidBook
                    }
                }
                expected = addition.rows.map { row in
                    .init(before: nil, after: .init(id: row.inventoryID, quantity: row.quantity, remainingCostCents: nil,
                        location: addition.location))
                }
                additionOrder.append(addition.id)
            case .record:
                guard !legacy.contains(mutation.operationID), recorded.insert(mutation.operationID).inserted,
                      let receipt = receipts[mutation.operationID], receipt.recordedAt == mutation.recordedAt, receipt.draft.location == mutation.location,
                      let accounting = receipt.accounting, let reinvestmentPercent = reinvestmentPercents[receipt.id] else {
                    throw ShowBudgetFailure.invalidBook
                }
                // Only inventory that existed at this point can supply a cost.
                var visitedLots: Set<UUID> = []
                let beforeStock = try receipt.outgoing.compactMap { line -> ShowInventoryItem? in
                    guard visitedLots.insert(line.inventoryID).inserted else { return nil }
                    guard let state = states[line.inventoryID], let item = stock[line.inventoryID] else {
                        throw ShowBudgetFailure.invalidBook
                    }
                    if let acquisition = item.acquiredByTransactionID {
                        guard activeReceipts.contains(acquisition) else { throw ShowBudgetFailure.invalidBook }
                    }
                    var prior = item
                    prior.recountedSKU = confirmedByLot[item.id]
                    prior.observedRescanSKU = observedByLot[item.id]
                    prior.restore(state)
                    return prior
                }
                var calculated = try ShowTransactionMath.preview(receipt.draft, inventory: beforeStock,
                    saleReinvestmentPercent: reinvestmentPercent)
                calculated.incoming = zip(calculated.incoming, receipt.incoming).map { cost, line in
                    cost.replacingInventoryID(line.inventoryID)
                }
                guard accounting == calculated else { throw ShowBudgetFailure.invalidBook }
                var changes = try ShowTransactionMath.outgoingStockChanges(receipt.draft, accounting: accounting, inventory: states)
                for (index, line) in receipt.incoming.enumerated() {
                    guard states[line.inventoryID] == nil else { throw ShowBudgetFailure.invalidBook }
                    let destination = receipt.draft.incoming[index].inventoryLocation ?? receipt.draft.location
                    changes.append(.init(before: nil, after: .init(id: line.inventoryID,
                        quantity: line.quantity, remainingCostCents: accounting.incoming[index].totalCostCents,
                        location: destination)))
                }
                expected = changes
                activeReceipts.insert(receipt.id)
                recordPositions[receipt.id] = mutationIndex
            case .undo:
                guard undone.insert(mutation.operationID).inserted, activeReceipts.contains(mutation.operationID),
                      let receipt = receipts[mutation.operationID], receipt.reversedAt == mutation.recordedAt, receipt.draft.location == mutation.location else {
                    throw ShowBudgetFailure.invalidBook
                }
                func effectiveCard(_ line: ShowTransactionCardLine) -> CardCandidate {
                    var card = line.card
                    if let sku = confirmedByLot[line.inventoryID] { card.identity.skuID = sku }
                    return card
                }
                guard let recordedPosition = recordPositions[receipt.id],
                      receipt.draft.stockLocations.allSatisfy({ (lastRescanPositions[$0] ?? -1) <= recordedPosition }),
                      receipt.locatedStockLines.allSatisfy({ line, location in
                          guard let item = stock[line.inventoryID] else { return false }
                          let card = effectiveCard(line)
                          let managedLocation = item.acquiredByReconciliationID.flatMap { reconciliations[$0]?.scope }
                          return (confirmedPositions[item.id] ?? -1) <= recordedPosition &&
                            websiteUndoBoundaries[nil]?.preventsUndo(of: line, card: card,
                                isManaged: !item.isLocalAcquisition, after: recordedPosition) != true &&
                            websiteUndoBoundaries[location]?.preventsUndo(of: line, card: card,
                                isManaged: managedLocation == location, after: recordedPosition) != true
                      }) else {
                    throw ShowBudgetFailure.invalidBook
                }
                var changes: [ShowCostStockChange] = []
                for (index, line) in receipt.incoming.enumerated() {
                    let destination = receipt.draft.incoming[index].inventoryLocation ?? receipt.draft.location
                    guard let before = states[line.inventoryID], before.quantity == line.quantity,
                          before.quantity(in: destination) == line.quantity else {
                        throw ShowBudgetFailure.invalidBook
                    }
                    changes.append(.init(before: before, after: .init(id: line.inventoryID,
                        quantity: 0, remainingCostCents: before.remainingCostCents == nil ? nil : 0)))
                }
                changes += try ShowTransactionMath.outgoingStockChanges(receipt.draft, accounting: receipt.accounting,
                    inventory: states, restoring: true)
                expected = changes
                activeReceipts.remove(receipt.id)
            case .adjustment:
                guard adjusted.insert(mutation.operationID).inserted,
                      let adjustment = adjustments[mutation.operationID], adjustment.recordedAt == mutation.recordedAt,
                      let before = states[adjustment.inventoryID], before.quantity == adjustment.quantity,
                      before.remainingCostCents == adjustment.previousCostCents else { throw ShowBudgetFailure.invalidBook }
                expected = [.init(before: before, after: before.changing(to: before.quantity, cost: adjustment.totalCostCents, in: mutation.location))]
            case .move:
                guard moves.count < Self.maximumInventoryMoves else { throw ShowBudgetFailure.capacityExceeded }
                guard moves.insert(mutation.operationID).inserted, mutation.changes.count == 1,
                      let change = mutation.changes.first, let before = change.before,
                      before.quantity == change.after.quantity,
                      before.remainingCostCents == change.after.remainingCostCents,
                      change.after.quantity(in: mutation.location) > before.quantity(in: mutation.location),
                      before.allocatedLocations.union(change.after.allocatedLocations).filter({ change.changesQuantity(in: $0) }).count == 2 else {
                    throw ShowBudgetFailure.invalidBook
                }
                expected = [change]
            case .deletion:
                guard version >= 11, mutation.physicalLocation == nil, deletionIDs.insert(mutation.operationID).inserted,
                      let selections = mutation.deletions, !selections.isEmpty else { throw ShowBudgetFailure.invalidBook }
                let byLot = Dictionary(grouping: selections, by: \.lotID)
                guard byLot.count == mutation.changes.count else { throw ShowBudgetFailure.invalidBook }
                expected = try mutation.changes.map { change in
                    guard let before = change.before, let selected = byLot[before.id] else { throw ShowBudgetFailure.invalidBook }
                    return .init(before: before, after: try before.deleting(selected))
                }
            case .clear:
                guard version >= 10, clears.insert(mutation.operationID).inserted,
                      !mutation.changes.isEmpty,
                      Set(mutation.changes.map { $0.after.id }) == Set(states.values.lazy.filter { $0.quantity(in: mutation.location) > 0 }.map(\.id))
                else { throw ShowBudgetFailure.invalidBook }
                expected = try mutation.changes.map { change in
                    guard let before = change.before else { throw ShowBudgetFailure.invalidBook }
                    return .init(before: before, after: try before.clearing(mutation.location))
                }
                lastRescanPositions[mutation.location] = mutationIndex
            case .rescan:
                guard mutation.scanSource?.location.map({ $0 == mutation.location }) ?? true,
                      mutation.scanSource?.decisions == nil || mutation.finishedScan != nil,
                      rescans.insert(mutation.operationID).inserted,
                      rescanListIDs.insert(mutation.scanSource?.listID ?? mutation.operationID).inserted else {
                    throw ShowBudgetFailure.invalidBook
                }
                try mutation.scanSource?.validate()
                if let source = mutation.scanSource, source.matchingPolicy == .skuAware {
                    guard let cutoff = mutation.baselineCountAtRescan else { throw ShowBudgetFailure.invalidBook }
                    let before = try states.values.compactMap { state -> ShowInventoryItem? in
                        guard state.quantity(in: mutation.location) > 0,
                              baselinePositions[state.id].map({ $0 < cutoff }) ?? true else { return nil }
                        guard var item = stock[state.id] else { throw ShowBudgetFailure.invalidBook }
                        item.restore(state)
                        item.recountedSKU = confirmedByLot[item.id]
                        item.observedRescanSKU = observedByLot[item.id]
                        return item
                    }
                    let matching = ShowRescanMatching(scanned: source.rows, inventory: before)
                    var plan = matching.plan(scanned: source.rows, inventory: before, location: mutation.location)
                    try plan.apply(source.decisions ?? [:], in: mutation.location)
                    let changes = Dictionary(uniqueKeysWithValues: mutation.changes.map { ($0.after.id, $0) })
                    let additions = mutation.changes.filter { $0.before == nil }
                    guard plan.confirmations == (mutation.confirmedRescanSKUs ?? [:]),
                          plan.observations == (mutation.observedRescanSKUs ?? [:]),
                          plan.additions.count == additions.count,
                          plan.retained.allSatisfy({ retained in
                              let after = changes[retained.lot.id]?.after.quantity(in: mutation.location)
                                  ?? retained.lot.quantity(in: mutation.location)
                              return after == retained.quantity
                          }),
                          zip(plan.additions, additions).allSatisfy({ row, change in
                              stock[change.after.id]?.card == row.card && change.after.quantity == row.quantity
                          }) else { throw ShowBudgetFailure.invalidBook }
                    for (id, sku) in plan.confirmations { confirmedByLot[id] = sku; confirmedPositions[id] = mutationIndex }
                    for (id, sku) in plan.observations { observedByLot[id] = sku }
                }
                var availableLots = states.values.filter { $0.quantity(in: mutation.location) > 0 }.count
                expected = try mutation.changes.map { change in
                    guard let item = stock[change.after.id] else { throw ShowBudgetFailure.invalidBook }
                    if let before = change.before {
                        guard change.after.quantity < before.quantity,
                              change.after == before.changing(to: change.after.quantity, cost: change.after.remainingCostCents, in: mutation.location) else { throw ShowBudgetFailure.invalidBook }
                        let consumed = try ShowCostBasisMath.consumedCost(totalCostCents: before.remainingCostCents,
                            quantity: before.quantity, consumedQuantity: before.quantity - change.after.quantity)
                        let cost = before.remainingCostCents.flatMap { original in consumed.map { original - $0 } }
                        guard cost == change.after.remainingCostCents else { throw ShowBudgetFailure.invalidBook }
                        if change.after.quantity(in: mutation.location) == 0 { availableLots -= 1 }
                    } else {
                        guard item.acquiredByRescanID == mutation.operationID, item.acquiredAt == mutation.recordedAt,
                              change.after.quantity > 0, change.after.quantity(in: mutation.location) == change.after.quantity,
                              change.after.remainingCostCents == nil else {
                            throw ShowBudgetFailure.invalidBook
                        }
                        availableLots += 1
                    }
                    return change
                }
                guard availableLots > 0 else { throw ShowBudgetFailure.invalidBook }
                lastRescanPositions[mutation.location] = mutationIndex
            case .reconciliation:
                guard reconciled.insert(mutation.operationID).inserted,
                      let event = reconciliations[mutation.operationID], event.recordedAt == mutation.recordedAt,
                      event.location == mutation.location else { throw ShowBudgetFailure.invalidBook }
                // Only lots that exist at this journal position participate;
                // future purchases/import additions cannot influence the plan.
                let beforeInventory = try states.keys.sorted(by: { $0.uuidString < $1.uuidString }).map { id -> ShowInventoryItem in
                    guard var item = stock[id], let state = states[id] else { throw ShowBudgetFailure.invalidBook }
                    item.restore(state)
                    item.recountedSKU = confirmedByLot[item.id]
                    item.observedRescanSKU = observedByLot[item.id]
                    return item
                }
                let plan = try ShowInventoryReconciliationMath.plan(event, inventory: beforeInventory,
                    previousSourceRows: event.scope.map { scopedSourceRows[$0] ?? [] } ?? previousSourceRows,
                    legacyLocalOverlap: event.scope == nil ? legacyLocalOverlap : [:],
                    scopedOperations: event.scope.flatMap { scopedOperations[$0] } ?? [])
                let planned = Dictionary(uniqueKeysWithValues: plan.inventory.map { ($0.id, $0) })
                for id in event.createdInventoryIDs {
                    guard var durable = stock[id], let initial = planned[id] else { throw ShowBudgetFailure.invalidBook }
                    durable.restore(ShowCostStockState(initial))
                    durable.recountedSKU = confirmedByLot[id]
                    durable.observedRescanSKU = observedByLot[id]
                    guard durable == initial else { throw ShowBudgetFailure.invalidBook }
                }
                expected = try ShowCostLedgerMutation.capturing(kind: .reconciliation, operationID: event.id,
                    recordedAt: event.recordedAt, itemIDs: plan.changedIDs, before: beforeInventory,
                    after: plan.inventory).changes
                for id in plan.changedIDs {
                    guard let item = planned[id] else { throw ShowBudgetFailure.invalidBook }
                    websiteUndoBoundaries[event.scope, default: .init(scoped: event.scope != nil)].record(id: id, card: item.recountCard,
                        mode: event.effectiveMode, position: mutationIndex)
                }
                if let scope = event.scope {
                    scopedSourceRows[scope] = event.sourceRows
                    scopedOperations[scope, default: []].insert(event.id)
                } else {
                    previousSourceRows = event.sourceRows
                    legacyLocalOverlap = event.mode == nil ? Dictionary(uniqueKeysWithValues:
                        plan.inventory.filter { $0.isLocalAcquisition && $0.quantity > 0 }.map { ($0.id, $0.quantity) }) : [:]
                }
                reconciliationOrder.append(event.id)
            }
            guard mutation.changes == expected else { throw ShowBudgetFailure.invalidBook }
            if mutation.kind == .deletion { mutation.removeDeletedWebsiteCopies(from: &legacyLocalOverlap) }
            for change in mutation.changes { states[change.after.id] = change.after }
            if mutation.kind == .rescan {
                let report = rescanTagReport(in: mutation.location).flatMap { $0.rescanID == mutation.operationID ? $0 : nil }
                if report != nil || mutation.scanSource != nil || mutation.finishedScan != nil {
                    let reportedIDs = Set(report?.rows.map(\.inventoryID) ?? [])
                    let countedStates = states.filter { id, _ in
                        guard let index = baselinePositions[id] else { return true }
                        if let cutoff = mutation.baselineCountAtRescan { return index < cutoff }
                        // Old journals can receive a later append-only website seed.
                        // The report identifies counted lots when clock values tie.
                        guard let item = stock[id], item.sourceInventoryID != nil else { return true }
                        if item.acquiredAt == mutation.recordedAt, report != nil { return reportedIDs.contains(id) }
                        return item.acquiredAt <= mutation.recordedAt
                    }
                    .mapValues { state in
                        ShowCostStockState(id: state.id, quantity: state.quantity(in: mutation.location), remainingCostCents: nil)
                    }
                    try report?.validate(stock: countedStates)
                    if let decisions = mutation.scanSource?.decisions, let report {
                        guard report.rows.allSatisfy({ row in
                            (row.uncheckedCopies ?? 0) >= (decisions[row.inventoryID]?.stillOwned ?? 0)
                        }) else { throw ShowBudgetFailure.invalidBook }
                    }
                    if let source = mutation.scanSource, source.matchingPolicy == nil {
                        try source.validateHistoricalQuantities(stock: countedStates, lots: stock)
                    }
                    if let finished = mutation.finishedScan {
                        let kept = mutation.scanSource?.manuallyKept ?? 0
                        let copies = countedStates.values.reduce(0) { $0 + $1.quantity } - kept
                        try finished.validate(rowCount: mutation.scanSource?.rows.count, copies: copies)
                        if mutation.operationID == latestRescans[mutation.location] {
                            let expected = report.map { ShowInventoryFinishedTagCounts(report: $0, manuallyKept: kept) }
                                ?? .init(unchecked: copies)
                            guard finished.tags == expected else { throw ShowBudgetFailure.invalidBook }
                        }
                    }
                }
            }
        }
        let expectedRecorded = Set(transactions.map(\.id)).subtracting(legacy)
        let expectedUndone = Set(transactions.filter { $0.reversedAt != nil }.map(\.id)).subtracting(legacyReversed)
        if !deletionIDs.isEmpty, costMutations.contains(where: { $0.kind != .deletion && deletionIDs.contains($0.operationID) }) {
            throw ShowBudgetFailure.duplicateIdentity
        }
        guard recorded == expectedRecorded, undone == expectedUndone, adjusted == Set(adjustments.keys),
              reconciled == Set(reconciliations.keys), reconciliationOrder == inventoryReconciliations.map(\.id),
              addedLists == Set(listAdditions.keys), additionOrder == inventoryListAdditions.map(\.id),
              states.count == inventory.count,
              inventory.allSatisfy({ states[$0.id] == ShowCostStockState($0) && $0.recountedSKU == confirmedByLot[$0.id] &&
                  $0.observedRescanSKU == observedByLot[$0.id] }) else { throw ShowBudgetFailure.invalidBook }
        for location in stockLocations { try validateRetainedTagResults(in: location) }
    }

    private func validateRetainedTagResults(in location: ShowInventoryLocation) throws {
        guard let results = retainedInventoryTagResults(in: location) else { return }
        let lotIDs = Set(results.map(\.row.inventoryID))
        guard !results.isEmpty, results.count <= Self.maximumInventoryItems, lotIDs.count == results.count,
              let latestRescan = costMutations.lastIndex(where: { $0.kind.resetsInventory && $0.location == location }),
              costMutations[latestRescan].kind == .rescan
        else { throw ShowBudgetFailure.invalidBook }

        let rechecked = Set((rescanTagReport(in: location)?.rows ?? []).lazy.filter { $0.checkedQuantity > 0 }.map(\.inventoryID))
        guard lotIDs.isDisjoint(with: rechecked) else { throw ShowBudgetFailure.invalidBook }

        let operationIDs = Set(results.map(\.operationID))
        var origins: [UUID: Int] = [:]
        var lastChanges: [UUID: (position: Int, quantity: Int)] = [:]
        for (index, mutation) in costMutations.prefix(latestRescan + 1).enumerated() {
            if operationIDs.contains(mutation.operationID), mutation.location == location,
               mutation.kind == .rescan || mutation.kind == .listAddition {
                guard origins.updateValue(index, forKey: mutation.operationID) == nil else {
                    throw ShowBudgetFailure.invalidBook
                }
            }
            for change in mutation.changes where change.changesQuantity(in: location) && lotIDs.contains(change.after.id) {
                lastChanges[change.after.id] = (index, change.after.quantity(in: location))
            }
        }
        let baselines = Dictionary(uniqueKeysWithValues: costLedgerBaseline.enumerated().map { ($0.element.id, $0.offset) })
        let recordedLots = Dictionary(uniqueKeysWithValues: inventory.map { ($0.id, $0) })
        let additions = Dictionary(uniqueKeysWithValues: inventoryListAdditions.filter { operationIDs.contains($0.id) }
            .flatMap { $0.rows.map { ($0.inventoryID, $0) } })
        for result in results {
            let row = result.row
            let counts = 0...Self.maximumQuantity
            guard let originIndex = origins[result.operationID], originIndex < latestRescan,
                  counts.contains(row.keep), counts.contains(row.replace), counts.contains(row.review),
                  counts.contains(row.uncheckedCopies ?? 0), row.checkedQuantity > 0, row.marketReads != nil,
                  row.approvedTag.map(ShowRescanDetectedTag.supports) ?? true,
                  let item = recordedLots[row.inventoryID] else { throw ShowBudgetFailure.invalidBook }
            let origin = costMutations[originIndex]
            guard origin.recordedAt == result.recordedAt else { throw ShowBudgetFailure.invalidBook }
            let quantity: Int
            if let movement = lastChanges[row.inventoryID] {
                guard movement.position <= originIndex else { throw ShowBudgetFailure.invalidBook }
                quantity = movement.quantity
            } else if let baseline = baselines[row.inventoryID] {
                guard origin.baselineCountAtRescan.map({ baseline < $0 }) ?? (item.acquiredAt <= origin.recordedAt) else {
                    throw ShowBudgetFailure.invalidBook
                }
                quantity = costLedgerBaseline[baseline].quantity(in: location)
            } else {
                throw ShowBudgetFailure.invalidBook
            }
            guard quantity > 0, quantity == row.stockQuantity else { throw ShowBudgetFailure.invalidBook }
            if origin.kind == .listAddition {
                guard item.acquiredByListAdditionID == origin.operationID, additions[row.inventoryID]?.tagResult == row else {
                    throw ShowBudgetFailure.invalidBook
                }
            }
            try row.validateDetectedTags(quantity: quantity)
        }
    }

}
