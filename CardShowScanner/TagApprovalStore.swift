import Foundation
import Observation

/// Per-copy pricing settings. A missing profit target remains unknown until the
/// user chooses one; it must never silently become a zero-profit policy.
struct TagPricingPreferences: Codable, Equatable, Sendable {
    var minimumDesiredProfitCents: Int64? = nil
    var allocatedExpensesCents: Int64 = 0
    var fixedPaymentFeeCents: Int64 = 0
    /// A fraction, for example 0.029 for a 2.9% payment fee.
    var percentagePaymentFee: Decimal = 0
    var enableTwoFiveForNine = false
    var enableThreeFiveForThirteen = false
    var allowPromotionStacking = false

    /// Use the same first-copy remainder allocation as an actual checkout.
    /// For a bundle, averaging its consumed basis lets the bundle calculation
    /// recover the exact selected total without rounding every copy upward.
    func profitInputs(for item: ShowInventoryItem, quantity: Int = 1) -> TagProfitInputs {
        let acquisitionCost: Decimal?
        if quantity > 0,
           let cents = try? ShowCostBasisMath.consumedCost(totalCostCents: item.remainingCostCents,
                quantity: item.quantity, consumedQuantity: quantity) {
            acquisitionCost = ShowBudgetMoney.decimal(cents) / Decimal(quantity)
        } else {
            acquisitionCost = nil
        }
        return profitInputs(acquisitionCost: acquisitionCost)
    }

    func profitInputs(acquisitionCost: Decimal?) -> TagProfitInputs {
        TagProfitInputs(acquisitionCost: acquisitionCost,
            allocatedExpenses: ShowBudgetMoney.decimal(allocatedExpensesCents),
            minimumDesiredProfit: minimumDesiredProfitCents.map(ShowBudgetMoney.decimal),
            fixedPaymentFee: ShowBudgetMoney.decimal(fixedPaymentFeeCents),
            percentagePaymentFee: percentagePaymentFee)
    }

    fileprivate func validate() throws {
        guard minimumDesiredProfitCents.map(ShowBudgetMoney.isValid) ?? true,
              ShowBudgetMoney.isValid(allocatedExpensesCents),
              ShowBudgetMoney.isValid(fixedPaymentFeeCents),
              !percentagePaymentFee.isNaN,
              percentagePaymentFee >= 0, percentagePaymentFee < 1 else {
            throw TagApprovalStoreFailure.invalidPreferences
        }
    }
}

struct TagApprovalRequest: Equatable, Sendable {
    let id: UUID
    let approvedTag: StickerPrice
    let currentMarket: Decimal?
    let isManualOverride: Bool
    let scanOperationID: UUID?

    init(id: UUID, approvedTag: StickerPrice, currentMarket: Decimal?, isManualOverride: Bool = false,
         scanOperationID: UUID? = nil) {
        self.id = id
        self.approvedTag = approvedTag
        self.currentMarket = currentMarket
        self.isManualOverride = isManualOverride
        self.scanOperationID = scanOperationID
    }
}

/// Approval and physical-label history are separate from financial receipts.
struct TagApprovalRecord: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var approvedTag: StickerPrice
    /// Identifies this price cycle so an older completed queue cannot confirm
    /// a later return to the same numeric tag.
    var priceRevisionID: UUID
    var marketAtLastApproval: Decimal?
    var isManualOverride: Bool
    var approvedAt: Date
    var lastPrintedTag: StickerPrice?
    var lastPrintedAt: Date?
    /// A label batch can choose a replacement price for only the affected
    /// copies. This must not retire the same scan's retained sticker evidence.
    var scanOperationID: UUID? = nil
    /// Modern ordinary queues retain their exact stock/version evidence separately.
    var ordinaryPrintBatchID: UUID? = nil

    var needsLabels: Bool {
        approvedTag != lastPrintedTag
    }
}

enum TagApprovalStoreFailure: LocalizedError, Equatable, Sendable {
    case notLoaded, invalidApproval, invalidPreferences, invalidSelection
    case duplicateIdentity, tooManyRecords, invalidVersion, fileTooLarge, loadFailed, saveFailed

    var errorDescription: String? {
        switch self {
        case .notLoaded:
            return "Saved tag approvals are unavailable. Retry loading them before making changes. Your saved file has been kept."
        case .invalidApproval:
            return "Review the approved tags and market values. Individual tags must use nonnegative whole-dollar prices."
        case .invalidPreferences:
            return "Enter valid nonnegative pricing costs and a payment percentage below 100%."
        case .invalidSelection:
            return "Select approved tags before marking them labeled."
        case .duplicateIdentity:
            return "Tag approvals contain a duplicate inventory identifier. Your saved file has been kept."
        case .tooManyRecords:
            return "There are too many saved tag approvals to update safely. Your saved file has been kept."
        case .invalidVersion:
            return "This saved tag approval file uses an unsupported format. Your saved file has been kept."
        case .fileTooLarge:
            return "The saved tag approval file is too large to open or update safely. Your saved file has been kept."
        case .loadFailed:
            return "Saved tag approvals could not be opened. Retry loading them. Your saved file has been kept."
        case .saveFailed:
            return "Tag approvals could not be saved. Reload them before continuing."
        }
    }
}

private struct TagApprovalFile: Codable {
    var version = 1
    var records: [TagApprovalRecord] = []
    var preferences = TagPricingPreferences()
    var rescanReplacementHistory: RescanReplacementHistory? = nil
    var scanReplacementHistory: [RescanReplacementHistory]? = nil
    var ordinaryPrintHistory: [OrdinaryLabelPrintRun]? = nil
    var replacementHistory: [RescanReplacementHistory] {
        (scanReplacementHistory ?? []) + (rescanReplacementHistory.map { [$0] } ?? [])
    }
}

