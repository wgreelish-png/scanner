import Foundation
import CryptoKit
import SwiftData
import Observation

/// The regular scanner saves into a dedicated store until the user finishes.
@MainActor @Observable final class ShowInventoryScanDraft: Identifiable {
    enum Mode: String, Codable, Equatable, Sendable { case replace, add }

    private struct Baseline: Codable, Equatable {
        let inventoryHash: Data
        let mutationCount: Int
        let sourceLocationID: Int?
        let rescanID: UUID?

        @MainActor init(store: ShowBudgetStore) throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            inventoryHash = Data(SHA256.hash(data: try encoder.encode(store.inventory)))
            mutationCount = store.book.costMutations.count
            sourceLocationID = store.inventorySourceLocationID
            rescanID = store.lastInventoryRescanID
        }
    }

    private struct StoredRead: Codable {
        let tag: StickerPrice?

        init(_ reading: ScannerPriceTagReading) {
            if case let .detected(sticker) = reading { tag = sticker }
            else { tag = nil }
        }

        var reading: ScannerPriceTagReading { tag.map(ScannerPriceTagReading.detected) ?? .uncertain }

        var isValid: Bool {
            guard let cents = tag?.integerPriceCents else { return true }
            return cents > 0 && cents % 100 == 0 && ShowBudgetMoney.isValid(cents)
        }
    }

    private struct Document: Codable {
        static let currentVersion = 2

        var version = Self.currentVersion
        let id: UUID
        let mode: Mode
        let sessionID: UUID
        let listID: UUID
        let baseline: Baseline?
        var checkPriceTags: Bool
        let continuationOf: UUID?
        var reads: [UUID: StoredRead] = [:]
        var uncheckedRowIDs: Set<UUID>? = nil

        var hasLegacyAdditivePreference: Bool { version == 1 && mode == .add }
    }

    private final class Lease {
        weak var draft: ShowInventoryScanDraft?

        init(_ draft: ShowInventoryScanDraft) { self.draft = draft }
    }

    private static var leases: [URL: Lease] = [:]

    nonisolated let id: UUID
    let container: ModelContainer
    let batch: ScanBatchDraft
    let mode: Mode
    let checkPriceTags: Bool
    private let directory: URL
    private var document: Document
    private var retired = false
    private var paused = false
    private var pendingTagReads: [UUID: Task<Void, Never>] = [:]
    private var tagReadings: [UUID: ScannerPriceTagReading]
    @ObservationIgnored private var needsReadingSave = false

    var isReadingTags: Bool { !pendingTagReads.isEmpty }
    var continuedSourceID: UUID? { document.continuationOf }

    private init(directory: URL, container: ModelContainer, batch: ScanBatchDraft, document: Document) {
        self.directory = directory
        self.container = container
        self.batch = batch
        self.document = document
        id = document.id
        mode = document.mode
        checkPriceTags = document.checkPriceTags
        let currentIDs = Set(batch.list.cards.map(\.id))
        tagReadings = document.reads.filter { currentIDs.contains($0.key) }.mapValues(\.reading)
        Self.leases = Self.leases.filter { $0.value.draft != nil }
        Self.leases[directory] = Lease(self)
    }

    static func start(game: String, store: ShowBudgetStore, checkPriceTags: Bool = false,
                      mode: Mode = .replace, continuing source: ShowInventoryScanSource? = nil) throws -> ShowInventoryScanDraft {
        guard store.isLoaded else { throw ShowBudgetStoreFailure.notLoaded }
        guard !store.isSaving else { throw ShowBudgetStoreFailure.saving }
        let directory = store.rescanDraftDirectory
        guard !FileManager.default.fileExists(atPath: directory.path) else { throw ShowInventoryRescanFailure.draftExists }
        let template = try SessionService.prepareDraft(game: game, rememberGame: false)
        if let source {
            guard mode == .add, let current = store.scanSources.first(where: { $0.id == source.id }) else {
                throw ShowInventoryRescanFailure.draftUnavailable
            }
            // Preserve the completed source identity without importing its
            // previous rows into the staging store a second time.
            template.list.id = current.id
            template.list.name = current.name
            template.session.listID = current.id
            template.session.listName = current.name
        }
        let document = Document(id: UUID(), mode: mode, sessionID: template.session.id, listID: template.list.id,
            baseline: mode == .replace ? try Baseline(store: store) : nil, checkPriceTags: checkPriceTags,
            continuationOf: source?.id)

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let container = try AppPersistence.open(url: scanURL(in: directory))
            let context = container.mainContext
            context.insert(template.list)
            context.insert(template.session)
            try context.save()
            let batch = try SessionService.restoreStagedDraft(session: template.session, list: template.list, context: context)
            try save(document, in: directory)
            return ShowInventoryScanDraft(directory: directory, container: container, batch: batch, document: document)
        } catch {
            try? retire(at: directory)
            throw ShowInventoryRescanFailure.draftSaveFailed
        }
    }

    static func restore(store: ShowBudgetStore,
                        legacyAdditivePriceTagPreference: Bool? = nil) throws -> ShowInventoryScanDraft? {
        let directory = store.rescanDraftDirectory
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        guard leases[directory]?.draft == nil else { throw ShowInventoryRescanFailure.draftInUse }
        do {
            var document = try load(in: directory)
            if store.isLoaded, isFinished(document, in: store) {
                try retire(at: directory)
                return nil
            }
            let (container, batch) = try openStaging(in: directory, document: document, allowsSave: true)
            if batch.list.cards.isEmpty {
                try retire(at: directory)
                return nil
            }
            if document.hasLegacyAdditivePreference, let preference = legacyAdditivePriceTagPreference {
                // Version 1 hardcoded false for additive scans. It could not
                // express an explicit choice to leave checking off.
                updatePriceTagPreference(preference, document: &document, rowIDs: Set(batch.list.cards.map(\.id)))
                try save(document, in: directory)
            }
            return ShowInventoryScanDraft(directory: directory, container: container, batch: batch, document: document)
        } catch {
            throw ShowInventoryRescanFailure.draftUnavailable
        }
    }

    static func hasSavedDraft(store: ShowBudgetStore) -> Bool {
        FileManager.default.fileExists(atPath: store.rescanDraftDirectory.path)
    }

    static func savedMode(store: ShowBudgetStore) -> Mode? {
        (try? load(in: store.rescanDraftDirectory))?.mode
    }

    static func savedPriceTagPreference(store: ShowBudgetStore) -> Bool? {
        guard let document = try? load(in: store.rescanDraftDirectory),
              !document.hasLegacyAdditivePreference else { return nil }
        return document.checkPriceTags
    }

    static func setSavedPriceTagPreference(_ enabled: Bool, store: ShowBudgetStore) throws {
        let directory = store.rescanDraftDirectory
        guard leases[directory]?.draft == nil else { throw ShowInventoryRescanFailure.draftInUse }
        guard var document = try? load(in: directory) else { throw ShowInventoryRescanFailure.draftUnavailable }
        guard document.hasLegacyAdditivePreference || document.checkPriceTags != enabled else { return }
        let rowIDs: Set<UUID>
        do {
            let (container, batch) = try openStaging(in: directory, document: document, allowsSave: false)
            rowIDs = withExtendedLifetime(container) { Set(batch.list.cards.map(\.id)) }
        } catch { throw ShowInventoryRescanFailure.draftUnavailable }
        updatePriceTagPreference(enabled, document: &document, rowIDs: rowIDs)
        do { try save(document, in: directory) }
        catch { throw ShowInventoryRescanFailure.draftSaveFailed }
    }

    private static func updatePriceTagPreference(_ enabled: Bool, document: inout Document, rowIDs: Set<UUID>) {
        var unchecked = (document.uncheckedRowIDs ?? []).intersection(rowIDs)
        document.reads = document.reads.filter { rowIDs.contains($0.key) }
        if enabled, !document.checkPriceTags {
            // Scanning before opt-in cannot create a tag review.
            unchecked.formUnion(rowIDs.subtracting(document.reads.keys))
        } else if !enabled, document.checkPriceTags {
            // Preserve the need to check earlier manual or no-image adds.
            for id in rowIDs.subtracting(unchecked) where document.reads[id] == nil {
                document.reads[id] = StoredRead(.uncertain)
            }
        }
        document.uncheckedRowIDs = unchecked.isEmpty ? nil : unchecked
        document.version = Document.currentVersion
        document.checkPriceTags = enabled
    }

    static func discardSavedDraft(store: ShowBudgetStore) throws {
        let directory = store.rescanDraftDirectory
        guard leases[directory]?.draft == nil else { throw ShowInventoryRescanFailure.draftInUse }
        try retire(at: directory)
    }

    func isCurrent(in store: ShowBudgetStore) throws -> Bool {
        guard store.isLoaded else { return false }
        if let baseline = document.baseline { return try Baseline(store: store) == baseline }
        return true
    }

    func persistPendingChanges() throws {
        guard !retired, !paused else { return }
        do {
            let context = container.mainContext
            if context.hasChanges { try context.save() }
            if needsReadingSave || !document.reads.isEmpty || document.uncheckedRowIDs != nil {
                let rowIDs = Set(batch.list.cards.map(\.id))
                let currentReads = tagReadings.filter { rowIDs.contains($0.key) }
                let unchecked = (document.uncheckedRowIDs ?? []).intersection(rowIDs)
                guard needsReadingSave || currentReads.count != document.reads.count ||
                    unchecked.count != (document.uncheckedRowIDs?.count ?? 0) else { return }
                try verifyCurrentDraft()
                var updated = document
                updated.reads = currentReads.mapValues(StoredRead.init)
                updated.uncheckedRowIDs = unchecked.isEmpty ? nil : unchecked
                try Self.save(updated, in: directory)
                document = updated
                tagReadings = currentReads
                needsReadingSave = false
            }
        } catch { throw ShowInventoryRescanFailure.draftSaveFailed }
    }

    func pause() throws {
        guard !retired, !paused else { return }
        guard !isReadingTags else { throw ShowInventoryRescanFailure.readingTags }
        try persistPendingChanges()
        if batch.list.cards.isEmpty {
            try verifyCurrentDraft()
            try Self.retire(at: directory)
            retired = true
        }
        paused = true
        releaseLease()
    }

    func finish(in store: ShowBudgetStore, approvals: TagApprovalStore = .shared) throws {
        guard store.rescanDraftDirectory == directory else { throw ShowInventoryRescanFailure.draftUnavailable }
        guard !store.isSaving else { throw ShowBudgetStoreFailure.saving }
        // A previous write might have completed before the scanner acknowledged
        // it. Confirm the durable outcome before applying any rows again.
        store.reload()
        guard store.isLoaded else { throw ShowBudgetStoreFailure.notLoaded }
        if Self.isFinished(document, in: store) {
            retireAfterFinish()
            return
        }
        try verifyCurrentDraft()
        guard !isReadingTags else { throw ShowInventoryRescanFailure.readingTags }
        try persistPendingChanges()
        guard try isCurrent(in: store) else { throw ShowInventoryRescanFailure.stockChanged }
        let stagedRows = try rows()
        let tagCheck = tagCheck(approvals: approvals)
        switch mode {
        case .replace:
            try store.replaceWithOwnedCount(stagedRows, expectedInventory: store.inventory,
                expectedRescanID: document.baseline?.rescanID, tagCheck: tagCheck, operationID: id,
                sourceListID: batch.list.id, sourceListName: batch.list.name, sourceGame: batch.session.game)
        case .add:
            try store.addOwnedInventory(listID: batch.list.id, listName: batch.list.name,
                rows: stagedRows, source: .showScan, tagCheck: tagCheck, operationID: id)
        }
        retireAfterFinish()
    }

    /// A pending read stays attached to its saved physical row. Rows without
    /// a camera observation still require a visual check.
    func tagReading(for rowID: UUID) -> ScannerPriceTagReading? {
        guard batch.list.cards.contains(where: { $0.id == rowID }) else { return .uncertain }
        if pendingTagReads[rowID] != nil { return nil }
        return tagReadings[rowID] ?? .uncertain
    }

    func hasRecordedTag(for rowID: UUID) -> Bool {
        tagReadings[rowID] != nil && batch.list.cards.contains { $0.id == rowID }
    }

    func readTag(for rowID: UUID, image: Data) {
        guard checkPriceTags, !retired, !paused, pendingTagReads[rowID] == nil, pendingTagReads.count < 4 else { return }
        pendingTagReads[rowID] = Task { [weak self] in
            let reading = await ScannerPriceTagRecognizer.read(image)
            guard let self, !Task.isCancelled else { return }
            self.pendingTagReads.removeValue(forKey: rowID)
            do { try self.recordTagReading(reading, for: rowID) }
            catch { DiagnosticLog.shared.record("show_inventory.draft_tag_save_failed") }
        }
    }

    func recordTagReading(_ reading: ScannerPriceTagReading, for rowID: UUID) throws {
        guard checkPriceTags, !retired, !paused, batch.list.cards.contains(where: { $0.id == rowID }),
              StoredRead(reading).isValid else { return }
        tagReadings[rowID] = reading
        needsReadingSave = true
        try persistPendingChanges()
    }

    func cancelTagReads() {
        for task in pendingTagReads.values { task.cancel() }
        pendingTagReads.removeAll()
    }

    func forgetTag(for rowID: UUID) {
        pendingTagReads.removeValue(forKey: rowID)?.cancel()
        guard !retired, !paused else { return }
        let removed = tagReadings.removeValue(forKey: rowID)
        guard removed != nil || document.reads[rowID] != nil ||
            document.uncheckedRowIDs?.contains(rowID) == true else { return }
        needsReadingSave = true
        do { try persistPendingChanges() }
        catch { DiagnosticLog.shared.record("show_inventory.draft_tag_save_failed") }
    }

    func tagCheck(approvals: TagApprovalStore = .shared) -> ShowRescanTagCheck? {
        let readings = readingsForCurrentRows()
        guard checkPriceTags || !readings.isEmpty else { return nil }
        let tags = approvals.isLoaded ? Dictionary(uniqueKeysWithValues: approvals.records.map { ($0.id, $0.approvedTag) }) : [:]
        return ShowRescanTagCheck(readings: readings, approvedTags: tags, reviewUnobservedRows: checkPriceTags,
            uncheckedRowIDs: document.uncheckedRowIDs ?? [])
    }

    private func readingsForCurrentRows() -> [UUID: ScannerPriceTagReading] {
        guard !tagReadings.isEmpty else { return [:] }
        let rowIDs = Set(batch.list.cards.map(\.id))
        return tagReadings.filter { rowIDs.contains($0.key) }
    }

    func rows() throws -> [ShowIncomingCard] {
        try Self.incomingRows(in: batch.list)
    }

    private static func incomingRows(in list: CardList) throws -> [ShowIncomingCard] {
        try list.orderedCards.map {
            ShowIncomingCard(id: $0.id, card: try JSONDecoder().decode(CardCandidate.self, from: $0.data),
                quantity: $0.quantity)
        }
    }

    private static func isFinished(_ document: Document, in store: ShowBudgetStore) -> Bool {
        switch document.mode {
        case .replace: return store.hasInventoryRescan(document.id)
        case .add:
            if store.hasOwnedInventoryOperation(document.id) { return true }
            // Initial drafts from older builds used the list ID to identify
            // their first transfer. A continuation already has that receipt.
            return document.continuationOf == nil && store.hasOwnedInventory(forListID: document.listID)
        }
    }

    private func verifyCurrentDraft() throws {
        guard !retired, !paused, Self.leases[directory]?.draft === self,
              try Self.load(in: directory).id == id else { throw ShowInventoryRescanFailure.draftUnavailable }
    }

    private func retireAfterFinish() {
        guard !retired else { return }
        do {
            try verifyCurrentDraft()
            try Self.retire(at: directory)
        } catch {
            // The ledger already records this operation. Restore can retire
            // the staging store after a crash or failed cleanup.
            DiagnosticLog.shared.record("show_inventory.draft_cleanup_failed")
        }
        retired = true
        releaseLease()
    }

    private func releaseLease() {
        if Self.leases[directory]?.draft === self { Self.leases.removeValue(forKey: directory) }
    }

    private static func scanURL(in directory: URL) -> URL { directory.appendingPathComponent("scan.store") }
    private static func documentURL(in directory: URL) -> URL { directory.appendingPathComponent("draft.json") }

    private static func openStaging(in directory: URL, document: Document, allowsSave: Bool) throws -> (ModelContainer, ScanBatchDraft) {
        let url = scanURL(in: directory)
        guard FileManager.default.fileExists(atPath: url.path) else { throw ShowInventoryRescanFailure.draftUnavailable }
        let container = try AppPersistence.open(url: url, allowsSave: allowsSave)
        let context = container.mainContext
        var sessionQuery = FetchDescriptor<ScanSession>()
        sessionQuery.fetchLimit = 2
        var listQuery = FetchDescriptor<CardList>()
        listQuery.fetchLimit = 2
        let sessions = try context.fetch(sessionQuery)
        let lists = try context.fetch(listQuery)
        guard sessions.count == 1, lists.count == 1, let session = sessions.first, let list = lists.first,
              session.id == document.sessionID, list.id == document.listID,
              list.cards.count <= ShowBudgetBook.maximumInventoryItems,
              list.cards.allSatisfy({ (1...ShowBudgetBook.maximumQuantity).contains($0.quantity) }) else {
            throw ShowInventoryRescanFailure.draftUnavailable
        }
        return (container, try SessionService.restoreStagedDraft(session: session, list: list, context: context))
    }

    private static func load(in directory: URL) throws -> Document {
        let url = documentURL(in: directory)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber, size.int64Value <= Int64(ShowBudgetStore.maximumBytes) else {
            throw ShowInventoryRescanFailure.draftUnavailable
        }
        let bytes = try Data(contentsOf: url)
        guard bytes.count <= ShowBudgetStore.maximumBytes else { throw ShowInventoryRescanFailure.draftUnavailable }
        let document = try JSONDecoder().decode(Document.self, from: bytes)
        guard (1...Document.currentVersion).contains(document.version),
              document.reads.count <= ShowBudgetBook.maximumInventoryItems,
              (document.uncheckedRowIDs?.count ?? 0) <= ShowBudgetBook.maximumInventoryItems,
              document.version != 1 || document.uncheckedRowIDs == nil,
              document.mode == .replace ? document.baseline?.inventoryHash.count == 32
                  : document.baseline == nil,
              document.continuationOf.map({ document.version != 1 && document.mode == .add && $0 == document.listID }) ?? true,
              !document.hasLegacyAdditivePreference || !document.checkPriceTags,
              document.version != 1 || document.checkPriceTags || document.reads.isEmpty,
              document.reads.values.allSatisfy(\.isValid) else {
            throw ShowInventoryRescanFailure.draftUnavailable
        }
        return document
    }

    private static func save(_ document: Document, in directory: URL) throws {
        let bytes = try JSONEncoder().encode(document)
        guard bytes.count <= ShowBudgetStore.maximumBytes,
              document.reads.count <= ShowBudgetBook.maximumInventoryItems else { throw ShowInventoryRescanFailure.draftSaveFailed }
        try bytes.write(to: documentURL(in: directory), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private static func retire(at directory: URL) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let removed = directory.appendingPathExtension("discarded-" + UUID().uuidString)
        try FileManager.default.moveItem(at: directory, to: removed)
        do { try FileManager.default.removeItem(at: removed) }
        catch { DiagnosticLog.shared.record("show_inventory.draft_cleanup_failed") }
    }
}

