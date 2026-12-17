import Foundation

enum ShowInventoryImportMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case merge, replace
    var id: Self { self }
    var title: String { self == .merge ? "Merge" : "Replace" }
}

/// The entire authoritative source is retained with the import operation. Its
/// source row identifiers describe provenance, not the identity of working lots.
struct ShowInventoryReconciliation: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let sourceLocationID: Int
    let snapshotID: Data
    let recordedAt: Date
    let sourceRows: [ShowInventorySeed]
    let createdInventoryIDs: [UUID]
    /// Missing on historical events, which replaced all working quantities.
    var mode: ShowInventoryImportMode? = nil
    /// Nil identifies the original combined website inventory, even when it had a placement preference.
    var scope: ShowInventoryLocation? = nil
    var physicalLocation: ShowInventoryLocation? = nil
    var location: ShowInventoryLocation {
        get { physicalLocation ?? .legacyDefault }
        set { physicalLocation = newValue == .legacyDefault ? nil : newValue }
    }
    var effectiveMode: ShowInventoryImportMode { mode ?? .replace }

    func validate() throws {
        guard scope.map({ $0 == location && mode != nil }) ?? true,
              sourceLocationID > 0, !snapshotID.isEmpty, snapshotID.count <= 4_096,
              recordedAt.timeIntervalSince1970.isFinite,
              createdInventoryIDs.count <= (mode == nil ? ShowBudgetBook.maximumInventorySeeds : ShowBudgetBook.maximumInventoryItems),
              Set(createdInventoryIDs).count == createdInventoryIDs.count else {
            throw ShowTransactionFailure.invalidInventory
        }
        try ShowInventoryReconciliationMath.validate(sourceRows)
    }
}

struct ShowInventoryReconciliationSummary: Equatable, Sendable {
    let addedQuantity: Int
    let removedQuantity: Int
    let unchangedSnapshot: Bool
    let totalQuantity: Int
}

/// A deterministic import plan is also used to validate the persisted journal.
/// Exact catalog identity includes game, product, SKU, printing, language, and
/// condition. Neither a source row ID nor CardCandidate.id is a stock identity.
enum ShowInventoryReconciliationMath {
    struct Plan {
        let inventory: [ShowInventoryItem]
        let changedIDs: [UUID]
        let summary: ShowInventoryReconciliationSummary
    }

    static func validate(_ seeds: [ShowInventorySeed]) throws {
        guard seeds.count <= ShowBudgetBook.maximumInventorySeeds else { throw ShowBudgetFailure.capacityExceeded }
        guard Set(seeds.map(\.sourceInventoryID)).count == seeds.count,
              seeds.allSatisfy({ $0.sourceInventoryID > 0 &&
                  (0...ShowBudgetBook.maximumQuantity).contains($0.quantity) && ShowTransactionMath.validCard($0.card) }) else {
            throw ShowTransactionFailure.invalidInventory
        }
    }

    static func totals(_ seeds: [ShowInventorySeed], key: (CardCandidate) -> CardIdentity = { $0.identity }) throws -> [CardIdentity: Int] {
        var result: [CardIdentity: Int] = [:]
        for seed in seeds { try add(seed.quantity, identity: key(seed.card), to: &result) }
        return result
    }

    /// A whole-lot recount can confirm a legacy product reference against a
    /// TCGplayer SKU. Keep the website's exact identity as the import key.
    private struct WebsiteIdentities {
        private var matchedLots: [UUID: CardIdentity] = [:]
        private var scopedWebsiteCards: [String: CardCandidate] = [:]