struct OrdinaryLabelCoverage: Equatable {
    var printed = 0
    var currentPrice = 0
    /// Included in printed. Missing Tags specifically assigned these copies
    /// beyond the stickers already seen in the current physical scan.
    var printedBeyondScan = 0
}

/// Frozen once per lot in a prepared ordinary batch. Only modes which
/// deliberately target remaining copies may advance the corresponding offset.
struct OrdinaryLabelPrintBasis: Codable, Equatable, Sendable {
    let id: UUID
    let inventoryID: UUID
    let preparedAt: Date
    let scopeID: ShowInventorySource.ID?
    let stockVersion: Int
    let stockQuantity: Int
    let scopedQuantity: Int
    let priorWholeLotTag: StickerPrice?
    let approvalRevision: UUID?
    let printedFloor: Int
    let printedOffset: Int
    let currentPriceOffset: Int
    let targetsUnprinted: Bool
    let scanOperationID: UUID?
    let beyondScanOffset: Int
    /// Omitted in older queues, which described the combined inventory.
    var inventoryLocation: ShowInventoryLocation? = nil
    /// Other inventories can still rely on an earlier whole-lot observation
    /// when only some of its copies receive a new sticker.
    var priorWholeStockVersion: Int? = nil

    var isValid: Bool {
        preparedAt.timeIntervalSinceReferenceDate.isFinite && stockVersion >= 0 &&
            (1...ShowBudgetBook.maximumQuantity).contains(stockQuantity) &&
            (1...stockQuantity).contains(scopedQuantity) && (0...scopedQuantity).contains(printedFloor) &&
            (0...printedFloor).contains(printedOffset) && (0...printedFloor).contains(currentPriceOffset) &&
            (0...printedFloor).contains(beyondScanOffset) && (scanOperationID != nil || beyondScanOffset == 0) &&
            (priorWholeStockVersion.map { $0 >= stockVersion && priorWholeLotTag != nil } ?? true)
    }
}

private struct OrdinaryLabelPrintRun: Codable, Equatable {
    let basis: OrdinaryLabelPrintBasis
    let revision: UUID?
    let sticker: StickerPrice?
    var completed: Set<Int>
    var recordedAt: Date

    var printed: Int { max(basis.printedFloor, min(basis.scopedQuantity, basis.printedOffset + completed.count)) }
    var priced: Int { min(basis.scopedQuantity, basis.currentPriceOffset + completed.count) }
}

struct ScannedReplacementPrint: Equatable {
    let tag: StickerPrice
    let copies: Int
    let totalCopies: Int
    let stockQuantity: Int?
}

/// Keep each scan operation's completed physical copies. Queue entry IDs
/// make observing an incremental print or reopening the saved queue idempotent.
private struct RescanReplacementHistory: Codable {
    struct Copy: Codable {
        let queueEntryID: UUID
        let inventoryID: UUID
        let pricingRevisionID: UUID
        var tag: StickerPrice? = nil
        var recordedAt: Date? = nil
        var stockQuantity: Int? = nil
    }

    let rescanID: UUID
    var copies: [Copy]
}

/// Only explicit approval changes the market baseline. Loading a quote or an old
/// print queue never creates an approval, and queue cleanup never erases history.
@MainActor @Observable final class TagApprovalStore {
    typealias Reader = @MainActor (URL) throws -> Data?
    typealias Writer = @MainActor (Data, URL) throws -> Void
    typealias Clock = @MainActor () -> Date

    static var shared: TagApprovalStore { InventoryProfiles.shared.resources.approvals }
    static let maximumRecords = 100_000
    static let maximumBytes = 32 * 1_024 * 1_024

    private(set) var records: [TagApprovalRecord] = []
    private(set) var preferences = TagPricingPreferences()
    private(set) var isLoaded = false
    private(set) var error: String?
    private var legacyRescanHistory: RescanReplacementHistory?
    private var scanReplacementHistory: [RescanReplacementHistory] = []
    private var ordinaryPrintHistory: [OrdinaryLabelPrintRun] = []
    @ObservationIgnored private var recordsByID: [UUID: TagApprovalRecord] = [:]

    private let url: URL
    private let read: Reader
    private let write: Writer
    private let now: Clock

    init(url: URL? = nil, read: Reader? = nil, write: Writer? = nil, now: @escaping Clock = { Date() }) {
        self.url = url ?? Self.defaultURL
        self.read = read ?? Self.readFile
        self.write = write ?? Self.writeFile
        self.now = now
        reload()
    }

    func record(for id: UUID) -> TagApprovalRecord? {
        // Register the observable collection read while keeping repeated row
        // lookups constant-time during inventory pricing and sorting.
        _ = records
        return recordsByID[id]
    }

    func reload() {
        do {
            var saved = TagApprovalFile()
            if let data = try read(url) {
                guard data.count <= Self.maximumBytes else { throw TagApprovalStoreFailure.fileTooLarge }
                saved = try JSONDecoder().decode(TagApprovalFile.self, from: data)
                guard saved.version == 1 else { throw TagApprovalStoreFailure.invalidVersion }
                try Self.validate(saved)
            }
            publish(saved)
            isLoaded = true
            error = nil
        } catch {
            isLoaded = false
            self.error = (error as? TagApprovalStoreFailure)?.errorDescription
                ?? TagApprovalStoreFailure.loadFailed.errorDescription
        }
    }

