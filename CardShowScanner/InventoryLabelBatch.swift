import Foundation

enum LabelPrintOrder: String, CaseIterable, Identifiable, Sendable {
    case scanOrder, cardName, priceAscending, priceDescending

    var id: Self { self }
    var title: String {
        switch self {
        case .scanOrder: return "Scan Order"
        case .cardName: return "Card Name"
        case .priceAscending: return "Price: Low to High"
        case .priceDescending: return "Price: High to Low"
        }
    }

    func orderedDrafts(_ drafts: [InventoryLabelDraft]) -> [InventoryLabelDraft] {
        guard self != .scanOrder else { return drafts }
        return ordered(drafts, name: { $0.cardName }, price: { Self.price($0.isBlankPrice ? nil : $0.tag) })
    }

    func orderedRuns(_ runs: [InventoryLabelScanOrder.Run]) -> [InventoryLabelScanOrder.Run] {
        guard self != .scanOrder else { return runs }
        return ordered(runs, name: { $0.draft.cardName }, price: { Self.price($0.draft.isBlankPrice ? nil : $0.draft.tag) })
    }

    /// Stamp the physical sequence before applying a one-batch override.
    /// Keep the position in the saved snapshot so a pending sort is reversible.
    func prepare(_ entries: [LabelQueueEntry]) -> [LabelQueueEntry] {
        let positioned = entries.enumerated().map { index, entry in
            entry.withScanPosition(index)
        }
        return self == .scanOrder ? positioned : orderedEntries(positioned)
    }

    func orderedEntries(_ entries: [LabelQueueEntry]) -> [LabelQueueEntry] {
        if self == .scanOrder {
            // Legacy jobs carry no evidence for undoing a sort.
            guard entries.allSatisfy({ $0.scanPosition != nil }) else { return entries }
            return entries.sorted { ($0.scanPosition ?? 0) < ($1.scanPosition ?? 0) }
        }
        return ordered(entries, name: { $0.cardName }, price: { Self.price($0.stickerTag) })
    }

    /// Sort the actual printed amount, keeping write-in and invalid amounts
    /// last in either direction. Equal names retain the supplied copy order.
    private func ordered<Element>(_ elements: [Element], name: (Element) -> String,
                                  price: (Element) -> Int64?) -> [Element] {
        let keyed = elements.enumerated().map { index, element in
            (element: element, index: index, name: name(element), price: price(element))
        }
        return keyed.sorted { left, right in
            if self != .cardName {
                switch (left.price, right.price) {
                case let (left?, right?) where left != right:
                    return self == .priceAscending ? left < right : left > right
                case (_?, nil): return true
                case (nil, _?): return false
                default: break
                }
            }
            let names = left.name.localizedStandardCompare(right.name)
            return names == .orderedSame ? left.index < right.index : names == .orderedAscending
        }.map(\.element)
    }

    private static func price(_ tag: StickerPrice?) -> Int64? {
        switch tag {
        case .twoForOne: return 50
        case let .individual(cents): return ShowBudgetMoney.isValid(cents) ? cents : nil
        case nil: return nil
        }
    }
}

/// A recount can keep an existing inventory lot with several copies even when
/// its scans were separated by other cards. Keep editing/approval per lot and
/// project the selected copies back into the physical rows for review and print.
struct InventoryLabelScanOrder {
    struct Run: Identifiable {
        let id: Int
        let draft: InventoryLabelDraft
        let count: Int
    }

    private var positions: [(lot: UUID, count: Int)] = []
    var hasRecount: Bool { !positions.isEmpty }

    @MainActor init(stock: ShowBudgetStore, sourceID: ShowInventorySource.ID?,
                    locations: [ShowInventoryLocation], mode: InventoryLabelBatchMode,
                    scannedLabels: [UUID: InventoryScannedLabelPlan] = [:]) {
        switch sourceID {
        case .list(let id):
            if let recount = stock.book.costMutations.last(where: { $0.scanSource?.listID == id }) {
                add(recount, stock: stock, mode: mode, scannedLabels: scannedLabels)
            }
        case nil:
            // Keep the latest physical count per selected location. A later
            // clear supersedes a count, even when other locations still use it.
            var remaining = Set(locations)
            var recounts: [ShowCostLedgerMutation] = []
            for change in stock.book.costMutations.reversed() where change.kind.resetsInventory {
                if remaining.remove(change.location) != nil, change.scanSource != nil { recounts.append(change) }
                if remaining.isEmpty { break }
            }
            for recount in recounts.reversed() {
                add(recount, stock: stock, mode: mode, scannedLabels: scannedLabels)
            }
        default: break
        }
    }

