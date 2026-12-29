import Foundation
import Observation

enum ShowBudgetStoreFailure: LocalizedError, Equatable, Sendable {
    case notLoaded, saving, showNotFound, entryNotFound, conflictingEntry, outsideShowDates, fileTooLarge, loadFailed, saveFailed

    var errorDescription: String? {
        switch self {
        case .notLoaded: return "The saved show budget could not be opened. Retry loading it before making changes. Your existing file has been kept."
        case .saving: return "The show budget is already being saved."
        case .showNotFound: return "This show budget is no longer available. Reopen the show and retry."
        case .outsideShowDates: return "This show budget applies only during its scheduled dates. Choose an active show or update its dates before recording cash."
        case .entryNotFound: return "This budget entry is no longer available. Reopen the show and retry."
        case .conflictingEntry: return "This transaction was already recorded with different details. Review the existing entry before adding another."
        case .fileTooLarge: return "The saved show budget is too large to open or update safely. The original file has been kept."
        case .loadFailed: return "The saved show budget could not be opened. Your existing file has been kept. Retry after storage becomes available."
        case .saveFailed: return "The show budget was not saved. Your entries and selections have been kept; retry saving."
        }
    }
}

enum ShowInventoryRescanFailure: LocalizedError, Equatable {
    case stockChanged, printing, draftExists, draftInUse, draftUnavailable, draftSaveFailed, readingTags

    var errorDescription: String? {
        switch self {
        case .stockChanged: return "Stock changed during this count. Open Post-Show Count for this location to inspect or export the saved cards before you start over."
        case .printing: return "Wait for price-tag printing to finish, then try again."
        case .draftExists: return "Resume or discard the existing inventory scan before starting another."
        case .draftInUse: return "This inventory scan is already open. Save and close it before resuming or discarding it here."
        case .draftUnavailable: return "The saved inventory scan could not be opened. Retry or discard the unfinished scan in Post-Show Count."
        case .draftSaveFailed: return "The inventory scan could not be saved. Leave it open and try again."
        case .readingTags: return "Wait for the price tag check to finish, then try again."
        }
    }
}

/// A shortage the user explicitly resolved on one physical lot and location.
struct InventoryCheckChange: Sendable {
    let lotID: UUID
    let location: ShowInventoryLocation
    let expected: Int
    let version: Int
    let quantity: Int
    let action: InventoryCheckAction
}

/// Independent, versioned financial records. Changes are published only after
/// an atomic file write. List-outcome commands coordinate their recoverable
/// SwiftData projection without a second financial charge.
@MainActor @Observable final class ShowBudgetStore {
    typealias Reader = @MainActor (URL) throws -> Data?
    typealias Writer = @MainActor (Data, URL) throws -> Void
    typealias Clock = @MainActor () -> Date

    static var shared: ShowBudgetStore { InventoryProfiles.shared.resources.shows }
    static let maximumBytes = 32 * 1_024 * 1_024

    private(set) var book = ShowBudgetBook() {
        didSet { scanNamesByLot = nil; labelStockVersions = [:]; cachedSourceCatalog = nil }
    }
    @ObservationIgnored private var scanNamesByLot: [UUID: String]?
    @ObservationIgnored private var cachedSourceCatalog: ShowInventorySourceCatalog?
    @ObservationIgnored private var labelStockVersions: [ShowInventoryLocation: (rescan: Int, stickerReset: Int, lots: [UUID: Int])] = [:]

    /// A sale followed by Undo can restore the number without restoring the
    /// identity of the physical copies. A full count always invalidates a
    /// pending queue. Previously confirmed stickers can survive a count if
    /// the lot matched, its copies stayed unchanged and no tag was rechecked.
    func labelStockVersion(for id: UUID, location: ShowInventoryLocation = .legacyDefault,
                           forConfirmedStickers: Bool = false) -> (index: Int, date: Date?) {
        let mutations = book.costMutations
        if labelStockVersions[location] == nil {
            var rescan = 0
            var stickerReset = 0
            var lots: [UUID: Int] = [:]
            let report = book.rescanTagReport(in: location)
            for (index, mutation) in mutations.enumerated() {
                if mutation.kind.resetsInventory && mutation.location == location {
                    rescan = index + 1
                    if mutation.kind != .rescan || mutation.scanSource?.matchingPolicy != .skuAware {
                        stickerReset = rescan
                    } else if let report, report.rescanID == mutation.operationID {
                        for row in report.rows where row.checkedQuantity > 0 { lots[row.inventoryID] = rescan }
                    } else if mutation.finishedScan.map({ $0.tags.totalCopies == $0.tags.unchecked }) != true {
                        // Historical mixed checks no longer identify all rechecked copies.
                        stickerReset = rescan
                    }
                }
                for change in mutation.changes where change.changesQuantity(in: location) {
                    lots[change.after.id] = index + 1
                }
            }
            labelStockVersions[location] = (rescan, stickerReset, lots)
        }
        let versions = labelStockVersions[location]
        let boundary = forConfirmedStickers ? versions?.stickerReset : versions?.rescan
        let index = max(boundary ?? 0, versions?.lots[id] ?? 0)
        return (index, index > 0 ? mutations[index - 1].recordedAt : nil)
    }
    private(set) var error: String?
    private(set) var isLoaded = false
    private(set) var isSaving = false

    var inventory: [ShowInventoryItem] { book.inventory }
    func inventory(in location: ShowInventoryLocation) -> [ShowInventoryItem] {
        inventory.compactMap { $0.projected(in: location) }
    }
    var transactions: [ShowTransactionReceipt] { book.transactions }
    var visibleShows: [ShowBudgetEvent] { book.shows.filter { $0.deletedAt == nil } }
    var inventorySourceLocationID: Int? { book.inventorySourceLocationID }
    func inventorySourceLocationID(in location: ShowInventoryLocation) -> Int? {
        book.inventorySourceLocationID(in: location)
    }
    var costAdjustments: [ShowInventoryCostAdjustment] { book.costAdjustments }
    var inventoryReconciliations: [ShowInventoryReconciliation] { book.inventoryReconciliations }
    var inventoryListAdditions: [ShowOwnedInventoryAddition] { book.inventoryListAdditions }

    private var sourceCatalog: ShowInventorySourceCatalog {
        let revision = book // Observe all committed changes even when reusing the index.
        if let cachedSourceCatalog { return cachedSourceCatalog }
        let catalog = ShowInventorySourceCatalog(book: revision)
        cachedSourceCatalog = catalog
        return catalog
    }

    var availableInventorySources: [ShowInventorySource] { isLoaded ? sourceCatalog.sources : [] }

    func availableInventory(forSource id: ShowInventorySource.ID?) -> [ShowInventoryItem] {
        isLoaded ? sourceCatalog.inventory(for: id) : []
    }

    func availableInventorySources(in location: ShowInventoryLocation) -> [ShowInventorySource] {
        isLoaded ? sourceCatalog.sources(in: location) : []
    }

    func availableInventory(forSource id: ShowInventorySource.ID?, location: ShowInventoryLocation?) -> [ShowInventoryItem] {
        guard let location else { return availableInventory(forSource: id) }
        return isLoaded ? sourceCatalog.inventory(for: id, location: location) : []
    }

    func availableInventory(forSource id: ShowInventorySource.ID?, in locations: [ShowInventoryLocation]) -> [ShowInventoryItem] {
        guard isLoaded, !locations.isEmpty else { return [] }
        return sourceCatalog.inventory(for: id, in: Set(locations))
    }

    func availableInventorySources(in locations: [ShowInventoryLocation]) -> [ShowInventorySource] {
        guard isLoaded, !locations.isEmpty else { return [] }
        return sourceCatalog.sources(in: Set(locations))
    }

    func availableInventoryQuantity(forLotID id: UUID, source: ShowInventorySource.ID?, location: ShowInventoryLocation?) -> Int {
        guard let location else { return availableInventoryQuantity(forLotID: id, source: source) }
        return isLoaded ? sourceCatalog.quantity(for: id, source: source, location: location) : 0
    }

    func inventorySource(forLotID id: UUID) -> ShowInventorySource? {
        isLoaded ? sourceCatalog.origin(for: id) : nil
    }

    func inventorySource(id: ShowInventorySource.ID) -> ShowInventorySource? {
        isLoaded ? sourceCatalog.source(id: id) : nil
    }

    func availableInventoryQuantity(forLotID id: UUID, source: ShowInventorySource.ID?) -> Int {
        isLoaded ? sourceCatalog.quantity(for: id, source: source) : 0
    }