    /// Every approval resets the baseline to the current quote, including a
    /// retained tag or manual override. Explicit physical-sticker confirmations
    /// can be saved in the same atomic update. Only changed tag values are returned.
    @discardableResult
    func approve(_ requests: [TagApprovalRequest], keepingExistingStickerIDs: Set<UUID> = []) throws -> [UUID] {
        try requireWritable()
        let requestIDs = Set(requests.map(\.id))
        guard requestIDs.count == requests.count else {
            throw TagApprovalStoreFailure.duplicateIdentity
        }
        guard keepingExistingStickerIDs.isSubset(of: requestIDs) else {
            throw TagApprovalStoreFailure.invalidSelection
        }
        for request in requests {
            try Self.validate(tag: request.approvedTag)
            try Self.validate(market: request.currentMarket)
        }
        guard !requests.isEmpty else { return [] }
        let timestamp = now()
        var next = records
        let indicesByID = Dictionary(uniqueKeysWithValues: next.enumerated().map { ($0.element.id, $0.offset) })
        var changed: [UUID] = []
        for request in requests {
            let index: Int
            if let existing = indicesByID[request.id] {
                index = existing
                if next[index].approvedTag != request.approvedTag {
                    changed.append(request.id)
                    next[index].priceRevisionID = UUID()
                }
                next[index].approvedTag = request.approvedTag
                next[index].marketAtLastApproval = request.currentMarket
                next[index].isManualOverride = request.isManualOverride
                next[index].approvedAt = timestamp
                next[index].scanOperationID = nil
            } else {
                index = next.count
                changed.append(request.id)
                next.append(TagApprovalRecord(id: request.id, approvedTag: request.approvedTag, priceRevisionID: UUID(),
                    marketAtLastApproval: request.currentMarket, isManualOverride: request.isManualOverride,
                    approvedAt: timestamp, lastPrintedTag: nil, lastPrintedAt: nil))
            }
            if keepingExistingStickerIDs.contains(request.id), next[index].needsLabels {
                next[index].lastPrintedTag = next[index].approvedTag
                next[index].lastPrintedAt = timestamp
                next[index].ordinaryPrintBatchID = nil
            }
        }
        try commit(next, preferences: preferences)
        return changed
    }

    /// Bind selected sticker prices to immutable queue revisions. Reprinting an
    /// unchanged price is passive: its review baseline, approval metadata and
    /// physical-label history remain exact, without another disk write. New or
    /// explicitly changed prices create the same price cycle as an approval.
    func prepareForPrinting(_ requests: [TagApprovalRequest], keepingExistingStickerIDs: Set<UUID> = [],
                            stock: ShowBudgetStore? = nil) throws {
        try requireWritable()
        let requestIDs = Set(requests.map(\.id))
        guard requestIDs.count == requests.count else { throw TagApprovalStoreFailure.duplicateIdentity }
        guard keepingExistingStickerIDs.isSubset(of: requestIDs) else {
            throw TagApprovalStoreFailure.invalidSelection
        }
        // Validate the complete batch even when some unchanged records will
        // ignore a newer quote or manual flag. No partial binding is published.
        for request in requests {
            try Self.validate(tag: request.approvedTag)
            try Self.validate(market: request.currentMarket)
        }
        guard !requests.isEmpty else { return }
        var reconfirm = Set<UUID>()
        if let stock, !keepingExistingStickerIDs.isEmpty {
            let quantities = Dictionary(uniqueKeysWithValues: stock.inventory
                .filter { keepingExistingStickerIDs.contains($0.id) && $0.quantity > 0 }.map { ($0.id, $0.quantity) })
            let coverage = ordinaryLabelCoverage(in: stock, scopeID: nil, scopedQuantities: quantities)
            reconfirm = Set(quantities.keys.filter { coverage[$0]?.currentPrice != quantities[$0] })
        }
        let timestamp = now()
        var next = records
        let indicesByID = Dictionary(uniqueKeysWithValues: next.enumerated().map { ($0.element.id, $0.offset) })
        var changed = false
        for request in requests {
            let index: Int
            if let existing = indicesByID[request.id] {
                index = existing
                if next[index].approvedTag != request.approvedTag {
                    next[index].approvedTag = request.approvedTag
                    next[index].priceRevisionID = UUID()
                    next[index].marketAtLastApproval = request.currentMarket
                    next[index].isManualOverride = request.isManualOverride
                    next[index].approvedAt = timestamp
                    next[index].scanOperationID = request.scanOperationID
                    changed = true
                }
            } else {
                index = next.count
                next.append(TagApprovalRecord(id: request.id, approvedTag: request.approvedTag, priceRevisionID: UUID(),
                    marketAtLastApproval: request.currentMarket, isManualOverride: request.isManualOverride,
                    approvedAt: timestamp, lastPrintedTag: nil, lastPrintedAt: nil, scanOperationID: request.scanOperationID))
                changed = true
            }
            // This remains an explicit confirmation that physical stickers
            // already exist, separate from merely preparing a print queue.
            if keepingExistingStickerIDs.contains(request.id), next[index].needsLabels || reconfirm.contains(request.id) {
                next[index].lastPrintedTag = next[index].approvedTag
                next[index].lastPrintedAt = timestamp
                next[index].ordinaryPrintBatchID = nil
                changed = true
            }
        }
        if changed { try commit(next, preferences: preferences) }
    }

    func updatePreferences(_ next: TagPricingPreferences) throws {
        try requireWritable()
        try next.validate()
        guard next != preferences else { return }
        try commit(records, preferences: next)
    }