        init(seeds: [ShowInventorySeed], inventory: [ShowInventoryItem], scoped: Bool) {
            guard scoped || inventory.contains(where: { $0.recountedSKU != nil }) else { return }
            var bySKU: [String: CardCandidate] = [:]
            var ambiguous: Set<String> = []
            for seed in seeds {
                guard let sku = ShowInventoryCSVExport.storedSKU(for: seed.card) else { continue }
                if let prior = bySKU[sku], prior.identity != seed.card.identity { ambiguous.insert(sku) }
                else { bySKU[sku] = seed.card }
            }
            if scoped { scopedWebsiteCards = bySKU.filter { !ambiguous.contains($0.key) } }
            for item in inventory where scoped || item.recountedSKU != nil {
                guard let sku = ShowInventoryCSVExport.storedSKU(for: item.recountCard), !ambiguous.contains(sku),
                      let website = bySKU[sku], ShowInventoryReconciliationMath.confirmedVariantMatches(item, website: website, scoped: scoped) else { continue }
                matchedLots[item.id] = website.identity
            }
        }

        /// A product-prefix or SKU-format change in a later download is not new
        /// website stock. Use the same proven variant when measuring site growth.
        func previousIdentity(for card: CardCandidate) -> CardIdentity {
            guard let sku = ShowInventoryCSVExport.storedSKU(for: card), let current = scopedWebsiteCards[sku] else { return card.identity }
            let variant = LeftoverStockReconciliation.Identity(card.identity, purpose: .workingInventory)
            guard variant.isComplete, variant == LeftoverStockReconciliation.Identity(current.identity, purpose: .workingInventory) else { return card.identity }
            return current.identity
        }

        func identity(for item: ShowInventoryItem) -> CardIdentity { matchedLots[item.id] ?? item.recountCard.identity }
    }

    static func confirmedVariantMatches(_ item: ShowInventoryItem, website: CardCandidate, scoped: Bool = false) -> Bool {
        guard scoped || item.recountedSKU != nil, let sku = ShowInventoryCSVExport.storedSKU(for: item.recountCard),
              sku == ShowInventoryCSVExport.storedSKU(for: website) else { return false }
        let identity = LeftoverStockReconciliation.Identity(item.recountCard.identity, purpose: .workingInventory)
        return (!scoped || identity.isComplete) && identity == LeftoverStockReconciliation.Identity(website.identity, purpose: .workingInventory)
    }

    private static func totals(_ items: [ShowInventoryItem], identities: WebsiteIdentities) throws -> [CardIdentity: Int] {
        var result: [CardIdentity: Int] = [:]
        for item in items { try add(item.quantity, identity: identities.identity(for: item), to: &result) }
        return result
    }

    static func totalQuantity(_ inventory: [ShowInventoryItem], in location: ShowInventoryLocation? = nil) throws -> Int {
        try inventory.reduce(0) { total, item in try adding(total, location.map { item.quantity(in: $0) } ?? item.quantity) }
    }

    /// Foreign website lots and legacy combined stock can be adopted just like local
    /// purchases. Only acquisitions from this named website scope belong to its baseline.
    struct Scope {
        let location: ShowInventoryLocation
        let sourceOperations: Set<UUID>
        var pendingOperation: UUID?

        func manages(_ item: ShowInventoryItem) -> Bool {
            guard let origin = item.acquiredByReconciliationID else { return false }
            return origin == pendingOperation || sourceOperations.contains(origin)
        }

        func available(_ inventory: [ShowInventoryItem]) -> [ShowInventoryItem] {
            inventory.compactMap { item in
                let count = item.quantity(in: location)
                guard count > 0 else { return nil }
                var copy = item
                copy.restrict(to: location, quantity: count)
                return copy
            }
        }
    }

    private static func isAdoptable(_ item: ShowInventoryItem, scope: Scope?) -> Bool {
        if let scope { return !scope.manages(item) }
        return item.isLocalAcquisition
    }

    private struct Addition {
        let source: ShowInventorySeed
        let quantity: Int
        let adoptedFrom: UUID?
    }

    private struct Removal {
        let inventoryID: UUID
        let quantity: Int
    }