    @MainActor private mutating func add(_ recount: ShowCostLedgerMutation, stock: ShowBudgetStore,
                                        mode: InventoryLabelBatchMode,
                                        scannedLabels: [UUID: InventoryScannedLabelPlan]) {
        guard let source = recount.scanSource else { return }
        let lots: [ShowInventoryItem]
        if let report = stock.book.rescanTagReport(in: recount.location), report.rescanID == recount.operationID {
            // Use historical counts, including now-sold lots, so removing the
            // first A in A/B/A never moves the surviving A ahead of B.
            let items = Dictionary(uniqueKeysWithValues: stock.inventory.map { ($0.id, $0) })
            lots = report.rows.compactMap { row in
                guard var item = items[row.inventoryID], row.stockQuantity > 0 else { return nil }
                item.restrict(to: recount.location, quantity: row.stockQuantity)
                return item
            }
        } else {
            // Sticker checks are optional. Still reserve positions for sold
            // copies so a later identical pocket keeps its original place.
            lots = stock.lotsAtCount(recount)
        }
        let matching = ShowRescanMatching(scanned: source.rows, inventory: lots)
        // Manual keeps retain stock, but must never consume a scanned pocket
        // or its sticker evidence when several lots have the same identity.
        let scannedLots = lots.compactMap { item -> ShowInventoryItem? in
            var lot = item
            lot.quantity -= source.decisions?[lot.id]?.stillOwned ?? 0
            return lot.quantity > 0 ? lot : nil
        }
        var pending = Dictionary(grouping: scannedLots.reversed(), by: { matching.key(for: $0.recountMatchingCard) })
        let rank = Dictionary(uniqueKeysWithValues: source.rows.enumerated().map { ($1.id, $0) })
        var matches: [(index: Int, lot: UUID, count: Int)] = []
        // Apply SKU priority while assigning lots, then restore camera order.
        for scan in matching.orderedScans(source.rows) {
            let key = matching.key(for: scan.card)
            var left = scan.quantity
            while left > 0, var lot = pending[key]?.popLast() {
                let count = min(left, lot.quantity)
                var needed = count
                if let price = source.printedPrices?[scan.id], left == scan.quantity {
                    if mode == .unprinted { needed -= 1 }
                    if mode.usesPriceChanges, scannedLabels[lot.id]?.result.operationID == recount.operationID {
                        let read = ShowMarketStickerRead(reading: .detected(price), marketPrice: scan.card.marketPrice)
                        needed = read?.disposition == .replace ? 1 : 0
                    }
                } else if mode.usesPriceChanges, scannedLabels[lot.id]?.result.operationID == recount.operationID {
                    needed = 0
                }
                if needed > 0, let index = rank[scan.id] { matches.append((index, lot.id, needed)) }
                left -= count
                lot.quantity -= count
                if lot.quantity > 0 { pending[key]?.append(lot) }
            }
        }
        for match in matches.sorted(by: { $0.index < $1.index }) {
            positions.append((lot: match.lot, count: match.count))
        }
    }

    func orderedInventory(_ items: [ShowInventoryItem]) -> [ShowInventoryItem] {
        guard hasRecount else { return items }
        var available = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let scanned = positions.compactMap { available.removeValue(forKey: $0.lot) }
        return scanned + items.filter { available[$0.id] != nil }
    }

    /// Counts are authoritative. Unmatched stock and extra reprints follow in
    /// acquisition order. No scan metadata may add or remove a label.
    func runs(_ drafts: [InventoryLabelDraft], copies: (InventoryLabelDraft) -> Int) -> [Run] {
        guard hasRecount else {
            return drafts.enumerated().map { Run(id: $0.offset, draft: $0.element, count: copies($0.element)) }
        }
        var result: [Run] = []
        var remaining = Dictionary(uniqueKeysWithValues: drafts.map { ($0.id, copies($0)) })
        let byID = Dictionary(uniqueKeysWithValues: drafts.map { ($0.id, $0) })
        for (lot, count) in positions {
            guard let draft = byID[lot], let available = remaining[lot], available > 0 else { continue }
            let take = min(count, available)
            result.append(.init(id: result.count, draft: draft, count: take))
            remaining[lot] = available - take
        }
        for draft in drafts {
            guard let count = remaining[draft.id], count > 0 else { continue }
            result.append(.init(id: result.count, draft: draft, count: count))
        }
        return result
    }

    func entries(_ entries: [LabelQueueEntry], runs: [Run]) throws -> [LabelQueueEntry] {
        var byLot = Dictionary(grouping: entries.reversed(), by: \.inventoryID)
        var ordered: [LabelQueueEntry] = []
        for run in runs {
            for _ in 0..<run.count {
                guard let entry = byLot[run.draft.id]?.popLast() else { throw LabelPrintQueueFailure.invalidEntry }
                ordered.append(entry)
            }
        }
        guard ordered.count == entries.count else { throw LabelPrintQueueFailure.invalidEntry }
        return ordered
    }
}

enum InventoryLabelBatchMode: String, CaseIterable, Identifiable, Sendable {
    case all, priceChanged, changedOnly, unprinted, custom

    var usesPriceChanges: Bool { self == .priceChanged || self == .changedOnly }
    var limitsCopies: Bool { usesPriceChanges || self == .unprinted }

    var id: Self { self }
    var title: String {
        switch self {
        case .all: return "Print All"
        case .priceChanged: return "New & Changed Prices"
        case .changedOnly: return "Changed Prices Only"
        case .unprinted: return "Missing Tags"
        case .custom: return "Choose Cards"
        }
    }
}