    /// A lot is labeled after every queued copy at its current approved price
    /// completes in its current price cycle. Legacy queues and older cycles
    /// cannot acknowledge a newer approval, even at the same numeric price.
    func observeCompletedQueue(_ entries: [LabelQueueEntry], currentRescanID: UUID? = nil,
                               scannedStock: [UUID: (recordedAt: Date, copies: Int)] = [:],
                               stock: ShowBudgetStore? = nil) throws {
        let inventoryEntries = entries.filter {
            $0.ordinaryPrint == nil && $0.source != .custom && $0.stickerTag != nil && $0.replacementOperationID == nil
        }
        let proofs = replacementProofs(from: entries, currentRescanID: currentRescanID)
        let completed = entries.filter { $0.ordinaryPrint != nil && $0.state == .completed }
        guard !inventoryEntries.isEmpty || !proofs.isEmpty || !completed.isEmpty else { return }
        try requireWritable()
        var grouped: [UUID: [LabelQueueEntry]] = [:]
        for entry in inventoryEntries {
            guard let inventoryID = entry.inventoryID else { throw TagApprovalStoreFailure.invalidSelection }
            grouped[inventoryID, default: []].append(entry)
        }
        var next = records
        let timestamp = now()
        var changed = false
        if !grouped.isEmpty {
            for index in next.indices {
                guard let lotEntries = grouped[next[index].id] else { continue }
                let matching = lotEntries.filter {
                    $0.stickerTag == next[index].approvedTag && $0.pricingRevisionID == next[index].priceRevisionID
                }
                guard !matching.isEmpty, matching.allSatisfy({ $0.state == .completed }) else { continue }
                let supersedesScan = scannedStock[next[index].id].map { scan in
                    matching.count == scan.copies && (next[index].lastPrintedAt ?? .distantPast) < scan.recordedAt
                } ?? false
                guard next[index].needsLabels || supersedesScan else { continue }
                next[index].lastPrintedTag = next[index].approvedTag
                next[index].lastPrintedAt = timestamp
                next[index].ordinaryPrintBatchID = nil
                changed = true
            }
        }
        var ordinary = ordinaryPrintHistory
        if !completed.isEmpty {
            let affected = Self.mergeOrdinary(completed, into: &ordinary, at: timestamp)
            changed = changed || !affected.isEmpty
            let recordIndices = Dictionary(uniqueKeysWithValues: next.indices.map { (next[$0].id, $0) })
            for position in affected.sorted() {
                let run = ordinary[position], basis = run.basis
                guard let index = recordIndices[basis.inventoryID] else { continue }
                if let stock, !stock.isLoaded || Self.stockVersion(in: stock, id: basis.inventoryID, location: basis.inventoryLocation).index != basis.stockVersion {
                    continue
                }
                if let confirmed = next[index].lastPrintedAt, confirmed > basis.preparedAt,
                   next[index].ordinaryPrintBatchID != basis.id { continue }
                let wholeLot = stock?.availableInventoryQuantity(forLotID: basis.inventoryID, source: nil)
                    ?? (basis.inventoryLocation == nil ? basis.stockQuantity : 0)
                if let sticker = run.sticker, sticker == next[index].approvedTag,
                   run.revision == next[index].priceRevisionID, run.priced == wholeLot {
                    next[index].lastPrintedTag = sticker
                    next[index].lastPrintedAt = timestamp
                    next[index].ordinaryPrintBatchID = basis.id
                } else if let previous = next[index].lastPrintedTag, previous != run.sticker {
                    // A partial run at a different (or write-in) price can no
                    // longer establish one printed sticker for the whole lot.
                    next[index].lastPrintedTag = nil
                    next[index].lastPrintedAt = nil
                    next[index].ordinaryPrintBatchID = basis.id
                }
            }
        }
        var history = Dictionary(uniqueKeysWithValues: scanReplacementHistory.map { ($0.rescanID, $0.copies) })
        var legacy = legacyRescanHistory
        var seen = Set(scanReplacementHistory.flatMap(\.copies).map(\.queueEntryID))
        for (operationID, copy, isLegacy) in proofs where seen.insert(copy.queueEntryID).inserted {
            if isLegacy {
                var existing = legacy.flatMap { $0.rescanID == operationID ? $0.copies : nil } ?? []
                if !existing.contains(where: { $0.queueEntryID == copy.queueEntryID }) {
                    existing.append(copy)
                    legacy = RescanReplacementHistory(rescanID: operationID, copies: existing)
                    changed = true
                }
            } else {
                history[operationID, default: []].append(copy)
                changed = true
            }
        }
        if changed {
            try commit(TagApprovalFile(records: next, preferences: preferences,
                rescanReplacementHistory: legacy,
                scanReplacementHistory: history.map { RescanReplacementHistory(rescanID: $0.key, copies: $0.value) },
                ordinaryPrintHistory: ordinary))
        }
    }

    func completedRescanReplacements(rescanID: UUID, queueEntries: [LabelQueueEntry] = []) -> [UUID: Int] {
        completedScanReplacements(operationIDs: [rescanID], queueEntries: queueEntries,
            currentRescanID: rescanID)[rescanID] ?? [:]
    }