    private static func removals(desired: [CardIdentity: Int], inventory: [ShowInventoryItem],
                                 mode: ShowInventoryImportMode,
                                 legacyLocalOverlap: [UUID: Int], identities: WebsiteIdentities, scope: Scope?) throws -> [Removal] {
        let managed = managedInventory(inventory, mode: mode, legacyLocalOverlap: legacyLocalOverlap, scope: scope)
        let current = try totals(managed, identities: identities)
        var excess: [CardIdentity: Int] = [:]
        for (identity, count) in current { excess[identity] = max(0, count - (desired[identity] ?? 0)) }
        // Preserve known basis wherever possible. Unknown lots go first, then
        // newest acquisition, then UUID. Sold-out lots remain permanent history.
        let order = managed.filter { $0.quantity > 0 }.sorted {
            if ($0.remainingCostCents == nil) != ($1.remainingCostCents == nil) { return $0.remainingCostCents == nil }
            if $0.acquiredAt != $1.acquiredAt { return $0.acquiredAt > $1.acquiredAt }
            return $0.id.uuidString < $1.id.uuidString
        }
        var result: [Removal] = []
        for item in order {
            let identity = identities.identity(for: item)
            let quantity = min(item.quantity, excess[identity] ?? 0)
            guard quantity > 0 else { continue }
            result.append(.init(inventoryID: item.id, quantity: quantity))
            excess[identity, default: 0] -= quantity
        }
        return result
    }

    /// The same deterministic list supplies both reserved IDs and journal replay.
    /// Merge adopts matching local copies only when the website's complete
    /// count grew, never merely because a local sale reduced source stock.
    private static func additions(seeds: [ShowInventorySeed], inventory: [ShowInventoryItem],
                                  mode: ShowInventoryImportMode?,
                                  previousSourceRows: [ShowInventorySeed],
                                  legacyLocalOverlap: [UUID: Int], identities: WebsiteIdentities, scope: Scope?) throws -> [Addition] {
        let desired = try totals(seeds), previous = try totals(previousSourceRows, key: identities.previousIdentity(for:))
        let current = try totals(managedInventory(inventory, mode: mode ?? .replace, legacyLocalOverlap: legacyLocalOverlap, scope: scope),
                                 identities: identities)
        let removed: [UUID: Int]
        if mode != nil {
            removed = Dictionary(uniqueKeysWithValues: try removals(desired: desired, inventory: inventory,
                mode: mode ?? .replace, legacyLocalOverlap: legacyLocalOverlap, identities: identities, scope: scope).map { ($0.inventoryID, $0.quantity) })
        } else { removed = [:] }
        let local = Dictionary(grouping: inventory.filter { isAdoptable($0, scope: scope) && $0.quantity > 0 }, by: identities.identity(for:))
        var visited = Set<CardIdentity>(), result: [Addition] = []
        for source in seeds.sorted(by: { $0.sourceInventoryID < $1.sourceInventoryID }) {
            let identity = source.card.identity
            guard visited.insert(identity).inserted else { continue }
            var needed = max(0, (desired[identity] ?? 0) - (current[identity] ?? 0))
            let candidates = (local[identity] ?? []).sorted {
                $0.acquiredAt == $1.acquiredAt ? $0.id.uuidString < $1.id.uuidString : $0.acquiredAt < $1.acquiredAt
            }
            // Explicit Replace makes every surviving copy source-managed, so
            // a subsequent Merge cannot count a matching local lot twice.
            // Historical missing-mode events retain their exact old plan.
            var adoptable = mode == .merge ? min(needed, max(0, (desired[identity] ?? 0) - (previous[identity] ?? 0))) : 0
            for item in candidates {
                let overlap = mode == .merge ? overlapQuantity(item, legacyLocalOverlap) : 0
                var quantity = mode == .replace ? item.quantity - (removed[item.id] ?? 0) : max(0, overlap - (removed[item.id] ?? 0))
                if adoptable > 0 {
                    let additional = min(adoptable, item.quantity - overlap)
                    quantity += additional
                    adoptable -= additional; needed -= additional
                }
                guard quantity > 0 else { continue }
                result.append(.init(source: source, quantity: quantity, adoptedFrom: item.id))
            }
            while needed > 0 {
                let quantity = min(needed, ShowBudgetBook.maximumQuantity)
                result.append(.init(source: source, quantity: quantity, adoptedFrom: nil))
                needed -= quantity
            }
        }
        return result
    }

