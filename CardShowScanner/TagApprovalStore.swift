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
        return TagProfitInputs(acquisitionCost: acquisitionCost,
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
    var replacementHistory: [RescanReplacementHistory] {
        (scanReplacementHistory ?? []) + (rescanReplacementHistory.map { [$0] } ?? [])
    }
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

    static let shared = TagApprovalStore()
    static let maximumRecords = 100_000
    static let maximumBytes = 32 * 1_024 * 1_024

    private(set) var records: [TagApprovalRecord] = []
    private(set) var preferences = TagPricingPreferences()
    private(set) var isLoaded = false
    private(set) var error: String?
    private var legacyRescanHistory: RescanReplacementHistory?
    private var scanReplacementHistory: [RescanReplacementHistory] = []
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
            }
        }
        try commit(next, preferences: preferences)
        return changed
    }

    /// Bind selected sticker prices to immutable queue revisions. Reprinting an
    /// unchanged price is passive: its review baseline, approval metadata and
    /// physical-label history remain exact, without another disk write. New or
    /// explicitly changed prices create the same price cycle as an approval.
    func prepareForPrinting(_ requests: [TagApprovalRequest], keepingExistingStickerIDs: Set<UUID> = []) throws {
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
            if keepingExistingStickerIDs.contains(request.id), next[index].needsLabels {
                next[index].lastPrintedTag = next[index].approvedTag
                next[index].lastPrintedAt = timestamp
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
                               scannedStock: [UUID: (recordedAt: Date, copies: Int)] = [:]) throws {
        let inventoryEntries = entries.filter {
            $0.source != .custom && $0.stickerTag != nil && $0.replacementOperationID == nil
        }
        let proofs = replacementProofs(from: entries, currentRescanID: currentRescanID)
        // Standalone and write-in labels carry no priced-sticker proof.
        guard !inventoryEntries.isEmpty || !proofs.isEmpty else { return }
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
                changed = true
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
                scanReplacementHistory: history.map { RescanReplacementHistory(rescanID: $0.key, copies: $0.value) }))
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
            changed = true
        }
        if changed { try commit(next, preferences: preferences) }
    }

    private func requireWritable() throws {
        guard isLoaded else { throw TagApprovalStoreFailure.notLoaded }
    }

    private func commit(_ next: [TagApprovalRecord], preferences: TagPricingPreferences) throws {
        try commit(TagApprovalFile(records: next, preferences: preferences,
            rescanReplacementHistory: legacyRescanHistory, scanReplacementHistory: scanReplacementHistory))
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
    }

    private static func validate(_ saved: TagApprovalFile) throws {
        let records = saved.records
        guard records.count <= maximumRecords else { throw TagApprovalStoreFailure.tooManyRecords }
        let recordIDs = Set(records.map(\.id))
        guard recordIDs.count == records.count else { throw TagApprovalStoreFailure.duplicateIdentity }
        let history = saved.replacementHistory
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
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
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
