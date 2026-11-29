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
    case all, priceChanged, custom

    var id: Self { self }
    var title: String {
        switch self {
        case .all: return "Print All"
        case .priceChanged: return "Price Changed"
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

/// Batch selection and draft preparation without changing inventory or stored
/// prices. Physical printing remains an explicit queue action.
@MainActor enum InventoryLabelBatch {
    private enum ScannedStock {
        case original, keep(StickerPrice), replace, review
    }

    static func selectedIDs(mode: InventoryLabelBatchMode, inventory: [ShowInventoryItem],
                            marketQuotes: [UUID: TagMarketQuote] = [:],
                            store: TagApprovalStore = .shared,
                            scannedLabels: [UUID: InventoryScannedLabelPlan] = [:]) -> Set<UUID> {
        guard mode != .custom else { return [] }
        return Set(inventory.filter { item in
            guard item.quantity > 0 else { return false }
            guard mode == .priceChanged else { return true }
            if let scan = scannedLabels[item.id] { return scan.pendingCopies > 0 }
            guard let approval = store.record(for: item.id) else { return true }
            return approval.needsLabels
        }.map(\.id))
    }

    static func drafts(mode: InventoryLabelBatchMode, inventory: [ShowInventoryItem],
                       marketQuotes: [UUID: TagMarketQuote] = [:],
                       store: TagApprovalStore = .shared,
                       scannedLabels: [UUID: InventoryScannedLabelPlan] = [:]) -> [InventoryLabelDraft] {
        let selected = selectedIDs(mode: mode, inventory: inventory, marketQuotes: marketQuotes, store: store,
            scannedLabels: scannedLabels)
        return inventory.filter { selected.contains($0.id) }.sorted { left, right in
            let names = left.card.name.localizedStandardCompare(right.card.name)
            return names == .orderedSame ? left.id.uuidString < right.id.uuidString : names == .orderedAscending
        }.map { draft(for: $0, mode: mode, marketQuotes: marketQuotes, store: store, scannedLabel: scannedLabels[$0.id]) }
    }

    static func draft(for item: ShowInventoryItem, mode: InventoryLabelBatchMode,
                      marketQuotes: [UUID: TagMarketQuote] = [:],
                      store: TagApprovalStore = .shared,
                      scannedLabel: InventoryScannedLabelPlan? = nil) -> InventoryLabelDraft {
        if mode == .priceChanged, let scannedLabel {
            return scannedDraft(for: item, plan: scannedLabel, store: store)
        }
        // Labels use the saved inventory snapshot and final stored sticker.
        // New quote snapshots never reprice cards while preparing a print job.
        var draft = InventoryLabelDraft(item: item, preferences: store.preferences,
                                        approval: store.record(for: item.id))
        // Do not clamp: existing copy/batch validation must expose oversized
        // requests instead of silently leaving physical cards unlabeled.
        draft.copies = mode == .custom ? 1 : item.quantity
        return draft
    }

    static func scannedLabels(inventory: [ShowInventoryItem], results: [ShowInventoryTagResult],
                              approvals: TagApprovalStore, queueEntries: [LabelQueueEntry],
                              restockedLots: Set<UUID> = []) -> [UUID: InventoryScannedLabelPlan] {
        let quantities = Dictionary(uniqueKeysWithValues: inventory.map { ($0.id, $0.quantity) })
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
            guard let quantity = quantities[row.inventoryID] else { return nil }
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
            return (row.inventoryID, InventoryScannedLabelPlan(result: result, stockQuantity: quantity, keepCopies: keep,
                pendingCopies: pending, reviewCopies: review, comparisonAvailable: comparisonAvailable))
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