    static func newLotCount(seeds: [ShowInventorySeed], inventory: [ShowInventoryItem],
                            mode: ShowInventoryImportMode? = nil,
                            previousSourceRows: [ShowInventorySeed] = [],
                            legacyLocalOverlap: [UUID: Int] = [:], scope: Scope? = nil) throws -> Int {
        let available = scope?.available(inventory) ?? inventory
        return try additions(seeds: seeds, inventory: available, mode: mode, previousSourceRows: previousSourceRows,
            legacyLocalOverlap: legacyLocalOverlap, identities: WebsiteIdentities(seeds: seeds, inventory: available, scoped: scope != nil), scope: scope).count
    }

    static func plan(_ event: ShowInventoryReconciliation, inventory: [ShowInventoryItem],
                     previousSourceRows: [ShowInventorySeed] = [],
                     legacyLocalOverlap: [UUID: Int] = [:], scopedOperations: Set<UUID> = []) throws -> Plan {
        try event.validate()
        let scope = event.scope.map { Scope(location: $0, sourceOperations: scopedOperations) }
        let available = scope?.available(inventory) ?? inventory
        let mode = event.effectiveMode
        let identities = WebsiteIdentities(seeds: event.sourceRows, inventory: available, scoped: scope != nil)
        let desired = try totals(event.sourceRows)
        let additions = try additions(seeds: event.sourceRows, inventory: available, mode: event.mode,
            previousSourceRows: previousSourceRows, legacyLocalOverlap: legacyLocalOverlap, identities: identities, scope: scope)
        guard event.createdInventoryIDs.count == additions.count,
              event.createdInventoryIDs.count <= ShowBudgetBook.maximumInventoryItems - inventory.count,
              Set(event.createdInventoryIDs).isDisjoint(with: Set(inventory.map(\.id))) else {
            throw ShowTransactionFailure.invalidInventory
        }
        var result = inventory, changed: [UUID] = [], changedSet = Set<UUID>()
        let positions = Dictionary(uniqueKeysWithValues: result.indices.map { (result[$0].id, $0) })
        var removedQuantity = 0, addedQuantity = 0
        for removal in try removals(desired: desired, inventory: available, mode: mode,
                                    legacyLocalOverlap: legacyLocalOverlap, identities: identities, scope: scope) {
            guard let index = positions[removal.inventoryID] else { throw ShowTransactionFailure.invalidInventory }
            let item = result[index], count = removal.quantity
            guard event.scope.map({ item.quantity(in: $0) >= count }) ?? true else { throw ShowTransactionFailure.invalidInventory }
            let consumed = try ShowCostBasisMath.consumedCost(totalCostCents: item.remainingCostCents,
                quantity: item.quantity, consumedQuantity: count)
            _ = remove(count, from: &result[index], preferring: event.location)
            result[index].remainingCostCents = item.remainingCostCents.flatMap { cost in consumed.map { cost - $0 } }
            changed.append(item.id); changedSet.insert(item.id)
            removedQuantity = try adding(removedQuantity, count)
        }
        for (addition, id) in zip(additions, event.createdInventoryIDs) {
            var cost: Int64?
            var placement = [event.location: addition.quantity]
            if let origin = addition.adoptedFrom {
                guard let index = positions[origin], isAdoptable(result[index], scope: scope),
                      event.scope.map({ result[index].quantity(in: $0) >= addition.quantity }) ?? true,
                      identities.identity(for: result[index]) == addition.source.card.identity,
                      result[index].quantity >= addition.quantity else { throw ShowTransactionFailure.invalidInventory }
                let item = result[index]
                cost = try ShowCostBasisMath.consumedCost(totalCostCents: item.remainingCostCents,
                    quantity: item.quantity, consumedQuantity: addition.quantity)
                placement = remove(addition.quantity, from: &result[index], preferring: event.location)
                result[index].remainingCostCents = item.remainingCostCents.flatMap { original in cost.map { original - $0 } }
                if changedSet.insert(origin).inserted { changed.append(origin) }
            } else { addedQuantity = try adding(addedQuantity, addition.quantity) }
            var adopted = ShowInventoryItem(id: id, card: addition.source.card, quantity: addition.quantity,
                sourceInventoryID: addition.source.sourceInventoryID, sourceLocationID: event.sourceLocationID,
                acquiredAt: event.recordedAt, remainingCostCents: cost, acquiredByReconciliationID: event.id,
                adoptedFromInventoryID: addition.adoptedFrom)
            adopted.setAllocation(placement)
            result.append(adopted)
            changed.append(id)
        }
        var finalScope = scope
        finalScope?.pendingOperation = event.id
        let finalStock = finalScope?.available(result) ?? result
        let actual = try totals(managedInventory(finalStock, mode: mode, scope: finalScope), identities: identities).filter { $0.value != 0 }
        guard actual == desired.filter({ $0.value != 0 }) else { throw ShowTransactionFailure.invalidInventory }
        return Plan(inventory: result, changedIDs: changed,
            summary: .init(addedQuantity: addedQuantity, removedQuantity: removedQuantity,
                unchangedSnapshot: false, totalQuantity: try totalQuantity(finalStock)))
    }

