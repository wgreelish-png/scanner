import Foundation
import Observation

enum LabelQueueState: String, Codable, Equatable, Sendable {
    case pending, sending, completed, failed, uncertain

    var title: String {
        switch self {
        case .pending: return "Queued"
        case .sending: return "Printing"
        case .completed: return "Completed"
        case .failed: return "Not printed"
        case .uncertain: return "Check label"
        }
    }

    var isRetryable: Bool { self == .failed || self == .uncertain }
}

enum LabelQueueSource: String, Codable, Sendable {
    case inventory, custom
}

/// An immutable snapshot of one physical label. Queue work cannot change the
/// inventory lot, its asking price, or any financial record.
struct LabelQueueEntry: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    /// Missing source identifies a legacy inventory label, never a custom one.
    let source: LabelQueueSource?
    let inventoryID: UUID?
    let cardName: String
    /// A price-only sticker still needs a card identity for the on-screen
    /// printed order. Generic tags and older queues only have the saved name.
    let cardDetails: LabelCardDetails?
    /// A standalone promotion stores the whole deal total. Zero is a storage
    /// sentinel for write-in labels and the special 2 for $1 category.
    let priceCents: Int64
    let copyNumber: Int
    private(set) var scanPosition: Int? = nil

    func withScanPosition(_ position: Int) -> Self {
        var result = self
        result.scanPosition = position
        return result
    }

    let paperSize: InventoryLabelSize
    let style: InventoryLabelStyle
    let raster: LabelRaster
    /// Reference for humans only. Neither printing nor a retry consults the
    /// current version of this template or the profile's default.
    private(set) var designName: String? = nil
    var styleTitle: String { designName ?? style.title }
    /// Optional for saved queues from before durable pricing approvals existed.
    let pricingRevisionID: UUID?
    /// Explicit standalone discount category. Without a write-in flag,
    /// missing/false retains an ordinary price, including legacy $0 artwork.
    let customBulk: Bool?
    /// Optional so pre-designer snapshots still open with their original artwork.
    /// Promotional signage never participates in price approvals or list proofs.
    private(set) var promotionQuantity: Int? = nil
    /// A standalone saved-list label keeps its row as provenance, separate from inventory approvals.
    private(set) var savedListRowID: UUID? = nil
    private(set) var savedListProof: SavedListLabelProof? = nil
    // These display fields survive retirement of the price evidence. They
    // never authorize a stock change or change the printer's batch index.
    private(set) var savedListPosition: Int? = nil
    private(set) var savedListDestination: ShowInventoryLocation? = nil
    /// Graded stickers carry a card and grade in the checklist, without linking inventory.
    private(set) var isGraded: Bool? = nil
    /// A saved inventory deal is distinct from an ordinary zero-dollar sticker.
    /// Missing/false preserves the interpretation of all older queue entries.
    let inventoryBulk: Bool?
    /// New write-in labels contain no printed price. Missing/false preserves
    /// the price and exact artwork of legacy zero-dollar queue snapshots.
    let blankPrice: Bool?
    let inventoryRescanID: UUID?
    let isRescanReplacement: Bool?
    let showScanOperationID: UUID?
    let showScanStockQuantity: Int?
    private(set) var ordinaryPrint: OrdinaryLabelPrintBasis? = nil
    private(set) var inventoryLocation: ShowInventoryLocation? = nil
    private(set) var inventoryStockVersion: Int? = nil
    private(set) var inventorySourceID: ShowInventorySource.ID? = nil
    private(set) var inventorySourceQuantity: Int? = nil
    var state: LabelQueueState
    var lastIssue: LabelPrinterIssue?

    var replacementOperationID: UUID? {
        showScanOperationID ?? (isRescanReplacement == true ? inventoryRescanID : nil)
    }

    var stockLocation: ShowInventoryLocation? {
        source == .custom ? nil : inventoryLocation ?? .legacyDefault
    }

    var displayCopyNumber: Int { savedListPosition ?? savedListProof?.position ?? copyNumber }

    var copyDescription: String {
        let number = displayCopyNumber.formatted()
        guard let savedListDestination else { return number }
        return number + " · " + savedListDestination.title
    }

    func isStaleInventoryLabel(currentRescanID: UUID?, location: ShowInventoryLocation? = nil) -> Bool {
        guard let stockLocation, location.map({ $0 == stockLocation }) ?? true else { return false }
        return inventoryRescanID != currentRescanID
    }

    func matchesScannedStock(_ result: ShowInventoryTagResult, quantity: Int) -> Bool {
        let row = result.row
        return showScanOperationID == result.operationID && inventoryID == row.inventoryID &&
            row.marketReads != nil && copyNumber <= min(row.replace, quantity) &&
            quantity == (showScanStockQuantity ?? row.stockQuantity)
    }

    var priceText: String {
        if blankPrice == true { return InventoryLabelDraft.blankPriceDescription }
        if let promotionQuantity {
            return CustomPriceTagDraft.promotionText(quantity: promotionQuantity, priceCents: priceCents)
        }
        return stickerTag == .twoForOne ? StickerPrice.twoForOne.displayText : ShowBudgetMoney.decimal(priceCents).money
    }

    var stickerTag: StickerPrice? {
        guard blankPrice != true, promotionQuantity == nil else { return nil }
        let isDeal = source == .custom ? customBulk == true : inventoryBulk == true
        return isDeal ? .twoForOne : .individual(priceCents)
    }

    init(draft: InventoryLabelDraft, raster: LabelRaster, copyNumber: Int, pricingRevisionID: UUID? = nil,
         inventoryRescanID: UUID? = nil, isRescanReplacement: Bool? = nil, showScanOperationID: UUID? = nil,
         showScanStockQuantity: Int? = nil, ordinaryPrint: OrdinaryLabelPrintBasis? = nil,
         inventorySourceID: ShowInventorySource.ID? = nil, inventorySourceQuantity: Int? = nil,
         inventoryLocation: ShowInventoryLocation? = nil, inventoryStockVersion: Int? = nil) throws {
        try draft.validate()
        try raster.validate()
        guard draft.isBlankPrice || draft.tag != nil, (1...draft.copies).contains(copyNumber) else {
            throw LabelPrintQueueFailure.invalidEntry
        }
        self.id = UUID()
        self.source = .inventory
        self.inventoryID = draft.id
        self.cardName = draft.cardName
        self.cardDetails = draft.cardDetails
        self.priceCents = draft.tag?.integerPriceCents ?? 0
        self.copyNumber = copyNumber
        self.paperSize = draft.paperSize
        self.style = draft.style
        self.designName = draft.design?.name
        self.raster = raster
        self.pricingRevisionID = draft.isBlankPrice ? nil : pricingRevisionID
        self.customBulk = nil
        self.inventoryBulk = draft.isBulk ? true : nil
        self.blankPrice = draft.isBlankPrice ? true : nil
        self.inventoryRescanID = inventoryRescanID
        self.isRescanReplacement = isRescanReplacement
        self.showScanOperationID = showScanOperationID
        self.showScanStockQuantity = showScanStockQuantity
        self.ordinaryPrint = ordinaryPrint
        self.inventoryLocation = inventoryLocation ?? ordinaryPrint?.inventoryLocation
        self.inventoryStockVersion = inventoryStockVersion
        self.inventorySourceID = inventorySourceID ?? ordinaryPrint?.scopeID
        self.inventorySourceQuantity = inventorySourceQuantity ?? ordinaryPrint.flatMap { $0.scopeID == nil ? nil : $0.scopedQuantity }
        self.state = .pending
        self.lastIssue = nil
        try validate()
    }

    init(customPriceCents: Int64, raster: LabelRaster, copyNumber: Int,
         paperSize: InventoryLabelSize, isBulk: Bool = false, gradedCardName: String? = nil,
         promotionQuantity: Int? = nil, designName: String? = nil, designedTitle: String? = nil) throws {
        let genericTitle = promotionQuantity != nil ? "Custom deal" : (isBulk ? "Bulk price tag" : "Custom price tag")
        try self.init(standaloneName: gradedCardName ?? designedTitle ?? genericTitle,
                      priceCents: customPriceCents, raster: raster, copyNumber: copyNumber,
                      paper: paperSize, style: .priceOnly, isBulk: isBulk, savedRowID: nil,
                      isGraded: gradedCardName != nil, promotionQuantity: promotionQuantity,
                      designName: designName)
    }

    init(savedListDraft draft: InventoryLabelDraft, raster: LabelRaster, copyNumber: Int,
         proof: SavedListLabelProof? = nil, destination: ShowInventoryLocation? = nil) throws {
        try draft.validate()
        guard draft.isBlankPrice || draft.tag != nil, (1...draft.copies).contains(copyNumber) else {
            throw LabelPrintQueueFailure.invalidEntry
        }
        try self.init(standaloneName: draft.cardName, priceCents: draft.tag?.integerPriceCents ?? 0,
                      raster: raster, copyNumber: copyNumber, paper: draft.paperSize, style: draft.style,
                      isBulk: draft.isBulk, savedRowID: draft.id, cardDetails: draft.cardDetails, proof: proof,
                      destination: destination, designName: draft.design?.name)
    }

    private init(standaloneName: String, priceCents: Int64, raster: LabelRaster, copyNumber: Int,
                 paper: InventoryLabelSize, style: InventoryLabelStyle, isBulk: Bool, savedRowID: UUID?,
                 cardDetails: LabelCardDetails? = nil, isGraded: Bool = false, proof: SavedListLabelProof? = nil,
                 destination: ShowInventoryLocation? = nil, promotionQuantity: Int? = nil, designName: String? = nil) throws {
        self.id = UUID()
        self.source = .custom
        self.savedListRowID = savedRowID
        self.savedListProof = proof
        self.savedListPosition = proof?.position
        self.savedListDestination = destination
        self.isGraded = isGraded ? true : nil
        self.promotionQuantity = promotionQuantity
        self.designName = designName
        self.inventoryID = nil
        self.cardName = standaloneName
        self.cardDetails = cardDetails
        self.priceCents = priceCents
        self.copyNumber = copyNumber
        self.paperSize = paper
        self.style = style
        self.raster = raster
        self.pricingRevisionID = nil
        self.customBulk = isBulk ? true : nil
        self.inventoryBulk = nil
        self.blankPrice = !isBulk && promotionQuantity == nil && priceCents == 0 ? true : nil
        self.inventoryRescanID = nil
        self.isRescanReplacement = nil
        self.showScanOperationID = nil
        self.showScanStockQuantity = nil
        self.state = .pending
        self.lastIssue = nil
        try validate()
    }

    /// Keep the physical print and checklist immutable if its source copy is
    /// retired. A later print of this snapshot must not cover a new copy.
    fileprivate mutating func retireProof(rowID: UUID, remaining: Int) {
        guard state != .completed, savedListRowID == rowID,
              let proof = savedListProof, proof.position > remaining else { return }
        savedListProof = nil
    }

    func validate() throws {
        if let scanPosition, !(0..<LabelPrintQueue.maximumLabels).contains(scanPosition) {
            throw LabelPrintQueueFailure.invalidEntry
        }
        if let savedListProof {
            guard source == .custom, savedListRowID != nil, savedListProof.isValid else {
                throw LabelPrintQueueFailure.invalidEntry
            }
        }
        if savedListPosition != nil || savedListDestination != nil {
            guard source == .custom, savedListRowID != nil,
                  SavedListLabelProof.validPositions.contains(displayCopyNumber),
                  savedListProof.map({ $0.position == displayCopyNumber }) ?? true else {
                throw LabelPrintQueueFailure.invalidEntry
            }
        }
        guard isGraded != true || (source == .custom && savedListRowID == nil && customBulk != true) else {
            throw LabelPrintQueueFailure.invalidEntry
        }
        if let designName {
            guard !designName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  designName.count <= 48, designName.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw LabelPrintQueueFailure.invalidEntry
            }
        }
        if let promotionQuantity {
            guard source == .custom, savedListRowID == nil, (2...999).contains(promotionQuantity), priceCents > 0,
                  isGraded != true, blankPrice != true, customBulk != true else {
                throw LabelPrintQueueFailure.invalidEntry
            }
        }
        guard (1...InventoryLabelDraft.maximumCopies).contains(copyNumber) else {
            throw LabelPrintQueueFailure.invalidEntry
        }
        if let cardDetails {
            guard cardDetails.isValid, inventoryID != nil || savedListRowID != nil else {
                throw LabelPrintQueueFailure.invalidEntry
            }
        }
        if let inventorySourceID {
            guard source == .inventory, let inventorySourceQuantity,
                  (copyNumber...ShowBudgetBook.maximumQuantity).contains(inventorySourceQuantity) else {
                throw LabelPrintQueueFailure.invalidEntry
            }
            if let websiteID = inventorySourceID.websiteLocationID, websiteID <= 0 { throw LabelPrintQueueFailure.invalidEntry }
        } else if inventorySourceQuantity != nil {
            throw LabelPrintQueueFailure.invalidEntry
        }
        guard inventoryLocation == nil || source == .inventory else { throw LabelPrintQueueFailure.invalidEntry }
        if let inventoryStockVersion {
            guard inventoryLocation != nil, inventoryStockVersion >= 0,
                  ordinaryPrint.map({ $0.stockVersion == inventoryStockVersion }) ?? true else {
                throw LabelPrintQueueFailure.invalidEntry
            }
        }
        if let basis = ordinaryPrint {
            guard source == .inventory, replacementOperationID == nil, inventoryID == basis.inventoryID,
                  basis.isValid, basis.scopeID == inventorySourceID,
                  basis.inventoryLocation == inventoryLocation,
                  basis.scopeID == nil || basis.scopedQuantity == inventorySourceQuantity,
                  blankPrice == true || (pricingRevisionID != nil && pricingRevisionID == basis.approvalRevision)
            else { throw LabelPrintQueueFailure.invalidEntry }
        }
        guard !cardName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              cardName.count <= 500,
              ShowBudgetMoney.isValid(priceCents),
              raster.width == paperSize.headDots,
              raster.height == paperSize.feedDots else { throw LabelPrintQueueFailure.invalidEntry }
        guard blankPrice != true || (source != nil && priceCents == 0 && pricingRevisionID == nil
            && customBulk != true && inventoryBulk != true) else { throw LabelPrintQueueFailure.invalidEntry }
        guard isRescanReplacement != true || (source == .inventory && inventoryRescanID != nil) else {
            throw LabelPrintQueueFailure.invalidEntry
        }
        guard showScanOperationID == nil || (source == .inventory && isRescanReplacement != true &&
            pricingRevisionID != nil && stickerTag != nil && stickerTag != .individual(0)) else {
            throw LabelPrintQueueFailure.invalidEntry
        }
        if let quantity = showScanStockQuantity,
           showScanOperationID == nil || !(copyNumber...ShowBudgetBook.maximumQuantity).contains(quantity) {
            throw LabelPrintQueueFailure.invalidEntry
        }
        if source == .custom {
            guard inventoryID == nil, pricingRevisionID == nil,
                  (savedListRowID != nil || style == .priceOnly), priceCents % 100 == 0,
                  inventoryRescanID == nil, showScanOperationID == nil, isRescanReplacement != true,
                  inventoryBulk != true,
                  customBulk != true || priceCents == 0 else {
                throw LabelPrintQueueFailure.invalidEntry
            }
        } else {
            // Keep cents-priced legacy inventory snapshots readable. Their
            // existing approval checks still apply before transport starts.
            guard inventoryID != nil, savedListRowID == nil, customBulk != true,
                  inventoryBulk != true || (source == .inventory && priceCents == 0) else {
                throw LabelPrintQueueFailure.invalidEntry
            }
        }
        try raster.validate()
        switch state {
        case .pending, .sending, .completed:
            guard lastIssue == nil else { throw LabelPrintQueueFailure.invalidEntry }
        case .failed, .uncertain:
            guard lastIssue != nil else { throw LabelPrintQueueFailure.invalidEntry }
        }
    }
}