    func completedScanReplacements(operationIDs: Set<UUID>, queueEntries: [LabelQueueEntry] = [],
                                   currentRescanID: UUID? = nil) -> [UUID: [UUID: Int]] {
        let history = scanReplacementHistory + (legacyRescanHistory.map { [$0] } ?? [])
        let saved = history.filter { operationIDs.contains($0.rescanID) }
            .flatMap { history in history.copies.map { (history.rescanID, $0) } }
        let queued = replacementProofs(from: queueEntries, currentRescanID: currentRescanID).map { ($0.0, $0.1) }
        var seen: Set<UUID> = []
        var counts: [UUID: [UUID: Int]] = [:]
        // Include the saved queue if an approval-file write needs a retry.
        // A copy present in both files still counts once.
        for (operationID, copy) in saved + queued {
            guard operationIDs.contains(operationID), let approval = record(for: copy.inventoryID),
                  approval.priceRevisionID == copy.pricingRevisionID, copy.tag.map({ $0 == approval.approvedTag }) ?? true,
                  seen.insert(copy.queueEntryID).inserted else { continue }
            counts[operationID, default: [:]][copy.inventoryID, default: 0] += 1
        }
        return counts
    }

    /// Historical display keeps the last physically confirmed replacement
    /// price even when a newer approval is awaiting its own print run.
    func lastScannedReplacementTags(operationIDs: Set<UUID>, queueEntries: [LabelQueueEntry]) -> [UUID: [UUID: ScannedReplacementPrint]] {
        guard !operationIDs.isEmpty else { return [:] }
        var seen = Set<UUID>()
        var result: [UUID: [UUID: ScannedReplacementPrint]] = [:]
        let stored = scanReplacementHistory.filter { operationIDs.contains($0.rescanID) }
            .flatMap { history in history.copies.map { (history.rescanID, $0) } }
        let queued = replacementProofs(from: queueEntries, currentRescanID: nil).map { ($0.0, $0.1) }
        let operations = Dictionary(grouping: stored + queued, by: { $0.0 })
        for (operationID, entries) in operations where operationIDs.contains(operationID) {
            let copies = entries.map { $0.1 }.filter { seen.insert($0.queueEntryID).inserted }
            let lots = Dictionary(grouping: copies, by: \.inventoryID)
            for (inventoryID, lot) in lots {
                guard let latest = lot.max(by: { ($0.recordedAt ?? .distantPast) < ($1.recordedAt ?? .distantPast) }) else { continue }
                let approval = record(for: inventoryID)
                guard let sticker = latest.tag ?? (approval?.priceRevisionID == latest.pricingRevisionID ? approval?.approvedTag : nil)
                else { continue }
                let copies = lot.filter { $0.pricingRevisionID == latest.pricingRevisionID }.count
                let stock = latest.stockQuantity.flatMap { quantity in
                    lot.allSatisfy { $0.stockQuantity == quantity } ? quantity : nil
                }
                result[operationID, default: [:]][inventoryID] = ScannedReplacementPrint(tag: sticker, copies: copies,
                    totalCopies: lot.count, stockQuantity: stock)
            }
        }
        return result
    }

    private func replacementProofs(from entries: [LabelQueueEntry],
                                   currentRescanID: UUID?) -> [(UUID, RescanReplacementHistory.Copy, Bool)] {
        let timestamp = now()
        return entries.compactMap { entry in
            guard entry.source == .inventory, let operationID = entry.replacementOperationID,
                  entry.showScanOperationID != nil || operationID == currentRescanID, entry.state == .completed,
                  let id = entry.inventoryID, let approval = record(for: id),
                  let revision = entry.pricingRevisionID, let tag = entry.stickerTag else { return nil }
            if entry.showScanOperationID == nil && (revision != approval.priceRevisionID || tag != approval.approvedTag) { return nil }
            return (operationID, RescanReplacementHistory.Copy(queueEntryID: entry.id,
                inventoryID: id, pricingRevisionID: revision, tag: tag, recordedAt: timestamp,
                stockQuantity: entry.showScanStockQuantity), entry.showScanOperationID == nil)
        }
    }

    /// An explicit physical-label confirmation for cards labeled outside the queue.
    func markLabeled(ids: Set<UUID>) throws {
        try requireWritable()
        let indices = records.indices.filter { ids.contains(records[$0].id) }
        guard !ids.isEmpty, indices.count == ids.count else {
            throw TagApprovalStoreFailure.invalidSelection
        }
        var next = records
        let timestamp = now()
        var changed = false
        for index in indices where next[index].needsLabels {
            next[index].lastPrintedTag = next[index].approvedTag
            next[index].lastPrintedAt = timestamp
            next[index].ordinaryPrintBatchID = nil
            changed = true
        }
        if changed { try commit(next, preferences: preferences) }
    }

    private func requireWritable() throws {
        guard isLoaded else { throw TagApprovalStoreFailure.notLoaded }
    }

    private func commit(_ next: [TagApprovalRecord], preferences: TagPricingPreferences) throws {
        try commit(TagApprovalFile(records: next, preferences: preferences,
            rescanReplacementHistory: legacyRescanHistory, scanReplacementHistory: scanReplacementHistory,
            ordinaryPrintHistory: ordinaryPrintHistory))
    }

    private func commit(_ next: TagApprovalFile) throws {
        try Self.validate(next)
        let data = try JSONEncoder().encode(next)
        guard data.count <= Self.maximumBytes else { throw TagApprovalStoreFailure.fileTooLarge }
        do {
            try write(data, url)
            publish(next)
            error = nil
        } catch {
            isLoaded = false
            self.error = TagApprovalStoreFailure.saveFailed.errorDescription
            throw TagApprovalStoreFailure.saveFailed
        }
    }

    private func publish(_ next: TagApprovalFile) {
        records = next.records
        recordsByID = Dictionary(uniqueKeysWithValues: next.records.map { ($0.id, $0) })
        preferences = next.preferences
        legacyRescanHistory = next.rescanReplacementHistory
        scanReplacementHistory = next.scanReplacementHistory ?? []
        ordinaryPrintHistory = next.ordinaryPrintHistory ?? []
    }