    /// The historical combined plan may draw from both bins. Named-location plans
    /// validate that the entire removal fits the selected bin before calling this.
    private static func remove(_ quantity: Int, from item: inout ShowInventoryItem,
                               preferring location: ShowInventoryLocation) -> [ShowInventoryLocation: Int] {
        var remaining = quantity
        var removed: [ShowInventoryLocation: Int] = [:]
        let others = item.allocatedLocations.subtracting([location]).sorted { $0.rawValue < $1.rawValue }
        for destination in [location] + others where remaining > 0 {
            let count = min(remaining, item.quantity(in: destination))
            guard count > 0 else { continue }
            item.changeQuantity(by: -count, in: destination)
            remaining -= count
            removed[destination] = count
        }
        return removed
    }

    private static func managedInventory(_ inventory: [ShowInventoryItem], mode: ShowInventoryImportMode,
                                         legacyLocalOverlap: [UUID: Int] = [:], scope: Scope? = nil) -> [ShowInventoryItem] {
        guard mode == .merge else { return inventory }
        return inventory.compactMap { item in
            guard isAdoptable(item, scope: scope) else { return item }
            let quantity = overlapQuantity(item, legacyLocalOverlap)
            guard quantity > 0 else { return nil }
            var managed = item; managed.quantity = quantity
            return managed
        }
    }

    private static func overlapQuantity(_ item: ShowInventoryItem, _ legacyLocalOverlap: [UUID: Int]) -> Int {
        min(item.quantity, max(0, legacyLocalOverlap[item.id] ?? 0))
    }

    private static func add(_ quantity: Int, identity: CardIdentity, to totals: inout [CardIdentity: Int]) throws {
        totals[identity] = try adding(totals[identity] ?? 0, quantity)
    }

    private static func adding(_ left: Int, _ right: Int) throws -> Int {
        let value = left.addingReportingOverflow(right)
        guard !value.overflow else { throw ShowBudgetFailure.arithmeticOverflow }
        return value.partialValue
    }
}

/// A receipt can contain incoming stock in both locations. Only authoritative
/// changes in the location of each line can invalidate its reversal.
struct ShowWebsiteUndoBoundary {
    private enum Group: Hashable {
        case exact(CardIdentity)
        case sku(String, LeftoverStockReconciliation.Identity)
    }
    let scoped: Bool
    private var direct: [UUID: Int] = [:]
    private var sourceGroups: [Group: Int] = [:]
    private var allGroups: [Group: Int] = [:]