    /// Retained lots keep their original acquisition source when they are
    /// counted again. Only a newly acquired scan lot gets the list's name.
    func scanSourceName(for item: ShowInventoryItem) -> String? {
        guard isLoaded, item.acquiredByListAdditionID != nil || item.acquiredByRescanID != nil else { return nil }
        if let scanNamesByLot { return scanNamesByLot[item.id] }
        var names: [UUID: String] = [:]
        for addition in inventoryListAdditions where addition.source == .showScan {
            for row in addition.rows { names[row.inventoryID] = addition.listName }
        }
        for mutation in book.costMutations where mutation.kind == .rescan {
            let name = mutation.scanSource?.name ?? "Show inventory rescan"
            for change in mutation.changes where change.before == nil { names[change.after.id] = name }
        }
        scanNamesByLot = names
        return names[item.id]
    }
    var lastInventoryRescanID: UUID? { book.costMutations.last { $0.kind.resetsInventory }?.operationID }
    func lastInventoryRescanID(in location: ShowInventoryLocation) -> UUID? {
        book.costMutations.last { $0.kind.resetsInventory && $0.location == location }?.operationID
    }
    var hasInventoryTagResults: Bool { hasInventoryTagResults(in: .legacyDefault) }
    func hasInventoryTagResults(in location: ShowInventoryLocation) -> Bool {
        isLoaded && (book.rescanTagReport(in: location)?.rows.contains { $0.checkedQuantity > 0 } == true || additionsSinceRescan(in: location).contains { addition in
            addition.rows.contains { $0.tagRead != nil }
        })
    }
    var inventoryAdditionTagRows: [ShowRescanTagRow] { inventoryAdditionTagRows(in: .legacyDefault) }
    func inventoryAdditionTagRows(in location: ShowInventoryLocation) -> [ShowRescanTagRow] {
        inventoryAdditionTagResults(in: location).map(\.row)
    }
    var inventoryTagResults: [ShowInventoryTagResult] { inventoryTagResults(in: .legacyDefault) }
    func inventoryTagResults(in location: ShowInventoryLocation) -> [ShowInventoryTagResult] {
        let latest = latestInventoryTagResults(in: location)
        guard isLoaded, let retained = book.retainedInventoryTagResults(in: location),
              let checkpoint = book.costMutations.lastIndex(where: { $0.kind.resetsInventory && $0.location == location }) else { return latest }
        let changed = Set(book.costMutations.dropFirst(checkpoint + 1).lazy.flatMap(\.changes)
            .filter { $0.changesQuantity(in: location) }.map { $0.after.id })
        return latest + retained.filter { !changed.contains($0.row.inventoryID) }
    }
    var latestInventoryTagResults: [ShowInventoryTagResult] { latestInventoryTagResults(in: .legacyDefault) }
    func latestInventoryTagResults(in location: ShowInventoryLocation) -> [ShowInventoryTagResult] {
        let additions = inventoryAdditionTagResults(in: location)
        guard isLoaded, let report = book.rescanTagReport(in: location),
              let rescan = book.costMutations.last(where: { $0.kind == .rescan && $0.location == location && $0.operationID == report.rescanID })
        else { return additions }
        return report.rows.filter { $0.checkedQuantity > 0 }.map {
            ShowInventoryTagResult(operationID: rescan.operationID, recordedAt: rescan.recordedAt, row: $0)
        } + additions
    }

    var restockedLotsAfterTagCheck: Set<UUID> { restockedLotsAfterTagCheck(in: .legacyDefault) }
    func restockedLotsAfterTagCheck(in location: ShowInventoryLocation) -> Set<UUID> {
        let origins = Dictionary(uniqueKeysWithValues: inventoryTagResults(in: location).map { ($0.row.inventoryID, $0.operationID) })
        guard !origins.isEmpty else { return [] }
        var observedOperations = Set<UUID>()
        var restocked = Set<UUID>()
        for mutation in book.costMutations {
            for change in mutation.changes where (change.before?.quantity(in: location) ?? 0) < change.after.quantity(in: location) {
                let lot = change.after.id
                if let origin = origins[lot], observedOperations.contains(origin) { restocked.insert(lot) }
            }
            if mutation.kind == .rescan || mutation.kind == .listAddition { observedOperations.insert(mutation.operationID) }
        }
        return restocked
    }

    private func inventoryAdditionTagResults(in location: ShowInventoryLocation) -> [ShowInventoryTagResult] {
        guard isLoaded else { return [] }
        return additionsSinceRescan(in: location).flatMap { addition in
            addition.rows.compactMap { row in
                row.tagResult.map { ShowInventoryTagResult(operationID: addition.id, recordedAt: addition.recordedAt, row: $0) }
            }
        }
    }
    var lastInventorySnapshotID: Data? { book.inventoryReconciliations.last { $0.scope == nil }?.snapshotID }
    func lastInventorySnapshotID(in location: ShowInventoryLocation) -> Data? {
        book.inventoryReconciliations.last { $0.scope == location }?.snapshotID
    }
    var rescanDraftDirectory: URL { url.appendingPathExtension("inventory-scan") }

    private func additionsSinceRescan(in location: ShowInventoryLocation) -> [ShowOwnedInventoryAddition] {
        let additions = book.inventoryListAdditions.filter { $0.location == location }
        guard let lastRescan = book.costMutations.lastIndex(where: { $0.kind.resetsInventory && $0.location == location }) else {
            return additions
        }
        let recentIDs = Set(book.costMutations.dropFirst(lastRescan + 1).lazy
            .filter { $0.kind == .listAddition }.map(\.operationID))
        return additions.filter { recentIDs.contains($0.id) }
    }

    var activeShow: ShowBudgetEvent? {
        guard isLoaded, let id = book.activeShowID else { return nil }
        return book.shows.first { $0.id == id && $0.deletedAt == nil }
    }

    private let url: URL
    private let read: Reader
    private let write: Writer
    private let now: Clock
    let calendar: Calendar

    var currentDate: Date { now() }

    /// Selection remains available for review; funds apply only on show days.
    var eligibleActiveShow: ShowBudgetEvent? {
        guard let show = activeShow, show.applies(on: now(), calendar: calendar) else { return nil }
        return show
    }

    func canRecord(showID: UUID) -> Bool {
        guard isLoaded, let show = book.shows.first(where: { $0.id == showID }) else { return false }
        return show.applies(on: now(), calendar: calendar)
    }

    init(url: URL? = nil, read: Reader? = nil, write: Writer? = nil,
         now: @escaping Clock = Date.init, calendar: Calendar = .current) {
        self.url = url ?? Self.defaultURL
        self.read = read ?? Self.readFile
        self.write = write ?? Self.writeFile
        self.now = now; self.calendar = calendar
        reload()
    }

    func reload() {
        guard !isSaving else { return }
        do {
            let next: ShowBudgetBook
            if let data = try read(url) {
                guard data.count <= Self.maximumBytes else { throw ShowBudgetStoreFailure.fileTooLarge }
                next = try JSONDecoder().decode(ShowBudgetBook.self, from: data)
            } else { next = ShowBudgetBook() }
            try next.validate()
            book = next
            isLoaded = true
            error = nil
        } catch {
            // Never replace an unreadable file with an empty/default budget.
            // Retain any in-memory book, but block financial changes until a
            // successful reload establishes the current durable state.
            isLoaded = false
            self.error = (error as? ShowBudgetStoreFailure)?.errorDescription
                ?? ShowBudgetStoreFailure.loadFailed.errorDescription
            DiagnosticLog.shared.record("budget.load_failed")
        }
    }

    @discardableResult
    func create(name: String, startingCents: Int64, startDate: Date? = nil, endDate: Date? = nil) throws -> UUID {
        try requireWritable()
        guard visibleShows.count < ShowBudgetBook.maximumShows, book.shows.count < ShowBudgetBook.maximumStoredShows else {
            throw ShowBudgetFailure.capacityExceeded
        }
        let show = ShowBudgetEvent(name: name.trimmingCharacters(in: .whitespacesAndNewlines), startingCents: startingCents, createdAt: now(),
                                   startDate: startDate, endDate: endDate)
        var next = book
        next.shows.append(show)
        next.activeShowID = show.id
        try commit(next)
        return show.id
    }

    func select(showID: UUID?) throws {
        try requireWritable()
        guard showID == nil || book.shows.contains(where: { $0.id == showID && $0.deletedAt == nil }) else {
            throw ShowBudgetStoreFailure.showNotFound
        }
        guard book.activeShowID != showID else { return }
        var next = book
        next.activeShowID = showID
        try commit(next)
    }

    func update(showID: UUID, name: String, startingCents: Int64) throws {
        try requireWritable()
        guard let show = book.shows.first(where: { $0.id == showID && $0.deletedAt == nil }) else { throw ShowBudgetStoreFailure.showNotFound }
        try update(showID: showID, name: name, startingCents: startingCents, startDate: show.startDate, endDate: show.endDate)
    }