struct InventoryScannedLabelPlan: Equatable {
    let result: ShowInventoryTagResult
    let stockQuantity: Int
    let keepCopies: Int
    let pendingCopies: Int
    let reviewCopies: Int
    let comparisonAvailable: Bool
}

enum SelectedInventoryLabelFailure: LocalizedError, Equatable {
    case empty, tooManyCopies, changed

    var errorDescription: String? {
        switch self {
        case .empty: return "Choose at least one inventory copy to print."
        case .tooManyCopies: return "Select up to 100 copies of a lot per inventory and 250 labels per batch."
        case .changed: return "The selected inventory or available copies changed. Return to Show Inventory and review the selection."
        }
    }
}

/// A shared price draft represents a lot. The physical copies in the queue
/// always retain the independently validated location and source allocation.
@MainActor struct SelectedInventoryLabelBatch {
    struct Allocation {
        let key: ShowInventorySelectionKey
        let copies: Int
        let item: ShowInventoryItem
        let rescanID: UUID?
        let stockVersion: Int
    }

    let allocations: [UUID: [Allocation]]
    let inventory: [ShowInventoryItem]
    let sourceID: ShowInventorySource.ID?
    let locations: [ShowInventoryLocation]

    func copies(for id: UUID) -> Int { allocations[id]?.reduce(0) { $0 + $1.copies } ?? 0 }

    init(quantities: [ShowInventorySelectionKey: Int], stock: ShowBudgetStore,
         sourceID: ShowInventorySource.ID?, includedLocations: Set<ShowInventoryLocation>,
         expectedStockVersions: [ShowInventorySelectionKey: Int]? = nil) throws {
        guard !quantities.isEmpty else { throw SelectedInventoryLabelFailure.empty }
        guard quantities.count <= LabelPrintQueue.maximumLabels,
              quantities.values.allSatisfy({ (1...InventoryLabelDraft.maximumCopies).contains($0) }),
              quantities.values.reduce(0, +) <= LabelPrintQueue.maximumLabels else {
            throw SelectedInventoryLabelFailure.tooManyCopies
        }
        guard stock.isLoaded, !stock.isSaving else { throw SelectedInventoryLabelFailure.changed }
        var byLot: [UUID: [Allocation]] = [:]
        let byLocation = Dictionary(grouping: quantities.keys, by: \.location)
        let orderedLocations = byLocation.keys.inDisplayOrder
        for location in orderedLocations {
            guard includedLocations.contains(location) else { throw SelectedInventoryLabelFailure.changed }
            let items = Dictionary(uniqueKeysWithValues: stock.availableInventory(forSource: sourceID, location: location).map { ($0.id, $0) })
            let rescanID = stock.lastInventoryRescanID(in: location)
            for key in byLocation[location, default: []] {
                let version = stock.labelStockVersion(for: key.lotID, location: location).index
                guard let copies = quantities[key], let item = items[key.lotID], copies <= item.quantity,
                      expectedStockVersions.map({ $0[key] == version }) ?? true else {
                    throw SelectedInventoryLabelFailure.changed
                }
                byLot[key.lotID, default: []].append(Allocation(key: key, copies: copies, item: item,
                    rescanID: rescanID, stockVersion: version))
            }
        }
        allocations = byLot
        locations = orderedLocations
        inventory = try stock.inventory.compactMap { lot -> ShowInventoryItem? in
            guard let parts = byLot[lot.id], var item = parts.first?.item else { return nil }
            item.setAllocation(Dictionary(uniqueKeysWithValues: parts.map { ($0.key.location, $0.copies) }))
            if item.remainingCostCents != nil {
                item.remainingCostCents = try parts.reduce(Int64(0)) { sum, part in
                    guard let cost = try ShowCostBasisMath.consumedCost(totalCostCents: part.item.remainingCostCents,
                                                                      quantity: part.item.quantity, consumedQuantity: part.copies) else {
                        throw SelectedInventoryLabelFailure.changed
                    }
                    return sum + cost
                }
            }
            return item
        }
        self.sourceID = sourceID
    }

    func validateCurrent(stock: ShowBudgetStore, includedLocations: Set<ShowInventoryLocation>) throws {
        guard stock.isLoaded, !stock.isSaving else { throw SelectedInventoryLabelFailure.changed }
        let identities = Dictionary(uniqueKeysWithValues: stock.inventory.map { ($0.id, $0.recountCard.identity) })
        for part in allocations.values.joined() {
            let id = part.key.lotID, location = part.key.location
            guard includedLocations.contains(location), identities[id] == part.item.recountCard.identity,
                  stock.availableInventoryQuantity(forLotID: id, source: sourceID, location: location) == part.item.quantity,
                  stock.lastInventoryRescanID(in: location) == part.rescanID,
                  stock.labelStockVersion(for: id, location: location).index == part.stockVersion else {
                throw SelectedInventoryLabelFailure.changed
            }
        }
    }