enum LabelPrintQueueFailure: LocalizedError, Equatable, Sendable {
    case printing, notLoaded, unfinishedQueue, tooManyLabels, invalidEntry, duplicateIdentity
    case invalidVersion, fileTooLarge, loadFailed, saveFailed, invalidSelection, acknowledgeUncertain

    var errorDescription: String? {
        switch self {
        case .printing: return "Stop the current print job before changing the queue."
        case .notLoaded: return "The saved label queue is unavailable. Reload it or explicitly discard it before printing. Your saved queue has been kept."
        case .unfinishedQueue: return "Finish or clear the current label queue before adding a new batch."
        case .tooManyLabels: return "A label queue can contain at most 250 labels. Reduce the number of cards or copies."
        case .invalidEntry: return "A queued label has invalid card details, price, copy number, or image. Review the labels and try again."
        case .duplicateIdentity: return "The label queue contains a duplicate identifier. Your saved queue has been kept."
        case .invalidVersion: return "This saved label queue uses an unsupported format. Your saved queue has been kept."
        case .fileTooLarge: return "The saved label queue is too large to open or update safely. Your saved queue has been kept."
        case .loadFailed: return "The saved label queue could not be opened. Retry loading it or explicitly discard it. Your saved queue has been kept."
        case .saveFailed: return "The label queue could not be saved, so printing stopped. Reload the queue before continuing and check any label marked Check label before retrying."
        case .invalidSelection: return "Select only labels marked Not printed or Check label. Completed labels cannot be retried."
        case .acknowledgeUncertain: return "Check the printer and the physical labels first. Confirm that each selected Check label item needs another copy before retrying."
        }
    }
}