    private static func validate(_ saved: TagApprovalFile) throws {
        let records = saved.records
        guard records.count <= maximumRecords else { throw TagApprovalStoreFailure.tooManyRecords }
        let recordIDs = Set(records.map(\.id))
        guard recordIDs.count == records.count else { throw TagApprovalStoreFailure.duplicateIdentity }
        let history = saved.replacementHistory
        let ordinary = saved.ordinaryPrintHistory ?? []
        guard ordinary.count <= maximumRecords, Set(ordinary.map { $0.basis.id }).count == ordinary.count else {
            throw TagApprovalStoreFailure.tooManyRecords
        }
        for run in ordinary {
            guard run.basis.isValid, validDate(run.recordedAt), !run.completed.isEmpty,
                  run.completed.allSatisfy({ (1...InventoryLabelDraft.maximumCopies).contains($0) }),
                  (run.sticker == nil) == (run.revision == nil) else { throw TagApprovalStoreFailure.invalidApproval }
            if let tag = run.sticker { try validate(tag: tag) }
            if let previous = run.basis.priorWholeLotTag { try validate(tag: previous) }
        }
        let copies = history.flatMap(\.copies)
        guard copies.count <= maximumRecords else { throw TagApprovalStoreFailure.tooManyRecords }
        guard Set(history.map(\.rescanID)).count == history.count,
              Set(copies.map(\.queueEntryID)).count == copies.count else {
            throw TagApprovalStoreFailure.duplicateIdentity
        }
        guard history.allSatisfy({ !$0.copies.isEmpty }),
              copies.allSatisfy({ recordIDs.contains($0.inventoryID) && ($0.recordedAt.map(validDate) ?? true) }) else {
            throw TagApprovalStoreFailure.invalidApproval
        }
        for copy in copies {
            if let tag = copy.tag { try validate(tag: tag) }
            if let quantity = copy.stockQuantity, !(1...ShowBudgetBook.maximumQuantity).contains(quantity) {
                throw TagApprovalStoreFailure.invalidApproval
            }
        }
        try saved.preferences.validate()
        for record in records {
            try validate(tag: record.approvedTag)
            try validate(market: record.marketAtLastApproval)
            if let tag = record.lastPrintedTag { try validate(tag: tag) }
            guard validDate(record.approvedAt),
                  (record.lastPrintedTag == nil) == (record.lastPrintedAt == nil),
                  record.lastPrintedAt.map(validDate) ?? true else {
                throw TagApprovalStoreFailure.invalidApproval
            }
        }
    }

    private static func validate(tag: StickerPrice) throws {
        if let cents = tag.integerPriceCents {
            guard ShowBudgetMoney.isValid(cents), cents % 100 == 0 else {
                throw TagApprovalStoreFailure.invalidApproval
            }
        }
    }

    private static func validate(market: Decimal?) throws {
        guard let market else { return }
        guard !market.isNaN, market >= 0,
              market <= ShowBudgetMoney.decimal(ShowBudgetMoney.maximumCents) else {
            throw TagApprovalStoreFailure.invalidApproval
        }
    }

    private static func validDate(_ date: Date) -> Bool {
        date.timeIntervalSinceReferenceDate.isFinite && date >= .distantPast && date <= .distantFuture
    }