    func ordinaryPrintBases(stock: ShowBudgetStore, approvals: TagApprovalStore,
                            queueEntries: [LabelQueueEntry]) -> [ShowInventorySelectionKey: OrdinaryLabelPrintBasis] {
        let byLocation = Dictionary(grouping: allocations.values.joined(), by: { $0.key.location })
        var result: [ShowInventorySelectionKey: OrdinaryLabelPrintBasis] = [:]
        for (location, parts) in byLocation {
            let scoped = Dictionary(uniqueKeysWithValues: parts.map { ($0.key.lotID, $0.item.quantity) })
            let bases = approvals.ordinaryPrintBases(in: stock, scopeID: sourceID, scopedQuantities: scoped,
                                                    mode: .custom, queueEntries: queueEntries, location: location)
            for part in parts { result[part.key] = bases[part.key.lotID] }
        }
        return result
    }

    func queueEntries(for draft: InventoryLabelDraft, raster: LabelRaster, pricingRevisionID: UUID?,
                      bases: [ShowInventorySelectionKey: OrdinaryLabelPrintBasis]) throws -> [LabelQueueEntry] {
        try queueEntries(for: draft, pricingRevisionID: pricingRevisionID, bases: bases) { _ in (draft, raster) }
    }

    func queueEntries(for draft: InventoryLabelDraft, pricingRevisionID: UUID?,
                      bases: [ShowInventorySelectionKey: OrdinaryLabelPrintBasis],
                      artwork: (ShowInventorySelectionKey) throws -> (InventoryLabelDraft, LabelRaster)) throws -> [LabelQueueEntry] {
        guard let parts = allocations[draft.id], !parts.isEmpty else { throw SelectedInventoryLabelFailure.changed }
        return try parts.flatMap { part in
            guard let basis = bases[part.key] else { throw SelectedInventoryLabelFailure.changed }
            let (configured, raster) = try artwork(part.key)
            guard configured.id == draft.id, configured.tag == draft.tag else { throw SelectedInventoryLabelFailure.changed }
            var scopedDraft = configured
            scopedDraft.copies = part.copies
            return try (1...part.copies).map { copy in
                try LabelQueueEntry(draft: scopedDraft, raster: raster, copyNumber: copy, pricingRevisionID: pricingRevisionID,
                    inventoryRescanID: part.rescanID, ordinaryPrint: basis, inventorySourceID: sourceID,
                    inventorySourceQuantity: sourceID == nil ? nil : part.item.quantity,
                    inventoryLocation: part.key.location, inventoryStockVersion: part.stockVersion)
            }
        }
    }
}

/// Batch selection and draft preparation without changing inventory or stored
/// prices. Physical printing remains an explicit queue action.
@MainActor enum InventoryLabelBatch {
    private enum ScannedStock {
        case original, keep(StickerPrice), replace, review
    }

    struct Requirements {
        var scannedLabels: [UUID: InventoryScannedLabelPlan] = [:]
        var unprintedCopies: [UUID: Int] = [:]
        var changedCopies: [UUID: Int] = [:]
    }

    static func requirements(mode: InventoryLabelBatchMode, inventory: [ShowInventoryItem],
                             inventoryStore: ShowBudgetStore, sourceID: ShowInventorySource.ID?,
                             inventoryLocation: ShowInventoryLocation = .legacyDefault,
                             approvals: TagApprovalStore, queueEntries: [LabelQueueEntry]) -> Requirements {
        guard mode.limitsCopies else { return Requirements() }
        let quantities = Dictionary(uniqueKeysWithValues: inventory.map { ($0.id, $0.quantity) })
        let coverage = approvals.ordinaryLabelCoverage(in: inventoryStore, scopeID: sourceID,
            scopedQuantities: quantities, queueEntries: queueEntries, location: inventoryLocation)
        let results = inventoryStore.inventoryTagResults(in: inventoryLocation)
        let restocked = inventoryStore.restockedLotsAfterTagCheck(in: inventoryLocation)
        let live = inventoryStore.inventory(in: inventoryLocation)
        // For this particular source we know which outside copies were kept
        // manually. None of its sticker reads belong to those copies.
        var manualOutside: [UUID: Int] = [:]
        if case let .list(source)? = sourceID,
           let count = inventoryStore.book.costMutations.last(where: { $0.kind.resetsInventory && $0.location == inventoryLocation }),
           count.scanSource?.listID == source, let decisions = count.scanSource?.decisions {
            let stock = Dictionary(uniqueKeysWithValues: live.map { ($0.id, $0.quantity) })
            for result in results where result.operationID == count.operationID {
                let row = result.row
                guard stock[row.id] == row.stockQuantity, !restocked.contains(row.id),
                      let decision = decisions[row.id], decision.stillOwned > 0 else { continue }
                manualOutside[row.id] = decision.stillOwned
            }
        }
        let missing = unprintedCopies(inventory: inventory, results: results, approvals: approvals,
            restockedLots: restocked, printedCopies: coverage.mapValues(\.printed),
            printedBeyondScan: coverage.mapValues(\.printedBeyondScan), manualOutside: manualOutside)
        if mode == .unprinted { return Requirements(unprintedCopies: missing) }
        let changed = Dictionary(uniqueKeysWithValues: inventory.map { item in
            (item.id, max(0, item.quantity - (coverage[item.id]?.currentPrice ?? 0)))
        })
        return Requirements(scannedLabels: scannedLabels(inventory: inventory, results: results, approvals: approvals,
            queueEntries: queueEntries, restockedLots: restocked, liveInventory: live, manualOutside: manualOutside),
            unprintedCopies: missing, changedCopies: changed)
    }