private struct LabelQueueFile: Codable {
    var version = 1
    var entries: [LabelQueueEntry] = []

    // Optional in v1 journals written before Build 157. Each sending marker
    // and acknowledgement carries the same run ID in its existing atomic write.
    // The entry order is the actual send order, including retries of a subset.
    struct Run: Codable {
        let id: UUID
        let requestedIDs: Set<UUID>
        var updatedAt: Date
    }
    var run: Run?
    var savedListHistory: SavedListLabelHistory?
}

/// The durable queue never starts by itself. Each copy or bounded firmware copy
/// group is saved as `sending` before transport can emit bytes; interrupted
/// copies require a physical-label check and an explicit retry after restart.
@MainActor @Observable final class LabelPrintQueue {
    typealias Reader = @MainActor (URL) throws -> Data?
    typealias Writer = @MainActor (Data, URL) throws -> Void

    static var shared: LabelPrintQueue { InventoryProfiles.shared.resources.labels }

    static func forCurrentProfile() -> LabelPrintQueue {
        let generation = InventoryProfiles.shared.resources.generation
        return LabelPrintQueue(onChanged: { entries in
            guard InventoryProfiles.shared.resources.generation == generation else { return }
            do {
                try observeInventoryCompletions(entries)
            }
            catch { DiagnosticLog.shared.record("tag_approval.print_history", ["reason": "save_failed"]) }
        }, approvalIssue: { entry in
            guard InventoryProfiles.shared.resources.generation == generation else { return "Inventory profile changed." }
            guard let location = entry.stockLocation else { return TagPricingContext.printingIssue(for: entry) }
            guard ShowWebsiteLocations.shared.availableLocations.contains(location) else {
                return "This inventory is excluded. Include it in Settings before printing its labels."
            }
            let stock = ShowBudgetStore.shared
            if entry.isStaleInventoryLabel(currentRescanID: stock.lastInventoryRescanID(in: location)) {
                return "Local stock was rescanned. Prepare a new label from inventory."
            }
            if let id = entry.inventoryID,
               !stock.isLoaded || stock.availableInventoryQuantity(forLotID: id, source: nil, location: location) < entry.copyNumber {
                return "The available copies in this inventory changed. Prepare new labels from Price Tags."
            }
            if let source = entry.inventorySourceID,
               !stock.isLoaded || entry.inventoryID.map({ stock.availableInventoryQuantity(forLotID: $0, source: source, location: location) }) != entry.inventorySourceQuantity {
                return "Available copies in the selected source changed. Prepare new labels from Price Tags."
            }
            if let id = entry.inventoryID, let version = entry.inventoryStockVersion ?? entry.ordinaryPrint?.stockVersion,
               !stock.isLoaded || stock.labelStockVersion(for: id, location: location).index != version {
                return "The available copies changed. Prepare a new label from inventory."
            }
            if let operationID = entry.showScanOperationID {
                guard stock.isLoaded, let id = entry.inventoryID,
                      let result = stock.inventoryTagResults(in: location).first(where: { $0.operationID == operationID && $0.row.inventoryID == id }),
                      !stock.restockedLotsAfterTagCheck(in: location).contains(id),
                      entry.matchesScannedStock(result, quantity: stock.availableInventoryQuantity(forLotID: id, source: nil, location: location)) else {
                    return "Available copies changed after the tag check. Review scanned tags before printing replacements."
                }
            } else if entry.isRescanReplacement == true {
                guard stock.isLoaded, let id = entry.inventoryID,
                      let row = stock.book.rescanTagReport(in: location)?.rows.first(where: { $0.inventoryID == id }),
                      row.replace > 0,
                      stock.availableInventoryQuantity(forLotID: id, source: nil, location: location) == row.stockQuantity else {
                    return "Available copies changed after the tag check. Review the cards before printing replacements."
                }
            }
            return TagPricingContext.printingIssue(for: entry)
        }, archiveCompletedScanCopies: { entries in
            guard InventoryProfiles.shared.resources.generation == generation else { throw InventoryProfileError.changed }
            try observeInventoryCompletions(entries)
        })
    }