    func update(showID: UUID, name: String, startingCents: Int64, startDate: Date?, endDate: Date?) throws {
        try requireWritable()
        guard let index = book.shows.firstIndex(where: { $0.id == showID && $0.deletedAt == nil }) else {
            throw ShowBudgetStoreFailure.showNotFound
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard book.shows[index].name != trimmed || book.shows[index].startingCents != startingCents ||
                book.shows[index].startDate != startDate || book.shows[index].endDate != endDate else { return }
        var next = book
        next.shows[index].name = trimmed
        next.shows[index].startingCents = startingCents
        next.shows[index].startDate = startDate; next.shows[index].endDate = endDate
        try commit(next)
    }

    func record(_ entry: ShowBudgetEntry, showID: UUID) throws {
        try requireWritable()
        guard entry.transactionID == nil else { throw ShowTransactionFailure.inventoryLinkedEntry }
        guard let index = book.shows.firstIndex(where: { $0.id == showID }) else {
            throw ShowBudgetStoreFailure.showNotFound
        }
        for show in book.shows {
            if let existing = show.entries.first(where: { $0.id == entry.id }) {
                guard show.id == showID, existing == entry else { throw ShowBudgetStoreFailure.conflictingEntry }
                return // The exact same confirmation/retry has already committed.
            }
        }
        if let listID = entry.listID, transaction(forListID: listID) != nil {
            throw ShowTransactionFailure.incomingListAlreadyUsed
        }
        // Recheck at commit time: an open form or a midnight boundary must not
        // post cash outside the scheduled days. Exact committed retries above
        // remain idempotent even after the show has ended.
        guard book.shows[index].applies(on: now(), calendar: calendar) else {
            throw ShowBudgetStoreFailure.outsideShowDates
        }
        var next = book
        next.shows[index].entries.append(entry)
        try commit(next)
    }

    func void(entryID: UUID, showID: UUID, now: Date = .now) throws {
        try requireWritable()
        guard let show = book.shows.firstIndex(where: { $0.id == showID }) else {
            throw ShowBudgetStoreFailure.showNotFound
        }
        guard let entry = book.shows[show].entries.firstIndex(where: { $0.id == entryID }) else {
            throw ShowBudgetStoreFailure.entryNotFound
        }
        guard book.shows[show].entries[entry].transactionID == nil else {
            throw ShowTransactionFailure.inventoryLinkedEntry
        }
        guard book.shows[show].entries[entry].voidedAt == nil else { return }
        var next = book
        next.shows[show].entries[entry].voidedAt = now
        try commit(next)
    }

    /// Budget cash and its pending SwiftData projection share this one durable
    /// write. Repeated semantic requests reuse the original operation before
    /// today's date is checked, so old committed cash is never charged twice.
    func applyListOutcome(_ request: ListBudgetOutcomeRequest) throws -> BudgetListOutcomeUpdate {
        try requireWritable()
        guard transaction(forListID: request.listID) == nil else {
            throw ShowTransactionFailure.incomingListAlreadyUsed
        }
        guard !request.listName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              request.listName.count <= 250 else { throw ShowBudgetFailure.invalidBook }
        let candidate = BudgetListOutcomeUpdate(id: UUID(), listID: request.listID,
            desiredOutcomeData: request.desiredOutcomeData, calculatedPaidCents: request.paidCents,
            calculatedReceivedCents: request.receivedCents, createdAt: request.recordedAt,
            showID: nil, entryID: nil, disposition: request.hasCash ? .noApplicableShow : .noCash, mirrored: false)
        try candidate.validate()
        guard candidate.outcomeKind == request.kind else { throw ShowBudgetFailure.invalidBook }
        if let previous = book.listOutcomeUpdates?.first(where: { $0.listID == request.listID }) {
            let same = previous.outcomeKind == request.kind && previous.calculatedPaidCents == request.paidCents &&
                previous.calculatedReceivedCents == request.receivedCents
            if same {
                if !previous.mirrored { return previous }
                if previous.disposition == .noApplicableShow {
                    if eligibleActiveShow == nil { return previous }
                } else if let entryID = previous.entryID {
                    if book.shows.contains(where: { $0.entries.contains { $0.id == entryID && $0.voidedAt == nil } }) { return previous }
                } else { return previous }
            }
            guard previous.mirrored else { throw ShowBudgetStoreFailure.conflictingEntry }
        }
        let priorAuto = book.shows.flatMap(\.entries).filter {
            $0.listID == request.listID && $0.outcomeOperationID != nil && $0.voidedAt == nil
        }
        let manualCash = book.shows.flatMap(\.entries).contains {
            $0.listID == request.listID && $0.outcomeOperationID == nil && $0.voidedAt == nil &&
                ($0.paidCents > 0 || $0.grossReceivedCents > 0)
        }
        if request.hasCash && manualCash { throw ListBudgetOutcomeFailure.manualReceiptExists }
        let target = request.hasCash ? eligibleActiveShow : nil
        if let target, request.hasCash, book.shows.contains(where: { show in
            show.id != target.id && show.entries.contains { $0.listID == request.listID && $0.outcomeOperationID != nil && $0.voidedAt == nil }
        }) { throw ListBudgetOutcomeFailure.differentShowReplacement }
        if request.hasCash && target == nil && !priorAuto.isEmpty {
            throw ListBudgetOutcomeFailure.noApplicableShowForReplacement
        }
        var next = book
        // Zero-cash corrections are allowed after the original show's dates.
        // They reverse only this app's auto receipts, never manual cash records.
        for show in next.shows.indices {
            for entry in next.shows[show].entries.indices {
                let old = next.shows[show].entries[entry]
                if old.listID == request.listID && old.outcomeOperationID != nil && old.voidedAt == nil {
                    next.shows[show].entries[entry].voidedAt = max(request.recordedAt, old.recordedAt)
                }
            }
        }
        var showID: UUID?, entryID: UUID?
        let disposition: BudgetListOutcomeUpdate.Disposition
        if let target, let index = next.shows.firstIndex(where: { $0.id == target.id }) {
            let receipt = ShowBudgetEntry(id: candidate.id, kind: request.kind == .purchase ? .purchase : .trade,
                paidCents: request.paidCents, grossReceivedCents: request.receivedCents,
                reinvestmentPercent: request.kind == .tradeAndPurchase ? 100 : target.reinvestmentPercent, splitBasis: .grossProceeds,
                recordedAt: request.recordedAt, listID: request.listID, listName: request.listName,
                note: "Recorded from list outcome", outcomeOperationID: candidate.id)
            next.shows[index].entries.append(receipt)
            showID = target.id; entryID = receipt.id; disposition = .applied
        } else if request.hasCash { disposition = .noApplicableShow }
        else if manualCash { disposition = .manualCashPreserved }
        else { disposition = priorAuto.isEmpty ? .noCash : .applied }
        let update = BudgetListOutcomeUpdate(id: candidate.id, listID: request.listID,
            desiredOutcomeData: request.desiredOutcomeData, calculatedPaidCents: request.paidCents,
            calculatedReceivedCents: request.receivedCents, createdAt: request.recordedAt,
            showID: showID, entryID: entryID, disposition: disposition, mirrored: false)
        var updates = next.listOutcomeUpdates ?? []
        updates.removeAll { $0.listID == request.listID }; updates.append(update)
        next.listOutcomeUpdates = updates
        try commit(next)
        DiagnosticLog.shared.record("list.outcome_budget_committed", ["phase": "budget", "reason": disposition.rawValue])
        return update
    }

    func acknowledgeListOutcome(_ operationID: UUID) throws {
        try requireWritable()
        guard let index = book.listOutcomeUpdates?.firstIndex(where: { $0.id == operationID }),
              book.listOutcomeUpdates?[index].mirrored == false else { return }
        var next = book
        next.listOutcomeUpdates?[index].mirrored = true
        try commit(next)
    }

    func hasOwnedInventory(forListID listID: UUID) -> Bool {
        book.inventoryListAdditions.contains { $0.listID == listID }
    }

    func hasOwnedInventoryOperation(_ operationID: UUID) -> Bool {
        book.inventoryListAdditions.contains { $0.id == operationID }
    }

    /// Already-owned physical cards add stock without a purchase or show cash.
    /// Exact source row proof survives sales and source adoption; appended rows
    /// can be added later, while edits to a previously transferred row conflict.
    @discardableResult
    func addOwnedInventory(listID: UUID, listName: String, rows: [ShowIncomingCard],
                           source: ShowOwnedInventoryAddition.Source? = nil, tagCheck: ShowRescanTagCheck? = nil,
                           operationID: UUID? = nil, location: ShowInventoryLocation = .legacyDefault) throws -> ShowOwnedInventoryAdditionSummary {
        try requireWritable()
        let name = listName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 500, !rows.isEmpty,
              rows.count <= ShowOwnedInventoryAddition.maximumRows(for: source),
              Set(rows.map(\.id)).count == rows.count,
              rows.allSatisfy({ (1...ShowBudgetBook.maximumQuantity).contains($0.quantity) &&
                  ($0.binderPosition?.isValid ?? true) && ShowTransactionMath.validCard($0.card) }) else {
            throw ShowTransactionFailure.invalidInventory
        }
        guard transaction(forListID: listID) == nil else { throw ShowTransactionFailure.incomingListAlreadyUsed }
        let legacyCash = book.shows.flatMap(\.entries).contains {
            $0.transactionID == nil && $0.listID == listID && $0.voidedAt == nil &&
                ($0.paidCents > 0 || $0.grossReceivedCents > 0 || $0.kind == .purchase || $0.kind == .trade)
        }
        let legacyOutcome = (book.listOutcomeUpdates ?? []).contains {
            $0.listID == listID && ($0.outcomeKind == .purchase || $0.outcomeKind == .trade || $0.outcomeKind == .tradeAndPurchase)
        }
        guard !legacyCash, !legacyOutcome else { throw ShowTransactionFailure.legacyListOutcomeExists }
        let prior = Dictionary(uniqueKeysWithValues: book.inventoryListAdditions.filter { $0.listID == listID }
            .flatMap(\.rows).map { ($0.sourceRowID, $0) })
        if source == .showScan {
            guard rows.allSatisfy({ $0.inventoryLocation == nil || $0.inventoryLocation == location }) else {
                throw ShowTransactionFailure.invalidInventory
            }
            let priorScan = book.inventoryListAdditions.first { $0.listID == listID && $0.source == .showScan }
            let priorCount = book.costMutations.first { $0.kind == .rescan && ($0.scanSource?.listID ?? $0.operationID) == listID }
            guard priorScan.map({ $0.location == location }) ?? true,
                  priorCount.map({ $0.location == location }) ?? true else { throw ShowBudgetStoreFailure.conflictingEntry }
        }
        let countedRows = source == .showScan ? replacementScanRows(for: listID) : []
        let previouslyCounted = Dictionary(uniqueKeysWithValues: countedRows.map { ($0.id, $0) })
        var newRows: [ShowIncomingCard] = [], alreadyAdded = 0
        for row in rows {
            if let original = prior[row.id] {
                guard original.card == row.card, original.quantity == row.quantity,
                      original.binderPosition == row.binderPosition else { throw ShowBudgetStoreFailure.conflictingEntry }
                alreadyAdded += row.quantity
            } else if let original = previouslyCounted[row.id] {
                guard original.card.identity == row.card.identity, original.quantity == row.quantity,
                      original.binderPosition == row.binderPosition else {
                    throw ShowBudgetStoreFailure.conflictingEntry
                }
                alreadyAdded += row.quantity
            } else { newRows.append(row) }
        }
        guard !newRows.isEmpty else { return .init(addedQuantity: 0, addedLots: 0, alreadyAddedQuantity: alreadyAdded) }
        if let operationID, hasOwnedInventoryOperation(operationID) { throw ShowBudgetStoreFailure.conflictingEntry }
        let groups = Dictionary(grouping: newRows) { $0.inventoryLocation ?? location }
        guard newRows.count <= ShowBudgetBook.maximumInventoryItems - book.inventory.count,
              groups.count <= ShowBudgetBook.maximumInventoryListAdditions - book.inventoryListAdditions.count else {
            throw ShowBudgetFailure.capacityExceeded
        }
        let timestamp = max(now(), book.costMutations.map(\.recordedAt).max() ?? .distantPast)
        var next = book
        var addedQuantities: [ShowInventoryLocation: Int] = [:]
        // Receipts group destinations. Append the physical stock separately so
        // a combined label run follows the list even when destinations alternate.
        var stockByRow: [UUID: ShowInventoryItem] = [:]
        for destination in groups.keys.filter({ $0 != location }).sorted(by: { $0.rawValue < $1.rawValue }) + [location] {
            guard let group = groups[destination] else { continue }
            let additionID = addedQuantities.isEmpty ? (operationID ?? UUID()) : UUID()
            var addition = ShowOwnedInventoryAddition(id: additionID, listID: listID, listName: name,
                recordedAt: timestamp, rows: group.map { row in
                    let tagRead: ShowOwnedInventoryAddition.TagRead? = tagCheck.flatMap { check in
                        let reading = check.readings[row.id]
                        guard reading != nil || check.reviewsUnobservedRow(row.id) else { return nil }
                        return ShowOwnedInventoryAddition.TagRead(reading)
                    }
                    return .init(sourceRowID: row.id, inventoryID: UUID(), card: row.card, quantity: row.quantity,
                        tagRead: tagRead, comparedTagsToMarket: tagRead.map { _ in true }, binderPosition: row.binderPosition)
                }, source: source)
            addition.location = destination
            try addition.validate()
            let stock = addition.rows.map { ShowInventoryItem(id: $0.inventoryID, card: $0.card, quantity: $0.quantity,
                acquiredAt: timestamp, acquiredByListAdditionID: addition.id, location: destination) }
            for (row, lot) in zip(addition.rows, stock) { stockByRow[row.sourceRowID] = lot }
            next.inventoryListAdditions.append(addition)
            var mutation = try ShowCostLedgerMutation.capturing(kind: .listAddition, operationID: addition.id,
                recordedAt: timestamp, itemIDs: stock.map(\.id), before: [], after: stock)
            mutation.location = destination
            if source == .showScan {
                mutation.finishedScan = ShowInventoryScanCompletion(rowCount: addition.rows.count,
                    tags: ShowInventoryFinishedTagCounts(addition: addition))
            }
            next.costMutations.append(mutation)
            addedQuantities[destination] = group.reduce(0) { $0 + $1.quantity }
        }
        for row in newRows {
            guard let item = stockByRow[row.id] else { throw ShowBudgetFailure.invalidBook }
            next.inventory.append(item)
        }
        try commit(next)
        let result = ShowOwnedInventoryAdditionSummary(addedQuantitiesByLocation: addedQuantities, addedLots: newRows.count,
            alreadyAddedQuantity: alreadyAdded)
        DiagnosticLog.shared.record("show_inventory.owned_added", ["records": String(result.addedLots), "quantity": String(result.addedQuantity)])
        return result
    }

    /// One plan drives both the review and the final stock write. Keep whole
    /// lots here so that shared costs and quantities in other locations survive.
    func rescanPlan(for rows: [ShowIncomingCard], in location: ShowInventoryLocation) throws
        -> (matching: ShowRescanMatching, plan: ShowRescanMatching.Plan) {
        guard rows.count <= ShowBudgetBook.maximumInventoryItems,
              Set(rows.map(\.id)).count == rows.count,
              rows.allSatisfy({ (1...ShowBudgetBook.maximumQuantity).contains($0.quantity) &&
                  ($0.binderPosition?.isValid ?? true) && ShowTransactionMath.validCard($0.card) }) else {
            throw ShowTransactionFailure.invalidInventory
        }
        let eligible = inventory.filter { $0.quantity(in: location) > 0 }
        let matching = ShowRescanMatching(scanned: rows, inventory: eligible)
        let plan = matching.plan(scanned: rows, inventory: eligible, location: location)
        guard inventory.count + plan.additions.count <= ShowBudgetBook.maximumInventoryItems else {
            throw ShowBudgetFailure.capacityExceeded
        }
        return (matching, plan)
    }

    /// Replace available stock with a physical count while retaining historical lots and receipts.
    func replaceWithOwnedCount(_ rows: [ShowIncomingCard], expectedInventory: [ShowInventoryItem],
                               expectedRescanID: UUID?, tagCheck: ShowRescanTagCheck? = nil,
                               operationID: UUID = UUID(), sourceListID: UUID? = nil,
                               sourceListName: String? = nil, sourceGame: String? = nil,
                               location: ShowInventoryLocation = .legacyDefault, reviewed: ShowRescanReview? = nil) throws {
        try requireWritable()
        guard (self.inventory(in: location) == expectedInventory || inventory == expectedInventory),
              lastInventoryRescanID(in: location) == expectedRescanID else {
            throw ShowInventoryRescanFailure.stockChanged
        }
        guard !rows.isEmpty else { throw ShowTransactionFailure.invalidInventory }
        guard !hasInventoryRescan(operationID) else { throw ShowBudgetStoreFailure.conflictingEntry }
        let (matching, originalPlan) = try rescanPlan(for: rows, in: location)
        if let reviewed, reviewed.stockComparison != ShowRescanReview(id: operationID, location: location, scannedRows: rows, plan: originalPlan) {
            throw ShowInventoryRescanFailure.stockChanged
        }
        var plan = originalPlan
        let decisions = reviewed?.decisions ?? [:]
        try plan.apply(decisions, in: location)
        let timestamp = max(now(), book.costMutations.map(\.recordedAt).max() ?? .distantPast)
        let positions = Dictionary(uniqueKeysWithValues: inventory.indices.map { (inventory[$0].id, $0) })
        var next = book
        var changedIDs: [UUID] = []
        for retained in plan.retained {
            let item = retained.lot
            guard let index = positions[item.id] else { throw ShowBudgetFailure.invalidBook }
            if let sku = plan.confirmations[item.id] { next.inventory[index].recountedSKU = sku }
            if let sku = plan.observations[item.id] { next.inventory[index].observedRescanSKU = sku }
            let removed = item.quantity(in: location) - retained.quantity
            guard removed > 0 else { continue }
            let removedCost = try ShowCostBasisMath.consumedCost(totalCostCents: item.remainingCostCents,
                quantity: item.quantity, consumedQuantity: removed)
            next.inventory[index].changeQuantity(by: -removed, in: location)
            next.inventory[index].remainingCostCents = item.remainingCostCents.flatMap { original in
                removedCost.map { original - $0 }
            }
            changedIDs.append(item.id)
        }
        for row in plan.additions {
            var item = ShowInventoryItem(card: row.card, quantity: row.quantity, acquiredAt: timestamp, location: location)
            item.acquiredByRescanID = operationID
            next.inventory.append(item)
            changedIDs.append(item.id)
        }
        var mutation = try ShowCostLedgerMutation.capturing(kind: .rescan, operationID: operationID,
            recordedAt: timestamp, itemIDs: changedIDs, before: inventory, after: next.inventory)
        mutation.physicalLocation = location
        mutation.baselineCountAtRescan = book.costLedgerBaseline.count
        mutation.confirmedRescanSKUs = plan.confirmations.isEmpty ? nil : plan.confirmations
        mutation.observedRescanSKUs = plan.observations.isEmpty ? nil : plan.observations
        var printedPrices: [UUID: StickerPrice] = [:]
        if let tagCheck {
            for row in rows {
                if case let .detected(price)? = tagCheck.readings[row.id],
                   ShowOwnedInventoryAddition.TagRead.detected(price).isValid { printedPrices[row.id] = price }
            }
        }
        let source = ShowInventoryScanSnapshot(listID: sourceListID ?? operationID, name: sourceListName ?? "Show inventory rescan",
            game: sourceGame, rows: rows, printedPrices: printedPrices.isEmpty ? nil : printedPrices, location: location,
            matchingPolicy: .skuAware, decisions: decisions.isEmpty ? nil : decisions)
        mutation.scanSource = source
        let report = tagCheck.map { tagCheck in
            let retained = plan.retained.compactMap { positions[$0.lot.id].map { next.inventory[$0] } }
            let added = next.inventory.dropFirst(inventory.count)
            return tagCheck.report(rescanID: operationID, scanned: rows,
                inventory: (retained + Array(added)).compactMap { $0.projected(in: location) },
                matching: matching, decisions: decisions)
        }
        next.setRescanReport(report, in: location)
        let totalCopies = rows.reduce(0) { $0 + $1.quantity }
        let tags = report.map { ShowInventoryFinishedTagCounts(report: $0, manuallyKept: source.manuallyKept) }
            ?? .init(unchecked: totalCopies)
        mutation.finishedScan = ShowInventoryScanCompletion(rowCount: rows.count, tags: tags)
        next.costMutations.append(mutation)
        let retainedTags = carryingTagResults(into: next, location: location)
        next.setRetainedTags(retainedTags, in: location)
        try commit(next)
        DiagnosticLog.shared.record("show_inventory.rescanned", ["quantity": String(totalCopies)])
    }

    func hasInventoryRescan(_ id: UUID) -> Bool {
        book.costMutations.contains { $0.kind == .rescan && $0.operationID == id }
    }

    private func carryingTagResults(into next: ShowBudgetBook, location: ShowInventoryLocation) -> [ShowInventoryTagResult] {
        let checkedLots = Set((next.rescanTagReport(in: location)?.rows ?? []).lazy
            .filter { $0.checkedQuantity > 0 }.map(\.inventoryID))
        let quantities = Dictionary(uniqueKeysWithValues: next.inventory.map { ($0.id, $0.quantity(in: location)) })
        let candidates = inventoryTagResults(in: location).filter {
            $0.row.marketReads != nil && !checkedLots.contains($0.row.inventoryID) &&
                quantities[$0.row.inventoryID] == $0.row.stockQuantity
        }
        guard !candidates.isEmpty else { return [] }
        let relevantLots = Set(candidates.map(\.row.inventoryID))
        let originIDs = Set(candidates.map(\.operationID))
        var originPositions: [UUID: Int] = [:]
        var lastChanges: [UUID: Int] = [:]
        for (index, mutation) in book.costMutations.enumerated() {
            if originIDs.contains(mutation.operationID), mutation.kind == .rescan || mutation.kind == .listAddition {
                originPositions[mutation.operationID] = index
            }
            for change in mutation.changes where change.changesQuantity(in: location) && relevantLots.contains(change.after.id) {
                lastChanges[change.after.id] = index
            }
        }
        return candidates.filter { result in
            guard let origin = originPositions[result.operationID] else { return false }
            return (lastChanges[result.row.inventoryID] ?? -1) <= origin
        }
    }

    /// Import a remote inventory mirror once. Keep sold-out lots so a later
    /// screen refresh cannot resurrect stock or overwrite local transactions.
    func seedInventory(_ seeds: [ShowInventorySeed], sourceLocationID: Int,
                       location: ShowInventoryLocation = .legacyDefault, scope: ShowInventoryLocation? = nil) throws {
        try requireWritable()
        if let scope {
            if let original = inventorySourceLocationID(in: scope) {
                guard original == sourceLocationID else { throw ShowTransactionFailure.inventoryLocationConflict }
                return
            }
            try reconcileInventory(seeds, sourceLocationID: sourceLocationID,
                snapshotID: Data(UUID().uuidString.utf8), mode: .merge, scope: scope)
            return
        }
        if let original = book.inventorySourceLocationID {
            guard original == sourceLocationID else { throw ShowTransactionFailure.inventoryLocationConflict }
            return
        }
        guard book.firstScopedWebsiteReconciliation == nil else { throw ShowTransactionFailure.inventoryLocationConflict }
        guard seeds.count <= ShowBudgetBook.maximumInventorySeeds,
              seeds.count <= ShowBudgetBook.maximumInventoryItems - book.inventory.count else {
            throw ShowBudgetFailure.capacityExceeded
        }
        guard sourceLocationID > 0, Set(seeds.map(\.sourceInventoryID)).count == seeds.count,
              seeds.allSatisfy({ $0.sourceInventoryID > 0 }),
              seeds.allSatisfy({ (0...ShowBudgetBook.maximumQuantity).contains($0.quantity) && ShowTransactionMath.validCard($0.card) }) else {
            throw ShowTransactionFailure.invalidInventory
        }
        var next = book
        let timestamp = now()
        next.inventorySourceLocationID = sourceLocationID
        let seeded = seeds.map {
            ShowInventoryItem(card: $0.card, quantity: $0.quantity, sourceInventoryID: $0.sourceInventoryID,
                sourceLocationID: sourceLocationID, acquiredAt: timestamp, location: location)
        }
        next.inventory.append(contentsOf: seeded)
        next.costLedgerBaseline.append(contentsOf: seeded.map(ShowCostStockState.init))
        try commit(next)
        DiagnosticLog.shared.record("show_inventory.seeded", ["records": String(seeds.count)])
    }

    /// Merge preserves unmatched acquisitions and adopts newly matching website
    /// copies with their cost/provenance. Replace uses the entire website count.
    @discardableResult
    func reconcileInventory(_ seeds: [ShowInventorySeed], sourceLocationID: Int,
                            snapshotID: Data, mode: ShowInventoryImportMode = .merge,
                            location: ShowInventoryLocation = .legacyDefault, scope: ShowInventoryLocation? = nil) throws -> ShowInventoryReconciliationSummary {
        try requireWritable()
        try book.validateInventorySource(sourceLocationID, scope: scope)
        let rows = seeds.sorted { $0.sourceInventoryID < $1.sourceInventoryID }
        // Check every committed marker, not just the last refresh. Reopening
        // an old source must never restore copies sold or corrected locally.
        if let prior = book.inventoryReconciliations.first(where: { $0.scope == scope && $0.snapshotID == snapshotID }) {
            guard prior.sourceLocationID == sourceLocationID, prior.sourceRows == rows,
                  prior.effectiveMode == mode else {
                throw ShowBudgetStoreFailure.conflictingEntry
            }
            let total = try ShowInventoryReconciliationMath.totalQuantity(book.inventory, in: scope)
            return .init(addedQuantity: 0, removedQuantity: 0, unchangedSnapshot: true, totalQuantity: total)
        }
        let (event, plan) = try book.makeInventoryReconciliation(rows, sourceLocationID: sourceLocationID,
            snapshotID: snapshotID, mode: mode, location: location, scope: scope, now: now())
        var next = book
        if scope == nil { next.inventorySourceLocationID = sourceLocationID }
        else if next.firstScopedWebsiteReconciliation == nil {
            next.firstScopedWebsiteReconciliation = next.inventoryReconciliations.count
            if next.firstSKURecountPosition == nil { next.firstSKURecountPosition = next.costMutations.count }
            next.version = 9
        }
        next.inventory = plan.inventory
        next.inventoryReconciliations.append(event)
        var mutation = try ShowCostLedgerMutation.capturing(kind: .reconciliation, operationID: event.id,
            recordedAt: event.recordedAt, itemIDs: plan.changedIDs, before: book.inventory, after: next.inventory)
        mutation.location = event.location
        next.costMutations.append(mutation)
        // Marker, provenance, quantity/cost deltas and event share one atomic
        // write. A failed write leaves the same snapshot available for retry.
        try commit(next)
        DiagnosticLog.shared.record("show_inventory.reconciled", ["records": String(rows.count)])
        return plan.summary
    }

    func transaction(forListID listID: UUID) -> ShowTransactionReceipt? {
        book.transactions.first { $0.incomingListID == listID && $0.reversedAt == nil }
    }

    /// Only remaining stock is corrected. Completed receipts retain their cost.
    func moveInventory(itemID: UUID, quantity: Int, from: ShowInventoryLocation, to: ShowInventoryLocation) throws {
        try requireWritable()
        guard let index = inventory.firstIndex(where: { $0.id == itemID }) else { throw ShowTransactionFailure.insufficientStock }
        var next = book
        try stageMove(index: index, quantity: quantity, from: from, to: to, operationID: UUID(), at: now(), in: &next)
        try commit(next)
    }

    private func stageMove(index: Int, quantity: Int, from: ShowInventoryLocation, to: ShowInventoryLocation,
                           operationID: UUID, at date: Date, in next: inout ShowBudgetBook) throws {
        let before = ShowCostStockState(next.inventory[index])
        guard from != to, quantity > 0, before.quantity(in: from) >= quantity else {
            throw ShowTransactionFailure.insufficientStock
        }
        next.inventory[index].changeQuantity(by: -quantity, in: from)
        next.inventory[index].changeQuantity(by: quantity, in: to)
        var mutation = ShowCostLedgerMutation(kind: .move, operationID: operationID, recordedAt: date,
            changes: [.init(before: before, after: ShowCostStockState(next.inventory[index]))])
        mutation.location = to
        next.costMutations.append(mutation)
    }

    func clearInventory(in location: ShowInventoryLocation) throws {
        try requireWritable()
        var next = book
        var removed: [UUID] = []
        for index in next.inventory.indices {
            let item = next.inventory[index]
            let count = item.quantity(in: location)
            guard count > 0 else { continue }
            let after = try ShowCostStockState(item).clearing(location)
            next.inventory[index].restore(after)
            removed.append(item.id)
        }
        guard !removed.isEmpty else { return }
        var mutation = try ShowCostLedgerMutation.capturing(kind: .clear, operationID: UUID(), recordedAt: now(),
            itemIDs: removed, before: book.inventory, after: next.inventory)
        mutation.location = location
        next.costMutations.append(mutation)
        next.setRescanReport(nil, in: location)
        next.setRetainedTags([], in: location)
        try commit(next)
    }

    /// Removes exactly the copies reviewed at confirmation, without creating a sale or clearing their source.
    func deleteInventory(_ quantities: [ShowInventorySelectionKey: Int], expectedAvailable: [ShowInventorySelectionKey: Int],
                         operationID: UUID) throws {
        try requireWritable()
        guard !quantities.isEmpty, quantities.keys == expectedAvailable.keys else { throw ShowTransactionFailure.insufficientStock }
        let selections = try quantities.map { key, count -> ShowCostLedgerMutation.Deletion in
            guard let available = expectedAvailable[key], count > 0, count <= available else {
                throw ShowTransactionFailure.insufficientStock
            }
            return .init(lotID: key.lotID, location: key.location, quantity: count, expectedAvailable: available)
        }.sorted {
            if $0.lotID == $1.lotID { return $0.location.rawValue < $1.location.rawValue }
            return $0.lotID.uuidString < $1.lotID.uuidString
        }
        if let prior = book.costMutations.first(where: { $0.operationID == operationID }) {
            guard prior.kind == .deletion, prior.deletions == selections else { throw ShowBudgetStoreFailure.conflictingEntry }
            return
        }
        var next = book
        try stageDeletion(selections, operationID: operationID, at: now(), in: &next)
        try commit(next)
    }

    private func stageDeletion(_ selections: [ShowCostLedgerMutation.Deletion], operationID: UUID,
                               at date: Date, in next: inout ShowBudgetBook) throws {
        let byLot = Dictionary(grouping: selections, by: \.lotID)
        var changes: [ShowCostStockChange] = []
        for index in next.inventory.indices {
            guard let selected = byLot[next.inventory[index].id] else { continue }
            let before = ShowCostStockState(next.inventory[index])
            let after = try before.deleting(selected)
            next.inventory[index].restore(after)
            changes.append(.init(before: before, after: after))
        }
        guard changes.count == byLot.count else { throw ShowTransactionFailure.insufficientStock }
        next.costMutations.append(.init(kind: .deletion, operationID: operationID, recordedAt: date,
            changes: changes, deletions: selections))
    }

    /// The first operation in a check uses the draft's stable ID. All operations
    /// share one write, so this marker also covers a crash before draft cleanup.
    func hasAppliedInventoryCheck(_ id: UUID) -> Bool {
        book.costMutations.contains { $0.operationID == id }
    }

    func applyInventoryCheck(_ changes: [InventoryCheckChange], id: UUID, showID: UUID?,
                             saleCents: Int64?, locations: [ShowInventoryLocation]) throws {
        try requireWritable()
        guard !hasAppliedInventoryCheck(id) else { throw ShowBudgetStoreFailure.conflictingEntry }
        guard !changes.isEmpty else { throw ShowTransactionFailure.invalidDraft }
        let included = Set(locations)
        let indices = Dictionary(uniqueKeysWithValues: inventory.enumerated().map { ($0.element.id, $0.offset) })
        var seen = Set<ShowInventorySelectionKey>()
        var sold: [ShowTransactionSelection] = []
        var removed: [ShowCostLedgerMutation.Deletion] = []
        var moves: [(index: Int, quantity: Int, from: ShowInventoryLocation, to: ShowInventoryLocation)] = []
        // Check the whole batch against current local stock before any move
        // can add copies to another row. An undo may have restored a quantity
        // without restoring the physical copies originally counted.
        for change in changes {
            let key = ShowInventorySelectionKey(lotID: change.lotID, location: change.location)
            guard seen.insert(key).inserted, included.contains(key.location),
                  let index = indices[key.lotID], change.quantity > 0, change.quantity <= change.expected,
                  inventory[index].quantity(in: key.location) == change.expected,
                  labelStockVersion(for: key.lotID, location: key.location).index == change.version else {
                throw ShowTransactionFailure.insufficientStock
            }
            switch change.action {
            case .review:
                throw ShowTransactionFailure.invalidDraft
            case .sold:
                sold.append(.init(inventoryID: key.lotID, quantity: change.quantity, inventoryLocation: key.location))
            case .remove:
                removed.append(.init(lotID: key.lotID, location: key.location, quantity: change.quantity,
                                     expectedAvailable: change.expected))
            case .move(let destination):
                guard destination != key.location, included.contains(destination) else {
                    throw ShowTransactionFailure.invalidDraft
                }
                moves.append((index, change.quantity, key.location, destination))
            }
        }

        let timestamp = now()
        var next = book
        var operationID = id
        if let first = sold.first {
            guard let showID, let saleCents, saleCents > 0 else { throw ShowTransactionFailure.invalidDraft }
            let draft = ShowTransactionDraft(id: operationID, kind: .sale, outgoing: sold,
                saleReceivedCents: saleCents, note: "Missed sale recorded during a post-show inventory check",
                location: first.resolvedLocation())
            next = try preparingTransaction(draft, showID: showID, at: timestamp, allowEndedSale: true).book
            operationID = UUID()
        } else if showID != nil || saleCents != nil {
            throw ShowTransactionFailure.invalidDraft
        }
        if !removed.isEmpty {
            try stageDeletion(removed, operationID: operationID, at: timestamp, in: &next)
            operationID = UUID()
        }
        for move in moves {
            try stageMove(index: move.index, quantity: move.quantity, from: move.from, to: move.to,
                          operationID: operationID, at: timestamp, in: &next)
            operationID = UUID()
        }
        do {
            try commit(next)
        } catch ShowBudgetStoreFailure.saveFailed {
            // A writer can report failure after completing the atomic rename.
            // Recover that outcome before allowing another inventory operation.
            reload()
            guard isLoaded else { throw ShowBudgetStoreFailure.loadFailed }
            guard hasAppliedInventoryCheck(id) else {
                error = ShowBudgetStoreFailure.saveFailed.localizedDescription
                throw ShowBudgetStoreFailure.saveFailed
            }
        }
    }

    func setInventoryCost(itemID: UUID, totalCostCents: Int64?) throws {
        try requireWritable()
        guard totalCostCents.map(ShowBudgetMoney.isValid) ?? true,
              let index = book.inventory.firstIndex(where: { $0.id == itemID }),
              book.inventory[index].quantity > 0 else { throw ShowTransactionFailure.invalidCost }
        let item = book.inventory[index]
        guard item.remainingCostCents != totalCostCents else { return }
        guard book.costAdjustments.count < ShowBudgetBook.maximumCostAdjustments else { throw ShowBudgetFailure.capacityExceeded }
        var next = book
        next.inventory[index].remainingCostCents = totalCostCents
        let adjustment = ShowInventoryCostAdjustment(id: UUID(), inventoryID: itemID, quantity: item.quantity,
            previousCostCents: item.remainingCostCents, totalCostCents: totalCostCents,
            recordedAt: max(now(), item.acquiredAt))
        next.costAdjustments.append(adjustment)
        next.costMutations.append(try .capturing(kind: .adjustment, operationID: adjustment.id,
            recordedAt: adjustment.recordedAt, itemIDs: [itemID], before: book.inventory, after: next.inventory))
        try commit(next)
    }

    /// Cash-only historical sales are disclosed as uncosted, never reconstructed
    /// from a current quote. Deleted shows and their history remain reportable.
    func profitSummary(showID: UUID? = nil) throws -> ShowProfitSummary {
        var sales: Int64 = 0, fees: Int64 = 0, soldCost: Int64 = 0, profit: Int64 = 0, tradeProfit: Int64 = 0
        var unknownQuantity = 0, unknownLines = 0, uncostedSales = 0, uncostedTrades = 0, incomplete = 0
        func add(_ value: Int64, to total: inout Int64) throws {
            let result = total.addingReportingOverflow(value)
            guard !result.overflow else { throw ShowBudgetFailure.arithmeticOverflow }
            total = result.partialValue
        }
        for show in book.shows where showID == nil || show.id == showID {
            for entry in show.entries where entry.voidedAt == nil {
                if entry.kind == .sale {
                    try add(entry.grossReceivedCents, to: &sales)
                    try add(entry.feeCents, to: &fees)
                    if entry.transactionID == nil { uncostedSales += 1 }
                } else if entry.kind == .trade && entry.transactionID == nil { uncostedTrades += 1 }
            }
        }
        for receipt in book.transactions where receipt.reversedAt == nil && (showID == nil || receipt.showID == showID) && receipt.kind != .purchase {
            let lines = receipt.accounting?.outgoing
            for (index, line) in receipt.outgoing.enumerated() {
                let cost = lines?[index].totalCostCents
                if let cost, receipt.kind == .sale { try add(cost, to: &soldCost) }
                if cost == nil { unknownLines += 1; unknownQuantity += line.quantity }
            }
            if let known = receipt.profitCents {
                try add(known, to: &profit)
                if receipt.kind != .sale { try add(known, to: &tradeProfit) }
            } else {
                incomplete += 1
                // Where per-row proceeds are known, retain the known subtotal.
                if receipt.kind == .sale {
                    for line in lines ?? [] {
                        if let known = line.profitCents { try add(known, to: &profit) }
                    }
                }
            }
        }
        return .init(salesCents: sales, sellingFeesCents: fees, soldCostCents: soldCost,
            knownProfitCents: profit, tradeCashProfitCents: tradeProfit,
            unknownCostQuantity: unknownQuantity, unknownCostLineCount: unknownLines,
            uncostedSaleCount: uncostedSales, incompleteTransactionCount: incomplete, uncostedTradeCount: uncostedTrades)
    }

    /// Card movement, the immutable receipt, and its cash projection all share
    /// the same atomic JSON write. Nothing is published when that write fails.
    @discardableResult
    func recordTransaction(_ draft: ShowTransactionDraft, showID: UUID) throws -> ShowTransactionReceipt {
        try requireWritable()
        if let existing = book.transactions.first(where: { $0.id == draft.id }) {
            guard existing.showID == showID, existing.draft == draft else { throw ShowBudgetStoreFailure.conflictingEntry }
            return existing
        }
        let pending = try preparingTransaction(draft, showID: showID, at: now())
        try commit(pending.book)
        return pending.receipt
    }

    private func preparingTransaction(_ draft: ShowTransactionDraft, showID: UUID, at timestamp: Date,
                                      allowEndedSale: Bool = false) throws -> (book: ShowBudgetBook, receipt: ShowTransactionReceipt) {
        guard let showIndex = book.shows.firstIndex(where: { $0.id == showID && $0.deletedAt == nil }) else {
            throw ShowBudgetStoreFailure.showNotFound
        }
        let show = book.shows[showIndex]
        let status = show.scheduleStatus(on: timestamp, calendar: calendar)
        guard status.allowsRecording || (allowEndedSale && draft.kind == .sale && status == .ended) else {
            throw ShowBudgetStoreFailure.outsideShowDates
        }
        let amounts = try ShowTransactionMath.calculate(draft, saleReinvestmentPercent: show.reinvestmentPercent)
        var accounting = try ShowTransactionMath.preview(draft, inventory: book.inventory,
            saleReinvestmentPercent: show.reinvestmentPercent)
        if let listID = draft.incomingListID {
            guard !hasOwnedInventory(forListID: listID) else { throw ShowTransactionFailure.ownedListAlreadyAdded }
            guard transaction(forListID: listID) == nil else { throw ShowTransactionFailure.incomingListAlreadyUsed }
            let legacyCash = book.shows.flatMap(\.entries).contains {
                $0.transactionID == nil && $0.listID == listID && $0.voidedAt == nil &&
                    ($0.paidCents > 0 || $0.grossReceivedCents > 0 || $0.kind == .purchase || $0.kind == .trade)
            }
            let legacyOutcome = (book.listOutcomeUpdates ?? []).contains {
                $0.listID == listID && ($0.outcomeKind == .purchase || $0.outcomeKind == .trade || $0.outcomeKind == .tradeAndPurchase)
            }
            guard !legacyCash, !legacyOutcome else { throw ShowTransactionFailure.legacyListOutcomeExists }
        }
        guard !book.shows.contains(where: { $0.entries.contains(where: { $0.id == draft.id }) }) else {
            throw ShowBudgetStoreFailure.conflictingEntry
        }
        guard book.transactions.count < ShowBudgetBook.maximumTransactions,
              draft.incoming.count <= ShowBudgetBook.maximumInventoryItems - book.inventory.count else {
            throw ShowBudgetFailure.capacityExceeded
        }
        var next = book
        let stock = Dictionary(uniqueKeysWithValues: book.inventory.map { ($0.id, $0) })
        let outgoingChanges = try ShowTransactionMath.outgoingStockChanges(draft, accounting: accounting,
            inventory: stock.mapValues(ShowCostStockState.init))
        let outgoingAfter = Dictionary(uniqueKeysWithValues: outgoingChanges.map { ($0.after.id, $0.after) })
        for index in next.inventory.indices {
            if let state = outgoingAfter[next.inventory[index].id] { next.inventory[index].restore(state) }
        }
        let usesLocatedOutgoing = draft.usesLocatedOutgoing
        let outgoing = try draft.outgoing.map { selection -> ShowTransactionCardLine in
            guard let item = stock[selection.inventoryID] else { throw ShowTransactionFailure.insufficientStock }
            return ShowTransactionCardLine(inventoryID: item.id, card: item.card, quantity: selection.quantity,
                inventoryLocation: usesLocatedOutgoing ? selection.resolvedLocation(fallback: draft.location) : nil)
        }
        var incoming: [ShowTransactionCardLine] = []
        for (row, cost) in zip(draft.incoming, accounting.incoming) {
            let item = ShowInventoryItem(card: row.card, quantity: row.quantity,
                acquiredByTransactionID: draft.id, acquiredAt: timestamp, remainingCostCents: cost.totalCostCents,
                location: row.inventoryLocation ?? draft.location)
            next.inventory.append(item)
            incoming.append(ShowTransactionCardLine(inventoryID: item.id, card: item.card, quantity: item.quantity))
        }
        accounting.incoming = zip(accounting.incoming, incoming).map { cost, line in cost.replacingInventoryID(line.inventoryID) }
        let receipt = ShowTransactionReceipt(id: draft.id, showID: show.id, showName: show.name,
            kind: draft.kind, recordedAt: timestamp, incomingListID: draft.incomingListID,
            incomingListName: draft.incomingListName, incoming: incoming, outgoing: outgoing,
            incomingValueCents: draft.incomingValueCents, outgoingValueCents: draft.outgoingValueCents,
            paidCents: amounts.paidCents, receivedCents: amounts.receivedCents,
            reinvestedCents: amounts.reinvestedCents, savedCents: amounts.savedCents,
            concessionCents: amounts.concessionCents, reversedAt: nil, draft: draft, accounting: accounting)
        next.transactions.append(receipt)
        next.shows[showIndex].entries.append(ShowBudgetEntry(id: receipt.id, kind: draft.kind.budgetKind,
            paidCents: amounts.paidCents, grossReceivedCents: amounts.receivedCents, feeCents: draft.feeCents,
            reinvestmentPercent: draft.kind == .sale ? show.reinvestmentPercent : 100,
            recordedAt: timestamp, listID: draft.incomingListID, listName: draft.incomingListName,
            note: draft.note, transactionID: receipt.id))
        var mutation = try ShowCostLedgerMutation.capturing(kind: .record, operationID: receipt.id, recordedAt: timestamp,
            itemIDs: outgoingChanges.map(\.after.id) + incoming.map(\.inventoryID), before: book.inventory, after: next.inventory)
        mutation.location = draft.location
        next.costMutations.append(mutation)
        return (next, receipt)
    }

    /// Undo is available after show dates and deletion. Lots retain their own
    /// identity, so unrelated copies cannot conceal a later dependent sale.
    func undoTransaction(_ id: UUID) throws {
        try requireWritable()
        guard let index = book.transactions.firstIndex(where: { $0.id == id }) else {
            throw ShowTransactionFailure.transactionNotFound
        }
        let receipt = book.transactions[index]
        guard receipt.reversedAt == nil else { return }
        let affectedLocations = receipt.draft.stockLocations
        let affectedLots = Set((receipt.incoming + receipt.outgoing).map(\.inventoryID))
        let recordedPosition = book.costMutations.lastIndex { $0.kind == .record && $0.operationID == id }
        let later = book.costMutations.dropFirst((recordedPosition ?? -1) + 1)
        if later.contains(where: { mutation in
            guard mutation.kind.resetsInventory else { return false }
            return affectedLocations.contains(mutation.location) ||
                mutation.confirmedRescanSKUs?.keys.contains(where: affectedLots.contains) == true
        }) { throw ShowTransactionFailure.inventoryRescanned }
        guard !book.reconciliationPreventsUndo(of: receipt) else { throw ShowTransactionFailure.inventoryReconciled }
        let acquired = Set(receipt.incoming.map(\.inventoryID))
        guard !book.transactions.contains(where: { $0.id != id && $0.reversedAt == nil &&
            $0.outgoing.contains(where: { acquired.contains($0.inventoryID) }) }) else {
            throw ShowTransactionFailure.dependentStockUsed
        }
        guard let show = book.shows.firstIndex(where: { $0.id == receipt.showID }),
              let entry = book.shows[show].entries.firstIndex(where: { $0.transactionID == id }) else {
            throw ShowBudgetFailure.invalidBook
        }
        var next = book
        for (index, line) in receipt.incoming.enumerated() {
            let destination = receipt.draft.incoming[index].inventoryLocation ?? receipt.draft.location
            guard let stock = next.inventory.firstIndex(where: { $0.id == line.inventoryID }),
                  next.inventory[stock].quantity == line.quantity,
                  next.inventory[stock].quantity(in: destination) == line.quantity else { throw ShowTransactionFailure.dependentStockUsed }
            next.inventory[stock].changeQuantity(by: -line.quantity, in: destination)
            next.inventory[stock].remainingCostCents = next.inventory[stock].remainingCostCents == nil ? nil : 0
        }
        let outgoingChanges = try ShowTransactionMath.outgoingStockChanges(receipt.draft, accounting: receipt.accounting,
            inventory: Dictionary(uniqueKeysWithValues: next.inventory.map { ($0.id, ShowCostStockState($0)) }), restoring: true)
        let outgoingAfter = Dictionary(uniqueKeysWithValues: outgoingChanges.map { ($0.after.id, $0.after) })
        for index in next.inventory.indices {
            if let state = outgoingAfter[next.inventory[index].id] { next.inventory[index].restore(state) }
        }
        let reversedAt = max(now(), receipt.recordedAt)
        next.transactions[index].reversedAt = reversedAt
        next.shows[show].entries[entry].voidedAt = reversedAt
        var mutation = try ShowCostLedgerMutation.capturing(kind: .undo, operationID: receipt.id, recordedAt: reversedAt,
            itemIDs: receipt.incoming.map(\.inventoryID) + outgoingChanges.map(\.after.id),
            before: book.inventory, after: next.inventory)
        mutation.location = receipt.draft.location
        next.costMutations.append(mutation)
        try commit(next)
        DiagnosticLog.shared.record("show_transaction.undone", ["reason": receipt.kind.rawValue,
            "records": String(receipt.incoming.count + receipt.outgoing.count)])
    }

    /// Deleting a show hides its settings; stock and audit receipts stay durable.
    func deleteShow(showID: UUID) throws {
        try requireWritable()
        guard let index = book.shows.firstIndex(where: { $0.id == showID }) else { throw ShowBudgetStoreFailure.showNotFound }
        guard book.shows[index].deletedAt == nil else { return }
        var next = book
        next.shows[index].deletedAt = max(now(), next.shows[index].createdAt)
        if next.activeShowID == showID { next.activeShowID = nil }
        try commit(next)
        DiagnosticLog.shared.record("show.deleted", ["reason": "history_preserved"])
    }

    private func requireWritable() throws {
        guard isLoaded else { throw ShowBudgetStoreFailure.notLoaded }
        guard !isSaving else { throw ShowBudgetStoreFailure.saving }
    }

    private func commit(_ next: ShowBudgetBook) throws {
        try requireWritable()
        isSaving = true
        defer { isSaving = false }
        do {
            var next = next
            if next.version < 8, next.usesSKURecounts {
                next.firstSKURecountPosition = next.costMutations.firstIndex { $0.scanSource?.matchingPolicy == .skuAware }
                next.version = 8
            } else if next.version == 6 && next.usesPhysicalLocations { next.version = 7 }
            let needsLocatedOperations = next.version < 11 && next.usesLocatedOperations
            let needsCountDecisions = next.version < 12 && next.usesCountDecisions
            if next.version < 10 && (needsLocatedOperations || needsCountDecisions || next.usesDynamicInventories) {
                next.firstSKURecountPosition = next.firstSKURecountPosition ?? book.costMutations.count
                next.firstScopedWebsiteReconciliation = next.firstScopedWebsiteReconciliation ?? next.inventoryReconciliations.count
                next.version = 10
            }
            if needsLocatedOperations { next.version = 11 }
            if needsCountDecisions { next.version = 12 }
            try next.validate()
            let data = try JSONEncoder().encode(next)
            guard data.count <= Self.maximumBytes else { throw ShowBudgetStoreFailure.fileTooLarge }
            do { try write(data, url) }
            catch { throw ShowBudgetStoreFailure.saveFailed }
            book = next
            error = nil
            DiagnosticLog.shared.record("budget.saved")
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription
                ?? ShowBudgetStoreFailure.saveFailed.errorDescription
            DiagnosticLog.shared.record("budget.save_failed")
            throw error
        }
    }

    private static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("show-budgets.json", isDirectory: false)
    }

    private static func readFile(_ url: URL) throws -> Data? {
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: url.path) }
        catch {
            let failure = error as NSError
            if failure.domain == NSCocoaErrorDomain,
               [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code) { return nil }
            throw ShowBudgetStoreFailure.loadFailed
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw ShowBudgetStoreFailure.loadFailed }
        guard let size = attributes[.size] as? NSNumber, size.int64Value <= Int64(maximumBytes) else {
            throw ShowBudgetStoreFailure.fileTooLarge
        }
        let data = try Data(contentsOf: url)
        guard data.count <= maximumBytes else { throw ShowBudgetStoreFailure.fileTooLarge }
        return data
    }

    private static func writeFile(_ data: Data, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Application Support remains included in device backups. Budget and
        // transaction records are user data, not disposable caches.
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