    static func selectedIDs(mode: InventoryLabelBatchMode, inventory: [ShowInventoryItem],
                            marketQuotes: [UUID: TagMarketQuote] = [:],
                            store: TagApprovalStore? = nil,
                            scannedLabels: [UUID: InventoryScannedLabelPlan] = [:],
                            unprintedCopies: [UUID: Int] = [:],
                            changedCopies: [UUID: Int] = [:]) -> Set<UUID> {
        Set(selectedCopies(mode: mode, inventory: inventory, store: store ?? .shared, scannedLabels: scannedLabels,
                           unprintedCopies: unprintedCopies, changedCopies: changedCopies).keys)
    }

    static func selectedCopies(mode: InventoryLabelBatchMode, inventory: [ShowInventoryItem],
                               store: TagApprovalStore, scannedLabels: [UUID: InventoryScannedLabelPlan],
                               unprintedCopies: [UUID: Int], changedCopies: [UUID: Int]) -> [UUID: Int] {
        guard mode != .custom else { return [:] }
        return Dictionary(uniqueKeysWithValues: inventory.compactMap { item in
            let copies = eligibleCopies(for: item, mode: mode, store: store, scannedLabels: scannedLabels,
                                        unprintedCopies: unprintedCopies, changedCopies: changedCopies)
            return copies > 0 ? (item.id, copies) : nil
        })
    }

    static func drafts(mode: InventoryLabelBatchMode, inventory: [ShowInventoryItem],
                       marketQuotes: [UUID: TagMarketQuote] = [:],
                       store: TagApprovalStore? = nil,
                       scannedLabels: [UUID: InventoryScannedLabelPlan] = [:],
                       unprintedCopies: [UUID: Int] = [:],
                       changedCopies: [UUID: Int] = [:]) -> [InventoryLabelDraft] {
        let store = store ?? .shared
        let counts = selectedCopies(mode: mode, inventory: inventory, store: store, scannedLabels: scannedLabels,
                                    unprintedCopies: unprintedCopies, changedCopies: changedCopies)
        return inventory.filter { counts[$0.id] != nil }.map { item in
            var draft = draft(for: item, mode: mode, marketQuotes: marketQuotes, store: store, scannedLabel: scannedLabels[item.id])
            draft.copies = counts[item.id] ?? item.quantity
            return draft
        }
    }

    private static func eligibleCopies(for item: ShowInventoryItem, mode: InventoryLabelBatchMode,
                                       store: TagApprovalStore, scannedLabels: [UUID: InventoryScannedLabelPlan],
                                       unprintedCopies: [UUID: Int], changedCopies: [UUID: Int]) -> Int {
        guard item.quantity > 0 else { return 0 }
        switch mode {
        case .custom: return 0
        case .all: return item.quantity
        case .unprinted:
            if let copies = unprintedCopies[item.id] { return min(item.quantity, copies) }
            return store.record(for: item.id)?.lastPrintedTag == nil ? item.quantity : 0
        case .changedOnly, .priceChanged:
            // A scan plan already identifies the mismatched physical copies.
            // Unknown or missing stickers must never displace those positions.
            if let scan = scannedLabels[item.id] { return min(item.quantity, scan.pendingCopies) }
            let approval = store.record(for: item.id)
            let due = changedCopies[item.id] ?? (approval?.needsLabels != false ? item.quantity : 0)
            guard mode == .changedOnly else { return min(item.quantity, due) }
            let missing = unprintedCopies[item.id] ?? (approval?.lastPrintedTag == nil ? item.quantity : 0)
            return max(0, min(item.quantity, due) - missing)
        }
    }

    static func draft(for item: ShowInventoryItem, mode: InventoryLabelBatchMode,
                      marketQuotes: [UUID: TagMarketQuote] = [:],
                      store: TagApprovalStore? = nil,
                      scannedLabel: InventoryScannedLabelPlan? = nil) -> InventoryLabelDraft {
        let store = store ?? .shared
        if mode.usesPriceChanges, let scannedLabel {
            return scannedDraft(for: item, plan: scannedLabel, store: store)
        }
        // Local acquisitions keep their saved market. Imported lots can use the
        // verified quote from their website row while retaining any approved sticker.
        let websiteQuotes = item.sourceInventoryID == nil ? [:] : marketQuotes
        var draft = TagPricingContext.draft(for: item, marketQuotes: websiteQuotes, store: store)
        // Do not clamp: existing copy/batch validation must expose oversized
        // requests instead of silently leaving physical cards unlabeled.
        draft.copies = mode == .custom ? 1 : item.quantity
        return draft
    }