    private static func observeInventoryCompletions(_ entries: [LabelQueueEntry]) throws {
        let stock = ShowBudgetStore.shared
        let locations = Dictionary(grouping: entries.compactMap { entry in
            entry.stockLocation.map { ($0, entry) }
        }, by: { $0.0 })
        for (location, locatedEntries) in locations {
            let rescanID = stock.lastInventoryRescanID(in: location)
            let batch = locatedEntries.map(\.1).filter { entry in
                if entry.ordinaryPrint != nil || entry.replacementOperationID != nil { return true }
                guard let id = entry.inventoryID else { return false }
                let copies = stock.availableInventoryQuantity(forLotID: id, source: nil, location: location)
                guard copies > 0, copies == stock.availableInventoryQuantity(forLotID: id, source: nil) else { return false }
                return !entry.isStaleInventoryLabel(currentRescanID: rescanID)
            }
            guard batch.contains(where: { $0.state == .completed }) else { continue }
            let ordinaryCompleted = Set(batch.compactMap { entry -> UUID? in
                entry.state == .completed && entry.replacementOperationID == nil && entry.ordinaryPrint == nil ? entry.inventoryID : nil
            })
            let scans = ordinaryCompleted.isEmpty ? [] : stock.inventoryTagResults(in: location).filter {
                $0.row.marketReads != nil && ordinaryCompleted.contains($0.row.id) &&
                    stock.availableInventoryQuantity(forLotID: $0.row.id, source: nil, location: location) == $0.row.stockQuantity
            }
            let scannedStock = Dictionary(uniqueKeysWithValues: scans.map { ($0.row.id, (recordedAt: $0.recordedAt, copies: $0.row.stockQuantity)) })
            try TagApprovalStore.shared.observeCompletedQueue(batch, currentRescanID: rescanID, scannedStock: scannedStock, stock: stock)
        }
    }

    nonisolated static let maximumLabels = 250
    static let maximumBytes = 8 * 1_024 * 1_024
    private static let maximumContinuousGroup = 8
    private static let maximumInFlightLabels = 16

    private(set) var entries: [LabelQueueEntry] = []
    private(set) var savedListHistory = SavedListLabelHistory()
    private(set) var isPrinting = false
    private(set) var isLoaded = false
    private(set) var error: String?
    /// Set only after this explicit run ends with durable, confirmed output.
    /// A full physical count alone is insufficient while PrintEnd is pending.
    private(set) var lastRunCompletedSuccessfully = false
    private(set) var printReceipts: [LabelPrintReceipt] = []
    private(set) var receiptSaveFailed = false
    private static let receiptLimit = 5
    @ObservationIgnored private var artworkCache: [UUID: [UUID: LabelPrintReceipt.Artwork]] = [:]

    var canStart: Bool { isLoaded && !isPrinting && pendingCount > 0 }
    /// Only a confirmed replacement can supersede an entirely unsent draft.
    /// A partially printed strip or ambiguous output still needs review.
    var canPrepareNewBatch: Bool {
        isLoaded && !isPrinting && (entries.allSatisfy { $0.state == .completed }
            || entries.allSatisfy { $0.state == .pending || $0.state == .failed })
    }
    var hasUnsentDraft: Bool {
        canPrepareNewBatch && !entries.isEmpty && completedCount == 0
    }

    /// A paused run can be revisited from the queue even if the editor or
    /// progress sheet no longer exists. Never show a different job here.
    var currentPrintReceipt: LabelPrintReceipt? {
        let output = Set(entries.lazy.filter { $0.state == .completed || $0.state == .uncertain }.map(\.id))
        guard !output.isEmpty else { return nil }
        return printReceipts.first { receipt in
            receipt.confirmed.contains { output.contains($0.id) } || receipt.uncertain.contains { output.contains($0.id) }
        }
    }

    var canReorder: Bool { isLoaded && !isPrinting && pendingCount > 1 }
    var pendingCount: Int { entryCount(in: .pending) }
    var completedCount: Int { entryCount(in: .completed) }
    var failedCount: Int { entryCount(in: .failed) }
    var uncertainCount: Int { entryCount(in: .uncertain) }

    func belongsToInventory(_ location: ShowInventoryLocation?) -> Bool {
        guard let location else { return true }
        return entries.allSatisfy { $0.stockLocation.map { $0 == location } ?? true }
    }

    private func entryCount(in state: LabelQueueState) -> Int {
        entries.reduce(0) { $0 + ($1.state == state ? 1 : 0) }
    }

    private let url: URL
    private let receiptURL: URL?
    private let read: Reader
    private let write: Writer
    @ObservationIgnored private let onChanged: @MainActor ([LabelQueueEntry]) -> Void
    @ObservationIgnored private let approvalIssue: @MainActor (LabelQueueEntry) -> String?
    @ObservationIgnored private let archiveCompletedScanCopies: @MainActor ([LabelQueueEntry]) throws -> Void
    private var stopRequested = false
    private var activeSessionID: UUID? { activeRun?.id }
    @ObservationIgnored private var activeRun: LabelQueueFile.Run?
    @ObservationIgnored private weak var activePrinter: (any LabelPrinterSending)?

