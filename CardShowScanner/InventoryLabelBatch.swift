import Foundation
import Observation

enum LabelPrintOrder: String, CaseIterable, Identifiable, Sendable {
    case cardName, priceAscending, priceDescending

    var id: Self { self }
    var title: String {
        switch self {
        case .cardName: return "Card Name"
        case .priceAscending: return "Price: Low to High"
        case .priceDescending: return "Price: High to Low"
        }
    }

    func orderedDrafts(_ drafts: [InventoryLabelDraft]) -> [InventoryLabelDraft] {
        ordered(drafts, name: { $0.cardName }, price: { Self.price($0.isBlankPrice ? nil : $0.tag) })
    }

    func orderedEntries(_ entries: [LabelQueueEntry]) -> [LabelQueueEntry] {
        ordered(entries, name: { $0.cardName }, price: { Self.price($0.stickerTag) })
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

/// This preference changes only label ordering. It never starts printing or
/// rearranges an existing queue until the user explicitly chooses an order.
@MainActor @Observable final class LabelPrintOrderPreferences {
    static let shared: LabelPrintOrderPreferences = {
        let arguments = ProcessInfo.processInfo.arguments
        let token = arguments.first(where: { $0.hasPrefix("--show-transactions-fixture-id=") })
            .map { String($0.dropFirst("--show-transactions-fixture-id=".count)) }
        let fixture = arguments.contains("--show-transactions-ui-fixture")
            ? token.flatMap { UUID(uuidString: $0)?.uuidString } : nil
        let key = "labelPrintOrder" + (fixture.map { ".fixture." + $0 } ?? "")
        return LabelPrintOrderPreferences(defaults: .standard, key: key)
    }()

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String
    var order: LabelPrintOrder {
        didSet {
            guard order != oldValue else { return }
            defaults.set(order.rawValue, forKey: key)
        }
    }

    init(defaults: UserDefaults = .standard, key: String = "labelPrintOrder") {
        self.defaults = defaults
        self.key = key
        order = defaults.string(forKey: key).flatMap(LabelPrintOrder.init(rawValue:)) ?? .cardName
    }
}

enum InventoryLabelBatchMode: String, CaseIterable, Identifiable, Sendable {
    case all, priceChanged, unprinted, custom

    var id: Self { self }
    var title: String {
        switch self {
        case .all: return "Print All"
        case .priceChanged: return "Price Changed"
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
        inventory = try byLot.values.compactMap { parts -> ShowInventoryItem? in
            guard var item = parts.first?.item else { return nil }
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
        }.sorted { $0.id.uuidString < $1.id.uuidString }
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
        guard let parts = allocations[draft.id], !parts.isEmpty else { throw SelectedInventoryLabelFailure.changed }
        return try parts.flatMap { part in
            guard let basis = bases[part.key] else { throw SelectedInventoryLabelFailure.changed }
            var scopedDraft = draft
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
        guard mode == .priceChanged || mode == .unprinted else { return Requirements() }
        let quantities = Dictionary(uniqueKeysWithValues: inventory.map { ($0.id, $0.quantity) })
        let coverage = approvals.ordinaryLabelCoverage(in: inventoryStore, scopeID: sourceID,
            scopedQuantities: quantities, queueEntries: queueEntries, location: inventoryLocation)
        let results = inventoryStore.inventoryTagResults(in: inventoryLocation)
        let restocked = inventoryStore.restockedLotsAfterTagCheck(in: inventoryLocation)
        if mode == .unprinted {
            return Requirements(unprintedCopies: unprintedCopies(inventory: inventory, results: results,
                approvals: approvals, restockedLots: restocked, printedCopies: coverage.mapValues(\.printed),
                printedBeyondScan: coverage.mapValues(\.printedBeyondScan)))
        }
        let changed = Dictionary(uniqueKeysWithValues: inventory.map { item in
            (item.id, max(0, item.quantity - (coverage[item.id]?.currentPrice ?? 0)))
        })
        return Requirements(scannedLabels: scannedLabels(inventory: inventory, results: results, approvals: approvals,
            queueEntries: queueEntries, restockedLots: restocked, liveInventory: inventoryStore.inventory(in: inventoryLocation)),
            changedCopies: changed)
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
        return inventory.filter { counts[$0.id] != nil }.sorted { left, right in
            let names = left.card.name.localizedStandardCompare(right.card.name)
            return names == .orderedSame ? left.id.uuidString < right.id.uuidString : names == .orderedAscending
        }.map { item in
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
        case .priceChanged:
            if let scan = scannedLabels[item.id] { return min(item.quantity, scan.pendingCopies) }
            if let copies = changedCopies[item.id] { return min(item.quantity, copies) }
            return store.record(for: item.id)?.needsLabels != false ? item.quantity : 0
        }
    }

    static func draft(for item: ShowInventoryItem, mode: InventoryLabelBatchMode,
                      marketQuotes: [UUID: TagMarketQuote] = [:],
                      store: TagApprovalStore? = nil,
                      scannedLabel: InventoryScannedLabelPlan? = nil) -> InventoryLabelDraft {
        let store = store ?? .shared
        if mode == .priceChanged, let scannedLabel {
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
                              liveInventory: [ShowInventoryItem]? = nil) -> [UUID: InventoryScannedLabelPlan] {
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
            let outsideScope = max(0, quantity - scoped)
            return (row.inventoryID, InventoryScannedLabelPlan(result: result, stockQuantity: quantity,
                keepCopies: max(0, keep - outsideScope), pendingCopies: max(0, pending - outsideScope),
                reviewCopies: min(scoped, review), comparisonAvailable: comparisonAvailable))
        })
    }

    static func unprintedCopies(inventory: [ShowInventoryItem], results: [ShowInventoryTagResult],
                                approvals: TagApprovalStore, restockedLots: Set<UUID> = [],
                                printedCopies: [UUID: Int] = [:],
                                printedBeyondScan: [UUID: Int] = [:]) -> [UUID: Int] {
        let readings = Dictionary(uniqueKeysWithValues: results.map { result in
            let row = result.row
            let tagged = row.detectedTags?.reduce(0) { $0 + $1.copies } ?? 0
            return (row.inventoryID, (count: max(tagged, row.keep + row.replace), quantity: row.stockQuantity))
        })
        return Dictionary(uniqueKeysWithValues: inventory.map { item in
            let printed = printedCopies[item.id] ?? (approvals.record(for: item.id)?.lastPrintedTag == nil ? 0 : item.quantity)
            let tagged: Int
            if let reading = readings[item.id], !restockedLots.contains(item.id) {
                let outsideScope = max(0, reading.quantity - item.quantity)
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
            let version = stock.labelStockVersion(for: item.id, location: location)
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
        shouldPrint(draft, approval: approval, reprintAll: mode != .priceChanged, keepExisting: keepExisting)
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