    static func scannedLabels(inventory: [ShowInventoryItem], results: [ShowInventoryTagResult],
                              approvals: TagApprovalStore, queueEntries: [LabelQueueEntry],
                              restockedLots: Set<UUID> = [],
                              liveInventory: [ShowInventoryItem]? = nil,
                              manualOutside: [UUID: Int] = [:]) -> [UUID: InventoryScannedLabelPlan] {
        let scopedQuantities = Dictionary(uniqueKeysWithValues: inventory.map { ($0.id, $0.quantity) })
        let quantities = liveInventory.map { inventory in
            Dictionary(uniqueKeysWithValues: inventory.compactMap { item in
                scopedQuantities[item.id] == nil ? nil : (item.id, item.quantity)
            })
        } ?? scopedQuantities
        let classified = results.filter { result in
            guard result.row.marketReads != nil, result.row.checkedQuantity > 0,
                  let quantity = quantities[result.row.inventoryID],
                  quantity > 0 else { return false }
            guard let approval = approvals.record(for: result.row.inventoryID) else { return true }
            if let printedAt = approval.lastPrintedAt, printedAt >= result.recordedAt { return false }
            if approval.approvedAt > result.recordedAt, approval.scanOperationID != result.operationID {
                let row = result.row
                // An independent later approval takes over. The scanner's
                // already confirmed sticker can still fulfill the same price.
                return row.keep > 0 && row.replace == 0 && row.review == 0 &&
                    row.matchingStickers.allSatisfy { $0.tag == approval.approvedTag }
            }
            return true
        }
        guard !classified.isEmpty else { return [:] }
        let operationIDs = Set(classified.map(\.operationID))
        let printed = approvals.completedScanReplacements(operationIDs: operationIDs, queueEntries: queueEntries)
        let reducedOperations = Set(classified.filter { quantities[$0.row.inventoryID] != $0.row.stockQuantity }.map(\.operationID))
        let physical = approvals.lastScannedReplacementTags(operationIDs: reducedOperations, queueEntries: queueEntries)
        return Dictionary(uniqueKeysWithValues: classified.compactMap { result in
            let row = result.row
            guard let quantity = quantities[row.inventoryID], let scoped = scopedQuantities[row.inventoryID] else { return nil }
            let replacement = physical[result.operationID]?[row.inventoryID]
            let keep: Int, pending: Int, review: Int, comparisonAvailable: Bool
            switch scannedStock(row, quantity: quantity, replacement: replacement, wasRestocked: restockedLots.contains(row.inventoryID)) {
            case .original:
                keep = row.keep
                pending = max(0, row.replace - (printed[result.operationID]?[row.inventoryID] ?? 0))
                review = row.review
                comparisonAvailable = true
            case .keep:
                keep = quantity
                pending = 0
                review = 0
                comparisonAvailable = true
            case .replace:
                keep = 0
                pending = max(0, quantity - (replacement?.totalCopies ?? 0))
                review = 0
                comparisonAvailable = true
            case .review:
                keep = 0
                pending = 0
                review = min(quantity, row.checkedQuantity)
                comparisonAvailable = false
            }
            let outsideScope = max(0, quantity - scoped - manualOutside[row.id, default: 0])
            return (row.inventoryID, InventoryScannedLabelPlan(result: result, stockQuantity: quantity,
                keepCopies: max(0, keep - outsideScope), pendingCopies: max(0, pending - outsideScope),
                reviewCopies: min(scoped, review), comparisonAvailable: comparisonAvailable))
        })
    }

    static func unprintedCopies(inventory: [ShowInventoryItem], results: [ShowInventoryTagResult],
                                approvals: TagApprovalStore, restockedLots: Set<UUID> = [],
                                printedCopies: [UUID: Int] = [:],
                                printedBeyondScan: [UUID: Int] = [:],
                                manualOutside: [UUID: Int] = [:]) -> [UUID: Int] {
        let readings = Dictionary(uniqueKeysWithValues: results.map { result in
            let row = result.row
            let tagged = row.detectedTags?.reduce(0) { $0 + $1.copies } ?? 0
            return (row.inventoryID, (count: max(tagged, row.keep + row.replace), quantity: row.stockQuantity))
        })
        return Dictionary(uniqueKeysWithValues: inventory.map { item in
            let printed = printedCopies[item.id] ?? (approvals.record(for: item.id)?.lastPrintedTag == nil ? 0 : item.quantity)
            let tagged: Int
            if let reading = readings[item.id], !restockedLots.contains(item.id) {
                let outsideScope = max(0, reading.quantity - item.quantity - manualOutside[item.id, default: 0])
                tagged = max(0, reading.count - outsideScope)
            } else {
                tagged = 0
            }
            let covered = max(printed, tagged + (printedBeyondScan[item.id] ?? 0))
            return (item.id, max(0, item.quantity - covered))
        })
    }