    init(url: URL? = nil, read: Reader? = nil, write: Writer? = nil,
         onChanged: @escaping @MainActor ([LabelQueueEntry]) -> Void = { _ in },
         approvalIssue: @escaping @MainActor (LabelQueueEntry) -> String? = { _ in nil },
         archiveCompletedScanCopies: @escaping @MainActor ([LabelQueueEntry]) throws -> Void = { _ in }) {
        let queueURL = url ?? Self.defaultURL
        self.url = queueURL
        // Keep print order local to this queue, including separate inventory
        // profiles. Injected queue stores use an in-memory checklist.
        receiptURL = read == nil && write == nil ? queueURL.appendingPathExtension("print-order.json") : nil
        self.read = read ?? Self.readFile
        self.write = write ?? Self.writeFile
        self.onChanged = onChanged
        self.approvalIssue = approvalIssue
        self.archiveCompletedScanCopies = archiveCompletedScanCopies
        if let receiptURL, let data = try? Self.readFile(receiptURL),
           let saved = try? JSONDecoder().decode([LabelPrintReceipt].self, from: data),
           saved.count <= Self.receiptLimit, Set(saved.map(\.id)).count == saved.count,
           saved.allSatisfy({ $0.total <= Self.maximumLabels && $0.isValid }) {
            printReceipts = saved
        }
        reload()
    }

    func toggleApplied(entryID: UUID, receiptID: UUID) {
        guard let index = printReceipts.firstIndex(where: { $0.id == receiptID }),
              printReceipts[index].confirmed.contains(where: { $0.id == entryID }) else { return }
        printReceipts[index].applied.formSymmetricDifference([entryID])
        savePrintReceipts()
    }

    /// Store the exact printer bits once per run, separately from checkmarks.
    /// Older receipts and unreadable previews still work as text checklists.
    func artwork(for receipt: LabelPrintReceipt) -> [UUID: LabelPrintReceipt.Artwork] {
        guard printReceipts.contains(where: { $0.id == receipt.id }) else { return [:] }
        if let cached = artworkCache[receipt.id] { return cached }
        guard let url = artworkURL(receipt.id), let bytes = try? Self.readFile(url),
              let saved = try? PropertyListDecoder().decode([UUID: LabelPrintReceipt.Artwork].self, from: bytes),
              saved.count <= Self.maximumLabels else { return [:] }
        let confirmed = Set(receipt.confirmed.map(\.id))
        let valid = saved.filter { confirmed.contains($0.key) && (try? $0.value.raster.validate()) != nil }
        artworkCache[receipt.id] = valid
        return valid
    }

    private func artworkURL(_ id: UUID) -> URL? {
        receiptURL?.appendingPathExtension(id.uuidString + ".labels")
    }