    init(scoped: Bool) { self.scoped = scoped }

    private func group(for card: CardCandidate) -> Group {
        if scoped, let sku = ShowInventoryCSVExport.storedSKU(for: card) {
            let variant = LeftoverStockReconciliation.Identity(card.identity, purpose: .workingInventory)
            if variant.isComplete { return .sku(sku, variant) }
        }
        return .exact(card.identity)
    }

    mutating func record(id: UUID, card: CardCandidate, mode: ShowInventoryImportMode, position: Int) {
        direct[id] = position
        let key = group(for: card)
        if mode == .merge { sourceGroups[key] = position }
        else { allGroups[key] = position }
    }

    func preventsUndo(of line: ShowTransactionCardLine, card: CardCandidate, isManaged: Bool, after position: Int) -> Bool {
        let key = group(for: card)
        return (direct[line.inventoryID] ?? -1) > position || (allGroups[key] ?? -1) > position ||
            (isManaged && (sourceGroups[key] ?? -1) > position)
    }
}

extension ShowCostLedgerMutation {
    /// A legacy website checkpoint could share copies with a purchase. A deleted copy cannot be claimed again
    /// just because a later Undo restored another copy of the purchase to the same lot.
    func removeDeletedWebsiteCopies(from overlap: inout [UUID: Int]) {
        guard !overlap.isEmpty else { return }
        for change in changes {
            let id = change.after.id
            guard let count = overlap[id], let before = change.before else { continue }
            let remaining = count - (before.quantity - change.after.quantity)
            overlap[id] = remaining > 0 ? remaining : nil
        }
    }
}

extension ShowTransactionReceipt {
    var locatedStockLines: [(line: ShowTransactionCardLine, location: ShowInventoryLocation)] {
        zip(incoming, draft.incoming).map { ($0.0, $0.1.inventoryLocation ?? draft.location) } +
            zip(outgoing, draft.outgoing).map { ($0.0, $0.1.resolvedLocation(fallback: draft.location)) }
    }
}

extension ShowBudgetBook {
    var websiteScopeBindings: [Int: ShowInventoryLocation] {
        var bindings: [Int: ShowInventoryLocation] = [:]
        for location in stockLocations {
            if let id = location.websiteID { bindings[id] = location }
        }
        for event in inventoryReconciliations {
            if let scope = event.scope { bindings[event.sourceLocationID] = scope }
        }
        return bindings
    }

    func boundInventoryLocation(forWebsiteID id: Int) -> ShowInventoryLocation? {
        websiteScopeBindings[id]
    }

    func inventorySourceLocationID(in location: ShowInventoryLocation) -> Int? {
        inventoryReconciliations.last { $0.scope == location }?.sourceLocationID
    }

    func websiteSourceRows(in location: ShowInventoryLocation) -> [ShowInventorySeed]? {
        inventoryReconciliations.last { $0.scope == location }?.sourceRows
    }

    /// Historical Replace could retain a known-cost local lot instead of an
    /// unknown source lot. Only those checkpoint copies overlap the website;
    /// purchases made afterward must remain independently available locally.
    func legacyLocalOverlapForNextImport() -> [UUID: Int] {
        guard let event = inventoryReconciliations.last(where: { $0.scope == nil }), event.mode == nil,
              let checkpoint = costMutations.lastIndex(where: { $0.kind == .reconciliation && $0.operationID == event.id })
        else { return [:] }
        let localIDs = Set(inventory.filter { $0.isLocalAcquisition }.map(\.id))
        var states = Dictionary(uniqueKeysWithValues: costLedgerBaseline.map { ($0.id, $0.quantity) })
        for mutation in costMutations.prefix(through: checkpoint) {
            for change in mutation.changes { states[change.after.id] = change.after.quantity }
        }
        var overlap = states.filter { localIDs.contains($0.key) && $0.value > 0 }
        for mutation in costMutations.dropFirst(checkpoint + 1) where mutation.kind == .deletion {
            mutation.removeDeletedWebsiteCopies(from: &overlap)
        }
        return overlap
    }