    private static func scannedStock(_ row: ShowRescanTagRow, quantity: Int,
                                     replacement: ScannedReplacementPrint?, wasRestocked: Bool) -> ScannedStock {
        // Undo or an import can reintroduce different surviving copies at the
        // same quantity as a prior batch. Only consecutive reductions are known.
        guard !wasRestocked else { return .review }
        if quantity == row.stockQuantity { return .original }
        guard quantity > 0, quantity < row.stockQuantity, row.checkedQuantity == row.stockQuantity else { return .review }
        if row.keep == row.stockQuantity, row.matchingStickers.count == 1, let sticker = row.matchingStickers.first {
            return .keep(sticker.tag)
        }
        guard row.replace == row.stockQuantity else { return .review }
        guard let replacement else { return .replace }
        // A batch prepared after the sale identifies the size of the same
        // remaining stock. Earlier partial output may have gone to a sold copy.
        if replacement.stockQuantity == quantity, replacement.totalCopies <= quantity { return .replace }
        if let printedStock = replacement.stockQuantity, printedStock > quantity, printedStock <= row.stockQuantity,
           replacement.totalCopies == printedStock, replacement.copies == printedStock { return .keep(replacement.tag) }
        return .review
    }

    private static func scannedDraft(for item: ShowInventoryItem, plan: InventoryScannedLabelPlan,
                                     store: TagApprovalStore) -> InventoryLabelDraft {
        let row = plan.result.row
        let inaccurateTags = row.replacementStickers.map(\.tag)
        var snapshot = item
        snapshot.card.marketPrice = row.replacementMarketPrice
        let manual = store.record(for: item.id).flatMap { approval in
            approval.isManualOverride && !inaccurateTags.contains(approval.approvedTag) ? approval : nil
        }
        var draft = InventoryLabelDraft(item: snapshot, preferences: store.preferences, approval: manual)
        if let tag = draft.tag, inaccurateTags.contains(tag) {
            // Some profit targets can suggest the sticker being replaced.
            // Leave it for explicit editing rather than approving that amount.
            draft.isBulk = false
            draft.askingPriceText = ""
        }
        draft.copies = plan.pendingCopies
        return draft
    }

    static func lastPrintedText(item: ShowInventoryItem, scan: ShowInventoryTagResult?,
                                replacement: ScannedReplacementPrint?, approval: TagApprovalRecord?,
                                wasRestocked: Bool = false) -> String? {
        guard let scan, scan.row.marketReads != nil,
              approval?.lastPrintedAt.map({ $0 >= scan.recordedAt }) != true else {
            return approval?.lastPrintedTag?.displayText
        }
        var stickers: [ShowRescanDetectedTag]
        switch scannedStock(scan.row, quantity: item.quantity, replacement: replacement, wasRestocked: wasRestocked) {
        case .keep(let tag): return tag.displayText
        case .original: stickers = scan.row.matchingStickers
        case .replace: stickers = []
        case .review: return approval?.lastPrintedTag?.displayText
        }
        if let replacement, replacement.copies > 0 {
            let count = min(replacement.copies, scan.row.replace, item.quantity)
            let tag = replacement.tag
            if let index = stickers.firstIndex(where: { $0.tag == tag }) {
                stickers[index] = ShowRescanDetectedTag(tag: tag, copies: stickers[index].copies + count)
            } else if count > 0 {
                stickers.append(ShowRescanDetectedTag(tag: tag, copies: count))
            }
        }
        if stickers.count == 1, let sticker = stickers.first, sticker.copies == item.quantity {
            return sticker.tag.displayText
        }
        if stickers.isEmpty { return approval?.lastPrintedTag?.displayText }
        return stickers.map { "\($0.tag.displayText) × \($0.copies.formatted())" }.joined(separator: ", ")
    }