    private func remember(_ receipt: LabelPrintReceipt) {
        let confirmed = Set(receipt.confirmed.map(\.id))
        let artwork = Dictionary(uniqueKeysWithValues: entries.filter { confirmed.contains($0.id) }
            .map { ($0.id, LabelPrintReceipt.Artwork($0)) })
        artworkCache[receipt.id] = artwork
        printReceipts.insert(receipt, at: 0)
        if printReceipts.count > Self.receiptLimit {
            let expired = printReceipts.removeLast()
            artworkCache[expired.id] = nil
            if let url = artworkURL(expired.id) { try? FileManager.default.removeItem(at: url) }
        }
        savePrintReceipts()
        guard !receiptSaveFailed, !artwork.isEmpty, let url = artworkURL(receipt.id) else { return }
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(artwork)
            guard data.count <= Self.maximumBytes else { return }
            try Self.writeFile(data, url)
        } catch {
            // A preview is optional and must never affect acknowledgement or retry.
            DiagnosticLog.shared.record("label.preview_save_failed")
        }
    }

    /// Checklist storage is separate from the durable printer journal. A
    /// failure here must never mark a physical copy for another print.
    private func savePrintReceipts() {
        guard let receiptURL else { return }
        do {
            let data = try JSONEncoder().encode(printReceipts)
            guard data.count <= Self.maximumBytes else { throw LabelPrintQueueFailure.fileTooLarge }
            try Self.writeFile(data, receiptURL)
            receiptSaveFailed = false
        } catch {
            receiptSaveFailed = true
        }
    }

    /// A failed read never overwrites the original bytes. Recovery of an
    /// interrupted send is itself saved before Start can become available.
    func reload() {
        guard !isPrinting else { return }
        do {
            var next: [LabelQueueEntry] = []
            var run: LabelQueueFile.Run?
            var history = SavedListLabelHistory()
            if let data = try read(url) {
                guard data.count <= Self.maximumBytes else { throw LabelPrintQueueFailure.fileTooLarge }
                let saved = try JSONDecoder().decode(LabelQueueFile.self, from: data)
                guard saved.version == 1 else { throw LabelPrintQueueFailure.invalidVersion }
                next = saved.entries
                try Self.validate(next)
                if let savedHistory = saved.savedListHistory {
                    guard savedHistory.isValid else { throw LabelPrintQueueFailure.invalidEntry }
                    history = savedHistory
                }
                if let savedRun = saved.run, savedRun.requestedIDs.isSubset(of: Set(next.map(\.id))) {
                    run = savedRun
                }
            }
            let interrupted = next.indices.filter { next[$0].state == .sending }
            for index in interrupted {
                next[index].state = .uncertain
                next[index].lastIssue = .connectionLost
            }
            if !interrupted.isEmpty {
                do { try save(next, run: run, history: history) }
                catch {
                    // The recovered status can be shown while storage is
                    // unavailable, but it cannot enable any new send.
                    entries = next
                    throw LabelPrintQueueFailure.saveFailed
                }
            }
            entries = next
            savedListHistory = history
            isLoaded = true
            error = nil
            // iOS can end the app between an acknowledgement and the printer
            // task returning. Recover only recorded confirmations and unknown
            // output. Pending rows stay pending and require a fresh Print tap.
            if let run, !printReceipts.contains(where: { $0.id == run.id }),
               let receipt = LabelPrintReceipt(id: run.id, entries: next, requestedIDs: run.requestedIDs,
                                               finishedAt: run.updatedAt) {
                remember(receipt)
            }
            onChanged(next)
        } catch {
            isLoaded = false
            self.error = (error as? LabelPrintQueueFailure)?.errorDescription
                ?? LabelPrintQueueFailure.loadFailed.errorDescription
        }
    }

    /// A removed physical copy cannot count toward a later increase in stock.
    /// Unlike clearing a batch, decreasing a source quantity retires its slots.
    func trimSavedListHistory(rowID: UUID, to quantity: Int) throws {
        guard quantity >= 0 else { throw LabelPrintQueueFailure.invalidSelection }
        try requireWritable()
        var updated = savedListHistory
        updated.trim(rowID: rowID, to: quantity)
        var next = entries
        for index in next.indices { next[index].retireProof(rowID: rowID, remaining: quantity) }
        guard updated != savedListHistory || next != entries else { return }
        do {
            try save(next, run: nil, history: updated)
            savedListHistory = updated
            entries = next
        } catch {
            isLoaded = false
            self.error = LabelPrintQueueFailure.saveFailed.errorDescription
            throw LabelPrintQueueFailure.saveFailed
        }
    }

    func replace(with next: [LabelQueueEntry]) throws {
        try requireWritable()
        guard entries.allSatisfy({ $0.state == .completed }) else { throw LabelPrintQueueFailure.unfinishedQueue }
        try installPending(next)
    }

    /// Replace in one atomic write. Rendering, validation or storage failure
    /// must never leave a previously saved draft cleared or partially replaced.
    func replaceForNewBatch(with next: [LabelQueueEntry]) throws {
        try requireWritable()
        guard canPrepareNewBatch else { throw LabelPrintQueueFailure.unfinishedQueue }
        guard !next.isEmpty else { throw LabelPrintQueueFailure.invalidEntry }
        try installPending(next)
    }

    private func installPending(_ next: [LabelQueueEntry]) throws {
        guard next.allSatisfy({ $0.state == .pending && $0.lastIssue == nil }) else {
            throw LabelPrintQueueFailure.invalidEntry
        }
        try commit(next)
    }

    /// Keep every receipt and unsuccessful copy in its exact position. Moving
    /// only pending snapshots changes send order without changing their images.
    func reorderPending(using order: LabelPrintOrder) throws {
        try requireWritable()
        let indices = entries.indices.filter { entries[$0].state == .pending }
        guard indices.count > 1 else { return }
        let pending = order.orderedEntries(indices.map { entries[$0] })
        guard zip(indices, pending).contains(where: { entries[$0.0].id != $0.1.id }) else { return }
        var next = entries
        for (index, entry) in zip(indices, pending) { next[index] = entry }
        try commit(next)
    }

    /// Only an explicit user action calls this method. Failure pauses the whole
    /// batch; neither reconnecting nor retrying selected entries starts it.
    func start(using printer: any LabelPrinterSending,
               expectedPendingIDs: Set<UUID>? = nil,
               onStarted: (@MainActor (UUID) -> Void)? = nil) async {
        guard canStart, !Task.isCancelled else { return }
        let requestedIDs = Set(entries.filter { $0.state == .pending }.map(\.id))
        guard expectedPendingIDs.map({ $0 == requestedIDs }) ?? true else { return }
        lastRunCompletedSuccessfully = false
        isPrinting = true
        stopRequested = false
        let sessionID = UUID()
        activeRun = LabelQueueFile.Run(id: sessionID, requestedIDs: requestedIDs, updatedAt: Date())
        activePrinter = printer
        error = nil
        defer {
            let completedIDs = Set(entries.filter { $0.state == .completed }.map(\.id))
            lastRunCompletedSuccessfully = activeSessionID == sessionID && isLoaded && error == nil
                && !stopRequested && !Task.isCancelled && !requestedIDs.isEmpty
                && requestedIDs.isSubset(of: completedIDs) && entries.allSatisfy { $0.state == .completed }
            if let receipt = LabelPrintReceipt(id: sessionID, entries: entries, requestedIDs: requestedIDs) {
                remember(receipt)
            }
            activePrinter = nil
            activeRun = nil
            isPrinting = false
            stopRequested = false
        }
        onStarted?(sessionID)

        if let validator = printer as? any LabelStockValidating {
            let papers = entries.filter { $0.state == .pending }.map(\.paperSize)
            let issue = await validator.queuedPaperIssue(papers)
            guard isPrinting, activeSessionID == sessionID, isLoaded,
                  !stopRequested, !Task.isCancelled else { return }
            if let issue { error = issue; return }
        }

        if let continuousPrinter = printer as? any LabelContinuousPrinterSending {
            await sendContinuously(using: continuousPrinter, sessionID: sessionID)
            return
        }
        if let batchPrinter = printer as? any LabelBatchPrinterSending {
            await sendBatch(using: batchPrinter, sessionID: sessionID)
            return
        }

        while !stopRequested && !Task.isCancelled,
              let index = entries.firstIndex(where: { $0.state == .pending }) {
            if let issue = approvalIssue(entries[index]) {
                var rejected = entries
                rejected[index].state = .failed
                rejected[index].lastIssue = .invalidLabel
                do { try commit(rejected); error = issue } catch { }
                return
            }
            var sending = entries
            sending[index].state = .sending
            sending[index].lastIssue = nil
            do {
                try commit(sending)
            } catch { return } // No bytes may be sent without this durable marker.

            let outcome: LabelSendOutcome
            if Task.isCancelled {
                outcome = .notSent(.cancelled)
            } else {
                outcome = await withTaskCancellationHandler {
                    await printer.printLabel(sending[index].raster)
                } onCancel: {
                    Task { @MainActor [weak self] in self?.requestStop(sessionID: sessionID) }
                }
            }

            // Even after Stop, keep the transport's result for the active copy.
            // A confirmed completion must never become a pending automatic retry.
            var finished = entries
            switch outcome {
            case .completed:
                finished[index].state = .completed
                finished[index].lastIssue = nil
            case .notSent(let issue):
                finished[index].state = .failed
                finished[index].lastIssue = issue
            case .uncertain(let issue):
                finished[index].state = .uncertain
                finished[index].lastIssue = issue
            }
            do {
                try commit(finished)
            } catch {
                // Keep the observed result visible, but block all work. The
                // saved sending marker will require a check on the next reload.
                entries = finished
                return
            }
            switch outcome {
            case .completed: break
            case .notSent(let issue), .uncertain(let issue):
                error = issue.localizedDescription
                return
            }
        }
    }

    /// A capable printer may buffer two firmware groups. The complete group is
    /// journaled before transmission, and physical counters confirm only an
    /// ordered prefix of that bounded window.
    private func sendContinuously(using printer: any LabelContinuousPrinterSending, sessionID: UUID) async {
        let pendingIndices = entries.indices.filter { entries[$0].state == .pending }
        let pending = pendingIndices.map { entries[$0] }
        var nextPage = 0
        var confirmedPages = 0
        let outcome = await withTaskCancellationHandler {
            await printer.printContinuously(pending.map(\.raster), beforePages: { [weak self] pages in
                guard let self, self.isPrinting, self.activeSessionID == sessionID else {
                    throw LabelPrinterIssue.cancelled
                }
                guard self.isLoaded else { throw LabelPrintQueueFailure.notLoaded }
                guard !self.stopRequested, !Task.isCancelled else { throw LabelPrinterIssue.cancelled }
                guard !pages.isEmpty, pages.count <= Self.maximumContinuousGroup,
                      pages.count <= pending.count - nextPage,
                      nextPage - confirmedPages + pages.count <= Self.maximumInFlightLabels,
                      pages == Array(nextPage..<(nextPage + pages.count)),
                      pages.allSatisfy({ self.entries[pendingIndices[$0]].id == pending[$0].id
                          && self.entries[pendingIndices[$0]].state == .pending }) else {
                    throw LabelPrinterIssue.unsupportedResponse
                }
                // Check every approval before journaling any member of this
                // group. A rejected group must not partly reach the printer.
                let rejected = pages.compactMap { page -> (index: Int, issue: String)? in
                    let index = pendingIndices[page]
                    return self.approvalIssue(self.entries[index]).map { (index, $0) }
                }
                if !rejected.isEmpty {
                    var failed = self.entries
                    for rejection in rejected {
                        failed[rejection.index].state = .failed
                        failed[rejection.index].lastIssue = .invalidLabel
                    }
                    try self.commit(failed)
                    self.error = rejected.first?.issue
                    throw LabelPrinterIssue.invalidLabel
                }
                var sending = self.entries
                for page in pages {
                    sending[pendingIndices[page]].state = .sending
                    sending[pendingIndices[page]].lastIssue = nil
                }
                try self.commit(sending)
                nextPage += pages.count
                guard !self.stopRequested, !Task.isCancelled else { throw LabelPrinterIssue.cancelled }
            }, afterPages: { [weak self] pages in
                guard let self, self.isPrinting, self.activeSessionID == sessionID else {
                    throw LabelPrinterIssue.cancelled
                }
                guard self.isLoaded else { throw LabelPrintQueueFailure.notLoaded }
                guard !pages.isEmpty, pages.count <= nextPage - confirmedPages,
                      pages == Array(confirmedPages..<(confirmedPages + pages.count)),
                      pages.allSatisfy({ self.entries[pendingIndices[$0]].id == pending[$0].id
                          && self.entries[pendingIndices[$0]].state == .sending }) else {
                    throw LabelPrinterIssue.unsupportedResponse
                }
                // Persist all physical proof in this callback, even after Stop
                // or cancellation. A cumulative counter can confirm several
                // pages from either buffered group in one atomic receipt.
                var completed = self.entries
                for page in pages {
                    completed[pendingIndices[page]].state = .completed
                    completed[pendingIndices[page]].lastIssue = nil
                }
                do { try self.commit(completed) }
                catch {
                    self.entries = completed
                    throw error
                }
                confirmedPages += pages.count
            })
        } onCancel: {
            Task { @MainActor [weak self] in self?.requestStop(sessionID: sessionID) }
        }

        guard isPrinting, activeSessionID == sessionID, isLoaded else { return }
        let inFlight = pendingIndices.filter { entries[$0].state == .sending }
        if !inFlight.isEmpty {
            let issue: LabelPrinterIssue
            let state: LabelQueueState
            switch outcome {
            case .completed:
                issue = .unsupportedResponse
                state = .uncertain
            case .notSent(let failure):
                issue = failure
                state = .failed
            case .uncertain(let failure):
                issue = failure
                state = .uncertain
            }
            let callbackError = error
            var finished = entries
            for index in inFlight {
                finished[index].state = state
                finished[index].lastIssue = issue
            }
            do { try commit(finished) }
            catch { entries = finished; return }
            error = callbackError ?? issue.localizedDescription
            return
        }
        switch outcome {
        case .completed:
            if confirmedPages != pending.count, error == nil {
                error = LabelPrinterIssue.unsupportedResponse.localizedDescription
            }
        case .notSent(let issue), .uncertain(let issue):
            if error == nil { error = issue.localizedDescription }
        }
    }

    /// A batch printer task still has only one unconfirmed copy at a time.
    /// The printer must await both callbacks before advancing to another page.
    private func sendBatch(using printer: any LabelBatchPrinterSending, sessionID: UUID) async {
        let pending = entries.filter { $0.state == .pending }
        var nextPage = 0
        var activePage: Int?
        let outcome = await withTaskCancellationHandler {
            await printer.printBatch(pending.map(\.raster), beforePage: { [weak self] page in
                guard let self, self.isPrinting, self.activeSessionID == sessionID else {
                    throw LabelPrinterIssue.cancelled
                }
                guard self.isLoaded else { throw LabelPrintQueueFailure.notLoaded }
                guard !self.stopRequested, !Task.isCancelled else { throw LabelPrinterIssue.cancelled }
                guard page == nextPage, activePage == nil, pending.indices.contains(page),
                      let index = self.entries.firstIndex(where: { $0.id == pending[page].id }),
                      self.entries[index].state == .pending else {
                    throw LabelPrinterIssue.unsupportedResponse
                }
                if let issue = self.approvalIssue(self.entries[index]) {
                    var rejected = self.entries
                    rejected[index].state = .failed
                    rejected[index].lastIssue = .invalidLabel
                    try self.commit(rejected)
                    self.error = issue
                    throw LabelPrinterIssue.invalidLabel
                }
                var sending = self.entries
                sending[index].state = .sending
                sending[index].lastIssue = nil
                // If saving fails, the callback throws before any page bytes.
                try self.commit(sending)
                activePage = page
                guard !self.stopRequested, !Task.isCancelled else { throw LabelPrinterIssue.cancelled }
            }, afterPage: { [weak self] page in
                guard let self, self.isPrinting, self.activeSessionID == sessionID else {
                    throw LabelPrinterIssue.cancelled
                }
                guard self.isLoaded else { throw LabelPrintQueueFailure.notLoaded }
                guard page == nextPage, activePage == page, pending.indices.contains(page),
                      let index = self.entries.firstIndex(where: { $0.id == pending[page].id }),
                      self.entries[index].state == .sending else {
                    throw LabelPrinterIssue.unsupportedResponse
                }
                // Keep a physically confirmed completion even when Stop or task
                // cancellation arrived while the printer was acknowledging it.
                var completed = self.entries
                completed[index].state = .completed
                completed[index].lastIssue = nil
                do {
                    try self.commit(completed)
                } catch {
                    // The on-disk sending marker protects recovery, while the
                    // observed completion remains visible until an explicit reload.
                    self.entries = completed
                    activePage = nil
                    throw error
                }
                activePage = nil
                nextPage += 1
            })
        } onCancel: {
            Task { @MainActor [weak self] in self?.requestStop(sessionID: sessionID) }
        }

        guard isPrinting, activeSessionID == sessionID, isLoaded else { return }
        if let page = activePage,
           let index = entries.firstIndex(where: { $0.id == pending[page].id }),
           entries[index].state == .sending {
            var finished = entries
            let issue: LabelPrinterIssue
            switch outcome {
            case .completed:
                // A task-level success cannot substitute for the physical
                // counter and durable completion callback of its active page.
                finished[index].state = .uncertain
                issue = .unsupportedResponse
            case .notSent(let failure):
                finished[index].state = .failed
                issue = failure
            case .uncertain(let failure):
                finished[index].state = .uncertain
                issue = failure
            }
            finished[index].lastIssue = issue
            do { try commit(finished) }
            catch { entries = finished; return }
            error = issue.localizedDescription
            return
        }

        // A failure between pages must leave future copies pending. Confirmed
        // copies are never made uncertain by a later task-end or connection error.
        switch outcome {
        case .completed:
            if nextPage != pending.count, error == nil {
                error = LabelPrinterIssue.unsupportedResponse.localizedDescription
            }
        case .notSent(let issue), .uncertain(let issue):
            if error == nil { error = issue.localizedDescription }
        }
    }

    func stop(using printer: any LabelPrinterSending, runID: UUID? = nil) {
        if let runID, activeSessionID != runID { return }
        guard isPrinting, !stopRequested else { return }
        stopRequested = true
        // The active transport owns the in-flight result; a passed-in stale
        // connection must not cancel a different printer's work.
        if let activePrinter { activePrinter.cancelPrinting() }
        else { printer.cancelPrinting() }
    }

    /// Converts only selected unsuccessful copies back to pending. A separate
    /// Start action is required, and completed copies are never eligible.
    func retry(ids: Set<UUID>, acknowledgeUncertain: Bool = false) throws {
        try requireWritable()
        guard !ids.isEmpty else { throw LabelPrintQueueFailure.invalidSelection }
        let indices = entries.indices.filter { ids.contains(entries[$0].id) }
        guard indices.count == ids.count,
              indices.allSatisfy({ entries[$0].state == .failed || entries[$0].state == .uncertain }) else {
            throw LabelPrintQueueFailure.invalidSelection
        }
        guard acknowledgeUncertain || !indices.contains(where: { entries[$0].state == .uncertain }) else {
            throw LabelPrintQueueFailure.acknowledgeUncertain
        }
        var next = entries
        for index in indices { next[index].state = .pending; next[index].lastIssue = nil }
        try commit(next)
    }

    func clearCompleted() throws {
        try requireWritable()
        try commit(entries.filter { $0.state != .completed })
    }

    /// Retire only this successful custom job's exact completion snapshots.
    /// Inventory receipts and labels prepared by another screen stay intact.
    func removeConfirmedCustomLabels(_ confirmed: [LabelQueueEntry]) throws {
        try requireWritable()
        let ids = Set(confirmed.map(\.id))
        let current = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        guard lastRunCompletedSuccessfully, !confirmed.isEmpty, ids.count == confirmed.count,
              confirmed.allSatisfy({ $0.source == .custom && $0.state == .completed && current[$0.id] == $0 }) else {
            throw LabelPrintQueueFailure.invalidSelection
        }
        try commit(entries.filter { !ids.contains($0.id) })
        DiagnosticLog.shared.record("label.queue_cleanup", ["source": "custom", "quantity": String(ids.count)])
    }

    func discardStaleInventoryLabels(currentRescanID: UUID, location: ShowInventoryLocation? = nil) throws {
        try requireWritable()
        let next = entries.filter {
            $0.state == .completed || $0.state == .uncertain || !$0.isStaleInventoryLabel(currentRescanID: currentRescanID, location: location ?? .legacyDefault)
        }
        if next.count != entries.count { try commit(next) }
    }

    func clear() throws {
        try requireWritable()
        try commit([])
    }

    /// Explicit destructive recovery, including an unreadable queue. Ordinary
    /// edits are deliberately unable to replace corrupt or unrecognized data.
    func discardSavedQueue() throws {
        guard !isPrinting else { throw LabelPrintQueueFailure.printing }
        try commit([])
    }

    private func requestStop(sessionID: UUID) {
        guard isPrinting, activeSessionID == sessionID, !stopRequested else { return }
        stopRequested = true
        activePrinter?.cancelPrinting()
    }

    private func requireWritable() throws {
        guard !isPrinting else { throw LabelPrintQueueFailure.printing }
        guard isLoaded else { throw LabelPrintQueueFailure.notLoaded }
    }

    private func commit(_ next: [LabelQueueEntry]) throws {
        try Self.validate(next)
        let completedScanCopies = entries.filter { $0.state == .completed && ($0.replacementOperationID != nil || $0.ordinaryPrint != nil) }
        if !completedScanCopies.isEmpty {
            let retainedIDs = Set(next.map(\.id))
            let retiringProof = completedScanCopies.filter { !retainedIDs.contains($0.id) }
            // The queue may be the only durable proof when a previous archive
            // update failed. Keep it intact until the approval file catches up.
            if !retiringProof.isEmpty { try archiveCompletedScanCopies(retiringProof) }
        }
        do {
            activeRun?.updatedAt = Date()
            // The durable acknowledgement and its standalone list proof must
            // land together, even if the app closes before Print Order appears.
            // Queue replacement and clearing never remove saved-list history.
            var history = savedListHistory
            let recording = activeRun != nil && zip(entries, next).contains { before, after in
                before.id == after.id && before.state == .sending &&
                    after.state == .completed && after.savedListProof != nil
            }
            if recording { history.record(entries: next, previous: entries) }
            try save(next, run: activeRun, history: history)
            if recording { savedListHistory = history }
            entries = next
            isLoaded = true
            error = nil
            onChanged(next)
        } catch {
            isLoaded = false
            self.error = LabelPrintQueueFailure.saveFailed.errorDescription
            throw LabelPrintQueueFailure.saveFailed
        }
    }

    private func save(_ next: [LabelQueueEntry], run: LabelQueueFile.Run?, history: SavedListLabelHistory) throws {
        let document = LabelQueueFile(entries: next, run: run, savedListHistory: history.isEmpty ? nil : history)
        let data = try JSONEncoder().encode(document)
        guard data.count <= Self.maximumBytes else { throw LabelPrintQueueFailure.fileTooLarge }
        try write(data, url)
    }

    private static func validate(_ entries: [LabelQueueEntry]) throws {
        guard entries.count <= maximumLabels else { throw LabelPrintQueueFailure.tooManyLabels }
        guard Set(entries.map(\.id)).count == entries.count else { throw LabelPrintQueueFailure.duplicateIdentity }
        guard entries.filter({ $0.state == .sending }).count <= maximumInFlightLabels else {
            throw LabelPrintQueueFailure.invalidEntry
        }
        for entry in entries { try entry.validate() }
    }

    private static var defaultURL: URL {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--show-transactions-ui-fixture") {
            let prefix = "--show-transactions-fixture-id="
            let argument = ProcessInfo.processInfo.arguments.first { $0.hasPrefix(prefix) }
            let token = argument.flatMap { UUID(uuidString: String($0.dropFirst(prefix.count))) } ?? UUID()
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("ShowTransactionsFixture-" + token.uuidString, isDirectory: true)
                .appendingPathComponent("label-print-queue.json")
        }
        #endif
        let directory = InventoryProfile.current.directory
        return directory.appendingPathComponent("CardShowScanner", isDirectory: true)
            .appendingPathComponent("label-print-queue.json")
    }

    private static func readFile(_ url: URL) throws -> Data? {
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: url.path) }
        catch {
            let failure = error as NSError
            if failure.domain == NSCocoaErrorDomain,
               [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code) { return nil }
            throw LabelPrintQueueFailure.loadFailed
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw LabelPrintQueueFailure.loadFailed
        }
        guard let size = attributes[.size] as? NSNumber, size.int64Value <= Int64(maximumBytes) else {
            throw LabelPrintQueueFailure.fileTooLarge
        }
        let data = try Data(contentsOf: url)
        guard data.count <= maximumBytes else { throw LabelPrintQueueFailure.fileTooLarge }
        return data
    }

    private static func writeFile(_ data: Data, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