    /// Source counts at the ledger checkpoint must not be confused with a later
    /// local sale. Legacy checkpoints predate the cost journal, so add back
    /// their then-active source outgoings to recover the seeded website count.
    func initialWebsiteSourceRows() throws -> [ShowInventorySeed] {
        let stock = Dictionary(uniqueKeysWithValues: inventory.map { ($0.id, $0) })
        let activeLegacy = Set(legacyTransactionIDs).subtracting(legacyReversedTransactionIDs)
        var legacyConsumed: [UUID: Int] = [:]
        for receipt in transactions where activeLegacy.contains(receipt.id) {
            for line in receipt.outgoing {
                let count = (legacyConsumed[line.inventoryID] ?? 0).addingReportingOverflow(line.quantity)
                guard !count.overflow else { throw ShowBudgetFailure.arithmeticOverflow }
                legacyConsumed[line.inventoryID] = count.partialValue
            }
        }
        return try costLedgerBaseline.compactMap { state -> ShowInventorySeed? in
            guard let item = stock[state.id], !item.isLocalAcquisition,
                  item.acquiredByReconciliationID == nil, let sourceID = item.sourceInventoryID else { return nil }
            let quantity = state.quantity.addingReportingOverflow(legacyConsumed[item.id] ?? 0)
            guard !quantity.overflow, (0...Self.maximumQuantity).contains(quantity.partialValue) else {
                throw ShowBudgetFailure.arithmeticOverflow
            }
            return ShowInventorySeed(sourceInventoryID: sourceID, card: item.card, quantity: quantity.partialValue)
        }.sorted { $0.sourceInventoryID < $1.sourceInventoryID }
    }

    /// Restoring a receipt across a later authoritative change could recreate
    /// removed copies or erase imported stock. Merge covers source identities
    /// and any directly adopted lot; Replace covers the complete card group.
    func reconciliationPreventsUndo(of receipt: ShowTransactionReceipt) -> Bool {
        guard !inventoryReconciliations.isEmpty else { return false }
        let stock = Dictionary(uniqueKeysWithValues: inventory.map { ($0.id, $0) })
        let events = Dictionary(uniqueKeysWithValues: inventoryReconciliations.map { ($0.id, $0) })
        let position = costMutations.lastIndex { $0.kind == .record && $0.operationID == receipt.id } ?? -1
        var confirmed: [UUID: String] = [:]
        var boundaries: [ShowInventoryLocation?: ShowWebsiteUndoBoundary] = [:]
        for (index, mutation) in costMutations.enumerated() {
            if let confirmations = mutation.confirmedRescanSKUs { confirmed.merge(confirmations) { _, latest in latest } }
            guard index > position, mutation.kind == .reconciliation, let event = events[mutation.operationID] else { continue }
            for change in mutation.changes {
                guard let item = stock[change.after.id] else { continue }
                var card = item.card
                if let sku = confirmed[item.id] { card.identity.skuID = sku }
                boundaries[event.scope, default: .init(scoped: event.scope != nil)].record(id: item.id, card: card,
                    mode: event.effectiveMode, position: index)
            }
        }
        for (line, location) in receipt.locatedStockLines {
            guard let item = stock[line.inventoryID] else { continue }
            var card = line.card
            if let sku = confirmed[item.id] { card.identity.skuID = sku }
            let managedLocation = item.acquiredByReconciliationID.flatMap { events[$0]?.scope }
            if boundaries[nil]?.preventsUndo(of: line, card: card, isManaged: !item.isLocalAcquisition, after: position) == true ||
                boundaries[location]?.preventsUndo(of: line, card: card, isManaged: managedLocation == location, after: position) == true { return true }
        }
        return false
    }
}