    static func lastPrintedTexts(in stock: ShowBudgetStore, location: ShowInventoryLocation,
                                 sourceID: ShowInventorySource.ID?, items: [ShowInventoryItem],
                                 approvals: TagApprovalStore, queueEntries: [LabelQueueEntry]) -> [UUID: String] {
        guard !items.isEmpty else { return [:] }
        let quantities = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.quantity) })
        let coverage = approvals.ordinaryLabelCoverage(in: stock, scopeID: sourceID,
            scopedQuantities: quantities, queueEntries: queueEntries, location: location)
        let results = stock.inventoryTagResults(in: location).filter { quantities[$0.row.inventoryID] != nil }
        let scans = Dictionary(uniqueKeysWithValues: results.map { ($0.row.inventoryID, $0) })
        let replacements = approvals.lastScannedReplacementTags(operationIDs: Set(results.map(\.operationID)),
            queueEntries: queueEntries)
        let restocked = stock.restockedLotsAfterTagCheck(in: location)
        return Dictionary(uniqueKeysWithValues: items.compactMap { item in
            let record = approvals.record(for: item.id)
            if let record, item.quantity > 0, coverage[item.id]?.currentPrice == item.quantity {
                return (item.id, record.approvedTag.displayText)
            }
            let wholeLot = stock.availableInventoryQuantity(forLotID: item.id, source: nil) == item.quantity
            let version = stock.labelStockVersion(for: item.id, location: location, forConfirmedStickers: true)
            let knownApproval = record.flatMap { approval -> TagApprovalRecord? in
                guard wholeLot, let printedAt = approval.lastPrintedAt,
                      version.date.map({ $0 <= printedAt }) ?? true else { return nil }
                return approval
            }
            let scan = scans[item.id]
            let replacement = scan.flatMap { replacements[$0.operationID]?[item.id] }
            return lastPrintedText(item: item, scan: scan, replacement: replacement, approval: knownApproval,
                                   wasRestocked: restocked.contains(item.id)).map { (item.id, $0) }
        })
    }

    /// Choosing cards or Print All explicitly requests replacement stickers.
    /// Only the automatic Price Changed mode suppresses unchanged labeled tags.
    static func shouldPrint(_ draft: InventoryLabelDraft, approval: TagApprovalRecord?,
                            mode: InventoryLabelBatchMode, keepExisting: Bool = false) -> Bool {
        shouldPrint(draft, approval: approval, reprintAll: !mode.usesPriceChanges, keepExisting: keepExisting)
    }

    static func shouldPrint(_ draft: InventoryLabelDraft, approval: TagApprovalRecord?,
                            reprintAll: Bool, keepExisting: Bool = false) -> Bool {
        guard !keepExisting, draft.isBlankPrice || draft.tag != nil else { return false }
        if draft.isBlankPrice { return true }
        if reprintAll { return true }
        guard let approval else { return true }
        return approval.approvedTag != draft.tag || approval.needsLabels
    }
}

/// The complete paper snapshot belongs in the key: a product code alone cannot
/// distinguish corrected printable regions from an older catalog entry.
struct LabelPriceRasterKey: Hashable {
    let paperSize: InventoryLabelSize
    let pricePosition: String
    let priceText: String
    let designID: UUID?
    private let sellerName: String?
    private let condition: String?

    init(paperSize: InventoryLabelSize, pricePosition: LabelPricePosition, priceText: String, designID: UUID? = nil,
         sellerName: String? = nil, condition: String? = nil) {
        self.paperSize = paperSize
        self.pricePosition = pricePosition.rawValue
        self.priceText = priceText
        self.designID = designID
        self.sellerName = sellerName
        self.condition = condition
    }

    /// The cache lives inside one synchronous preparation. A design ID always
    /// refers to the same saved artwork until that operation returns.
    init?(_ draft: InventoryLabelDraft) {
        guard let price = draft.priceText else { return nil }
        if let design = draft.design {
            for element in design.elements {
                switch element.kind {
                case .price, .text, .logo, .horizontalLine, .verticalLine: continue
                case .name, .set, .number, .condition, .grade: return nil
                }
            }
        } else if !draft.usesPricePosition { return nil }
        self.init(paperSize: draft.paperSize, pricePosition: draft.pricePosition,
                  priceText: price, designID: draft.design?.id, sellerName: draft.sellerName,
                  condition: draft.sellerName == nil ? nil : draft.condition)
    }
}

/// One lot can be selected from more than one location. Use the same resolution
/// for the inline sample, review, price editor and final physical copies.
@MainActor struct InventoryTagLayouts {
    let choice: PriceTagDesignChoice
    let location: ShowInventoryLocation
    let selected: SelectedInventoryLabelBatch?
    let store: PriceTagDesignStore

    func locations(for draft: InventoryLabelDraft) -> [ShowInventoryLocation] {
        selected?.allocations[draft.id]?.map { $0.key.location } ?? [location]
    }

    func configured(_ draft: InventoryLabelDraft, at destination: ShowInventoryLocation? = nil) -> InventoryLabelDraft {
        let scope = destination ?? selected?.allocations[draft.id]?.first?.key.location ?? location
        return store.configured(draft, for: scope, using: choice)
    }

    /// Render the complete batch before saving approvals. An unreadable field on
    /// the last card must not change earlier prices or replace a waiting queue.
    func prepare(_ drafts: [InventoryLabelDraft], metrics: inout LabelPreparationMetrics) throws
        -> [ShowInventorySelectionKey: LabelRaster] {
        var result: [ShowInventorySelectionKey: LabelRaster] = [:]
        var branded: [LabelPriceRasterKey: LabelRaster] = [:]
        for item in drafts {
            for scope in locations(for: item) {
                let draft = configured(item, at: scope)
                let key = ShowInventorySelectionKey(lotID: item.id, location: scope)
                let priceKey = LabelPriceRasterKey(draft)
                if let priceKey, let cached = branded[priceKey] {
                    result[key] = cached
                    metrics.reusedRaster()
                    continue
                }
                do {
                    let raster = try metrics.measure(.render) { try InventoryLabelRenderer.renderRaster(draft) }
                    result[key] = raster
                    if let priceKey { branded[priceKey] = raster }
                } catch {
                    throw PriceTagDesignError("\(draft.cardName) · \(scope.title) · \(draft.styleTitle)\n\(error.localizedDescription)")
                }
            }
        }
        return result
    }
}