struct ShowInventoryPendingScanPreview {
    let draftID: UUID
    let sourceID: UUID
    let name: String
    let mode: ShowInventoryScanDraft.Mode
    let isContinuation: Bool
    let rows: [ShowIncomingCard]
    let printedTags: [UUID: StickerPrice]
    let newQuantity: Int
    let totalQuantity: Int
}

extension ShowInventoryScanDraft {
    /// Reading Source does not acquire the scanner lease or acknowledge a completed draft.
    static func savedPreview(store: ShowBudgetStore) throws -> ShowInventoryPendingScanPreview? {
        let directory = store.rescanDraftDirectory
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        guard leases[directory]?.draft == nil else { throw ShowInventoryRescanFailure.draftInUse }
        guard store.isLoaded else { throw ShowBudgetStoreFailure.notLoaded }
        do {
            let document = try load(in: directory)
            guard !isFinished(document, in: store) else { return nil }
            let (container, batch) = try openStaging(in: directory, document: document, allowsSave: false)
            return try withExtendedLifetime(container) {
                let rows = try incomingRows(in: batch.list)
                guard !rows.isEmpty else { return nil }
                let sourceID = document.continuationOf ?? document.listID
                var previousQuantity = 0
                if document.continuationOf != nil {
                    guard let source = store.scanSources.first(where: { $0.id == sourceID }) else {
                        throw ShowInventoryRescanFailure.draftUnavailable
                    }
                    previousQuantity = source.quantity
                }
                let newQuantity = rows.reduce(0) { $0 + $1.quantity }
                var tags: [UUID: StickerPrice] = [:]
                for row in rows {
                    if let tag = document.reads[row.id]?.tag { tags[row.id] = tag }
                }
                return ShowInventoryPendingScanPreview(draftID: document.id, sourceID: sourceID,
                    name: batch.list.name, mode: document.mode, isContinuation: document.continuationOf != nil,
                    rows: rows, printedTags: tags, newQuantity: newQuantity, totalQuantity: previousQuantity + newQuantity)
            }
        } catch {
            throw ShowInventoryRescanFailure.draftUnavailable
        }
    }
}