extension ShowBudgetBook {
    /// Evaluates a fresh download using the same lots and rules as the durable journal.
    func previewInventoryReconciliation(_ seeds: [ShowInventorySeed], sourceLocationID: Int,
                                        mode: ShowInventoryImportMode, scope: ShowInventoryLocation?) throws -> ShowInventoryReconciliationSummary {
        try validateInventorySource(sourceLocationID, scope: scope)
        let rows = seeds.sorted { $0.sourceInventoryID < $1.sourceInventoryID }
        let (_, plan) = try makeInventoryReconciliation(rows, sourceLocationID: sourceLocationID,
            snapshotID: Data(UUID().uuidString.utf8), mode: mode, location: .legacyDefault, scope: scope, now: Date())
        return plan.summary
    }

    func validateInventorySource(_ sourceLocationID: Int, scope: ShowInventoryLocation?) throws {
        let existingSource: Int?
        if let scope { existingSource = inventorySourceLocationID(in: scope) }
        else { existingSource = inventorySourceLocationID }
        guard sourceLocationID > 0, existingSource.map({ $0 == sourceLocationID }) ?? true,
              scope.flatMap(\.websiteID).map({ $0 == sourceLocationID }) ?? true,
              scope.map({ bin in boundInventoryLocation(forWebsiteID: sourceLocationID).map { $0 == bin } ?? true }) ?? true else {
            throw ShowTransactionFailure.inventoryLocationConflict
        }
    }

    func makeInventoryReconciliation(_ rows: [ShowInventorySeed], sourceLocationID: Int, snapshotID: Data,
                                     mode: ShowInventoryImportMode, location: ShowInventoryLocation, scope: ShowInventoryLocation?, now: Date) throws
        -> (ShowInventoryReconciliation, ShowInventoryReconciliationMath.Plan) {
        guard scope != nil || firstScopedWebsiteReconciliation == nil else { throw ShowTransactionFailure.inventoryLocationConflict }
        // Validate the complete source before making a plan or changing state.
        try ShowInventoryReconciliationMath.validate(rows)
        guard !snapshotID.isEmpty, snapshotID.count <= 4_096 else { throw ShowTransactionFailure.invalidInventory }
        guard inventoryReconciliations.count < ShowBudgetBook.maximumInventoryReconciliations else {
            throw ShowBudgetFailure.capacityExceeded
        }
        let previousSourceRows: [ShowInventorySeed]
        if let scope { previousSourceRows = websiteSourceRows(in: scope) ?? [] }
        else { previousSourceRows = try inventoryReconciliations.last?.sourceRows ?? initialWebsiteSourceRows() }
        let legacyLocalOverlap = scope == nil ? legacyLocalOverlapForNextImport() : [:]
        let scopedOperations = scope.map { bin in Set(inventoryReconciliations.lazy.filter { $0.scope == bin }.map(\.id)) } ?? []
        let planScope = scope.map { ShowInventoryReconciliationMath.Scope(location: $0, sourceOperations: scopedOperations) }
        let count = try ShowInventoryReconciliationMath.newLotCount(seeds: rows, inventory: inventory,
            mode: mode, previousSourceRows: previousSourceRows, legacyLocalOverlap: legacyLocalOverlap, scope: planScope)
        guard count <= ShowBudgetBook.maximumInventoryItems - inventory.count else { throw ShowBudgetFailure.capacityExceeded }
        let timestamp = max(now, costMutations.map(\.recordedAt).max() ?? .distantPast)
        var event = ShowInventoryReconciliation(id: UUID(), sourceLocationID: sourceLocationID,
            snapshotID: snapshotID, recordedAt: timestamp, sourceRows: rows,
            createdInventoryIDs: (0..<count).map { _ in UUID() }, mode: mode)
        event.scope = scope
        event.location = scope ?? location
        let plan = try ShowInventoryReconciliationMath.plan(event, inventory: inventory,
            previousSourceRows: previousSourceRows, legacyLocalOverlap: legacyLocalOverlap, scopedOperations: scopedOperations)
        return (event, plan)
    }
}