    private static var defaultURL: URL {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--show-transactions-ui-fixture") {
            let prefix = "--show-transactions-fixture-id="
            let argument = ProcessInfo.processInfo.arguments.first { $0.hasPrefix(prefix) }
            let token = argument.flatMap { UUID(uuidString: String($0.dropFirst(prefix.count))) } ?? UUID()
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("ShowTransactionsFixture-" + token.uuidString, isDirectory: true)
                .appendingPathComponent("tag-approvals.json")
        }
        #endif
        let directory = InventoryProfile.current.directory
        return directory.appendingPathComponent("CardShowScanner", isDirectory: true)
            .appendingPathComponent("tag-approvals.json")
    }

    private static func readFile(_ url: URL) throws -> Data? {
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: url.path) }
        catch {
            let failure = error as NSError
            if failure.domain == NSCocoaErrorDomain,
               [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code) { return nil }
            throw TagApprovalStoreFailure.loadFailed
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw TagApprovalStoreFailure.loadFailed }
        guard let size = attributes[.size] as? NSNumber,
              size.int64Value >= 0, size.int64Value <= Int64(maximumBytes) else {
            throw TagApprovalStoreFailure.fileTooLarge
        }
        let data = try Data(contentsOf: url)
        guard data.count <= maximumBytes else { throw TagApprovalStoreFailure.fileTooLarge }
        return data
    }

    private static func writeFile(_ data: Data, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

extension TagApprovalStore {
    /// A queue can report only some copies, then replay them after restart.
    /// Each batch has one immutable artwork and numbered copies for this lot.
    private static func mergeOrdinary(_ entries: [LabelQueueEntry], into runs: inout [OrdinaryLabelPrintRun],
                                      at date: Date) -> Set<Int> {
        var positions = Dictionary(uniqueKeysWithValues: runs.indices.map { (runs[$0].basis.id, $0) })
        var changed = Set<Int>()
        for entry in entries where entry.state == .completed && entry.source == .inventory {
            guard let basis = entry.ordinaryPrint, basis.isValid, basis.inventoryID == entry.inventoryID,
                  basis.inventoryLocation == entry.inventoryLocation,
                  entry.replacementOperationID == nil else { continue }
            let index: Int
            if let existing = positions[basis.id] {
                index = existing
                guard runs[index].basis == basis, runs[index].revision == entry.pricingRevisionID,
                      runs[index].sticker == entry.stickerTag else { continue }
            } else {
                index = runs.count
                positions[basis.id] = index
                runs.append(.init(basis: basis, revision: entry.pricingRevisionID, sticker: entry.stickerTag,
                    completed: [], recordedAt: date))
            }
            if runs[index].completed.insert(entry.copyNumber).inserted {
                runs[index].recordedAt = date
                changed.insert(index)
            }
        }
        return changed
    }

    private static func stockVersion(in stock: ShowBudgetStore, id: UUID, location: ShowInventoryLocation?,
                                     occupied: Set<ShowInventoryLocation>? = nil,
                                     forConfirmedStickers: Bool = false) -> (index: Int, date: Date?) {
        if let location {
            return stock.labelStockVersion(for: id, location: location, forConfirmedStickers: forConfirmedStickers)
        }
        let places = occupied ?? stock.inventory.first(where: { $0.id == id })?.allocatedLocations ?? []
        return places.lazy.map { stock.labelStockVersion(for: id, location: $0, forConfirmedStickers: forConfirmedStickers) }
            .max(by: { $0.index < $1.index }) ?? stock.labelStockVersion(for: id, forConfirmedStickers: forConfirmedStickers)
    }

    func ordinaryLabelCoverage(in stock: ShowBudgetStore, scopeID: ShowInventorySource.ID?,
                               scopedQuantities: [UUID: Int], queueEntries: [LabelQueueEntry] = [],
                               location: ShowInventoryLocation? = nil) -> [UUID: OrdinaryLabelCoverage] {
        guard isLoaded, stock.isLoaded, !scopedQuantities.isEmpty else { return [:] }
        var runs = ordinaryPrintHistory
        if queueEntries.contains(where: { $0.ordinaryPrint != nil && $0.state == .completed }) {
            _ = Self.mergeOrdinary(queueEntries, into: &runs, at: now())
        }
        let byLot = Dictionary(grouping: runs, by: { $0.basis.inventoryID })
        let places = location.map { Set([$0]) } ?? stock.inventory.reduce(into: Set<ShowInventoryLocation>()) { result, item in
            if scopedQuantities[item.id] != nil { result.formUnion(item.allocatedLocations) }
        }
        let scans = Dictionary(uniqueKeysWithValues: places.map { place in
            (place, Dictionary(uniqueKeysWithValues: stock.inventoryTagResults(in: place).map { ($0.row.inventoryID, $0.operationID) }))
        })
        var coverage: [UUID: OrdinaryLabelCoverage] = [:]
        for item in stock.inventory {
            let available = location.map { item.quantity(in: $0) } ?? item.quantity
            guard let cap = scopedQuantities[item.id], cap > 0, cap <= available else { continue }
            let record = record(for: item.id)
            let occupied = item.allocatedLocations
            let combinedVersion = Self.stockVersion(in: stock, id: item.id, location: nil, occupied: occupied)
            let confirmedVersion = Self.stockVersion(in: stock, id: item.id, location: nil, occupied: occupied,
                                                     forConfirmedStickers: true)
            func stickerBoundary(_ place: ShowInventoryLocation?) -> (index: Int, date: Date?) {
                place.map { stock.labelStockVersion(for: item.id, location: $0, forConfirmedStickers: true) } ?? confirmedVersion
            }
            let sourceQuantity = stock.availableInventoryQuantity(forLotID: item.id, source: scopeID)
            let proofs = (byLot[item.id] ?? []).compactMap { run -> (run: OrdinaryLabelPrintRun, current: Bool)? in
                let basis = run.basis
                let version = basis.inventoryLocation.map { stock.labelStockVersion(for: item.id, location: $0) } ?? combinedVersion
                let quantity = basis.inventoryLocation.map { item.quantity(in: $0) } ?? item.quantity
                // A completed whole-lot run must have been acknowledged while its
                // stock was current. Late queue replay cannot establish a new proof.
                let confirmed = record?.ordinaryPrintBatchID == basis.id && record?.lastPrintedTag != nil &&
                    record?.lastPrintedTag == run.sticker && basis.stockVersion < version.index &&
                    basis.stockVersion >= stickerBoundary(basis.inventoryLocation).index
                let current = basis.stockQuantity == quantity && (basis.stockVersion == version.index || confirmed)
                return current || basis.priorWholeStockVersion != nil ? (run, current) : nil
            }
            func projected(_ place: ShowInventoryLocation?, cap: Int) -> OrdinaryLabelCoverage {
                let version = stickerBoundary(place)
                let previous = Self.legacyPrintedTag(record, stockChange: version.date)
                var result = OrdinaryLabelCoverage(printed: previous == nil ? 0 : cap,
                    currentPrice: previous != nil && previous == record?.approvedTag ? cap : 0)
                for (run, current) in proofs {
                    let basis = run.basis
                    if previous != nil, let confirmedAt = record?.lastPrintedAt, basis.preparedAt < confirmedAt { continue }
                    // Only the copies that cannot fit outside the requested
                    // source and physical inventory are guaranteed to overlap.
                    let sameLocation = place == basis.inventoryLocation
                    let population = sameLocation ? basis.stockQuantity : item.quantity
                    let possibleSource = sameLocation ? basis.scopedQuantity : sourceQuantity
                    let outside = max(0, (scopeID == basis.scopeID ? possibleSource : population) - cap)
                    if let whole = basis.priorWholeLotTag {
                        let otherCopiesUnchanged = basis.priorWholeStockVersion.map { version.index <= $0 } ?? false
                        let known: Int
                        if otherCopiesUnchanged || (current && (basis.inventoryLocation == nil || sameLocation)) { known = cap }
                        else if current && place == nil { known = max(0, cap - (item.quantity - basis.stockQuantity)) }
                        else { known = 0 }
                        result.printed = max(result.printed, known)
                        if whole == record?.approvedTag, basis.approvalRevision == record?.priceRevisionID {
                            result.currentPrice = max(result.currentPrice, known)
                        }
                    }
                    guard current else { continue }
                    if let place, let origin = basis.inventoryLocation, place != origin { continue }
                    result.printed = max(result.printed, min(cap, run.printed - outside))
                    let scanLocation = basis.inventoryLocation ?? place ?? (occupied.count == 1 ? occupied.first : nil)
                    if basis.targetsUnprinted, let id = basis.scanOperationID, let scanLocation,
                       scans[scanLocation]?[item.id] == id {
                        let targeted = min(basis.scopedQuantity, basis.beyondScanOffset + run.completed.count)
                        result.printedBeyondScan = max(result.printedBeyondScan, min(cap, targeted - outside))
                    }
                    if let revision = run.revision, revision == record?.priceRevisionID, run.sticker == record?.approvedTag {
                        result.currentPrice = max(result.currentPrice, min(cap, run.priced - outside))
                        result.printed = max(result.printed, result.currentPrice)
                    } else if run.sticker != record?.approvedTag, !basis.targetsUnprinted {
                        result.currentPrice = max(0, result.currentPrice - run.completed.count)
                    }
                }
                return result
            }
            var result = projected(location, cap: cap)
            if location == nil, proofs.contains(where: { $0.run.basis.inventoryLocation != nil }) {
                let outside = max(0, sourceQuantity - cap)
                var disjoint = OrdinaryLabelCoverage()
                for place in occupied {
                    let local = stock.availableInventoryQuantity(forLotID: item.id, source: scopeID, location: place)
                    guard local > 0 else { continue }
                    let proof = projected(place, cap: local)
                    disjoint.printed += proof.printed
                    disjoint.currentPrice += proof.currentPrice
                    disjoint.printedBeyondScan += proof.printedBeyondScan
                }
                result.printed = max(result.printed, min(cap, disjoint.printed - outside))
                result.currentPrice = max(result.currentPrice, min(cap, disjoint.currentPrice - outside))
                result.printedBeyondScan = max(result.printedBeyondScan, min(cap, disjoint.printedBeyondScan - outside))
            }
            coverage[item.id] = result
        }
        return coverage
    }

    func ordinaryPrintBases(in stock: ShowBudgetStore, scopeID: ShowInventorySource.ID?,
                            scopedQuantities: [UUID: Int], mode: InventoryLabelBatchMode,
                            queueEntries: [LabelQueueEntry] = [], location: ShowInventoryLocation? = nil) -> [UUID: OrdinaryLabelPrintBasis] {
        let coverage = ordinaryLabelCoverage(in: stock, scopeID: scopeID, scopedQuantities: scopedQuantities,
            queueEntries: queueEntries, location: location)
        var scansByLocation: [ShowInventoryLocation: [UUID: UUID]] = [:]
        var bases: [UUID: OrdinaryLabelPrintBasis] = [:]
        for item in stock.inventory {
            guard let proof = coverage[item.id], let cap = scopedQuantities[item.id] else { continue }
            let occupied = item.allocatedLocations
            let record = record(for: item.id)
            let wholeVersion = Self.stockVersion(in: stock, id: item.id, location: nil, occupied: occupied)
            let version = location.map { stock.labelStockVersion(for: item.id, location: $0) } ?? wholeVersion
            let scanOperation: UUID?
            if let scanLocation = location ?? (occupied.count == 1 ? occupied.first : nil) {
                if scansByLocation[scanLocation] == nil {
                    scansByLocation[scanLocation] = Dictionary(uniqueKeysWithValues: stock.inventoryTagResults(in: scanLocation).map {
                        ($0.row.inventoryID, $0.operationID)
                    })
                }
                scanOperation = scansByLocation[scanLocation]?[item.id]
            } else { scanOperation = nil }
            let confirmedVersion = Self.stockVersion(in: stock, id: item.id, location: nil, occupied: occupied,
                                                     forConfirmedStickers: true)
            let priorWhole = Self.legacyPrintedTag(record, stockChange: confirmedVersion.date)
            bases[item.id] = .init(id: UUID(), inventoryID: item.id, preparedAt: now(), scopeID: scopeID, stockVersion: version.index,
                stockQuantity: location.map { item.quantity(in: $0) } ?? item.quantity, scopedQuantity: cap,
                priorWholeLotTag: priorWhole,
                approvalRevision: record?.priceRevisionID, printedFloor: proof.printed,
                printedOffset: mode == .unprinted ? proof.printed : 0,
                currentPriceOffset: mode == .unprinted || mode == .priceChanged ? proof.currentPrice : 0,
                targetsUnprinted: mode == .unprinted, scanOperationID: scanOperation,
                beyondScanOffset: scanOperation == nil ? 0 : proof.printedBeyondScan, inventoryLocation: location,
                priorWholeStockVersion: priorWhole != nil && location != nil ? wholeVersion.index : nil)
        }
        return bases
    }

    private static func legacyPrintedTag(_ record: TagApprovalRecord?, stockChange: Date?) -> StickerPrice? {
        guard let record, record.ordinaryPrintBatchID == nil, let date = record.lastPrintedAt,
              stockChange.map({ $0 <= date }) ?? true else { return nil }
        return record.lastPrintedTag
    }
}
