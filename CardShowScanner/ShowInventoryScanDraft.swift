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
        var version = 1
        let id: UUID
        let mode: Mode
        let sessionID: UUID
        let listID: UUID
        let baseline: Baseline?
        let checkPriceTags: Bool
        var reads: [UUID: StoredRead] = [:]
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
                      mode: Mode = .replace) throws -> ShowInventoryScanDraft {
        guard store.isLoaded else { throw ShowBudgetStoreFailure.notLoaded }
        guard !store.isSaving else { throw ShowBudgetStoreFailure.saving }
        let directory = store.rescanDraftDirectory
        guard !FileManager.default.fileExists(atPath: directory.path) else { throw ShowInventoryRescanFailure.draftExists }
        let template = try SessionService.prepareDraft(game: game, rememberGame: false)
        let document = Document(id: UUID(), mode: mode, sessionID: template.session.id, listID: template.list.id,
            baseline: mode == .replace ? try Baseline(store: store) : nil, checkPriceTags: mode == .replace && checkPriceTags)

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

    static func restore(store: ShowBudgetStore) throws -> ShowInventoryScanDraft? {
        let directory = store.rescanDraftDirectory
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        guard leases[directory]?.draft == nil else { throw ShowInventoryRescanFailure.draftInUse }
        do {
            let document = try load(in: directory)
            if store.isLoaded, isFinished(document, in: store) {
                try retire(at: directory)
                return nil
            }
            let scanURL = scanURL(in: directory)
            guard FileManager.default.fileExists(atPath: scanURL.path) else { throw ShowInventoryRescanFailure.draftUnavailable }
            let container = try AppPersistence.open(url: scanURL)
            let context = container.mainContext
            let sessions = try context.fetch(FetchDescriptor<ScanSession>())
            let lists = try context.fetch(FetchDescriptor<CardList>())
            guard sessions.count == 1, lists.count == 1, let session = sessions.first, let list = lists.first,
                  session.id == document.sessionID, list.id == document.listID,
                  list.cards.count <= ShowBudgetBook.maximumInventoryItems,
                  list.cards.allSatisfy({ (1...ShowBudgetBook.maximumQuantity).contains($0.quantity) }) else {
                throw ShowInventoryRescanFailure.draftUnavailable
            }
            if list.cards.isEmpty {
                try retire(at: directory)
                return nil
            }
            let batch = try SessionService.restoreStagedDraft(session: session, list: list, context: context)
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
            if needsReadingSave {
                try verifyCurrentDraft()
                let rowIDs = Set(batch.list.cards.map(\.id))
                document.reads = tagReadings.filter { rowIDs.contains($0.key) }.mapValues(StoredRead.init)
                try Self.save(document, in: directory)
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
        switch mode {
        case .replace:
            try store.replaceWithOwnedCount(stagedRows, expectedInventory: store.inventory,
                expectedRescanID: document.baseline?.rescanID, tagCheck: tagCheck(approvals: approvals), operationID: id)
        case .add:
            try store.addOwnedInventory(listID: batch.list.id, listName: batch.list.name, rows: stagedRows)
        }
        retireAfterFinish()
    }

    /// A pending read stays attached to its saved physical row. Rows without
    /// a camera observation still require a visual check.
    func tagReading(for rowID: UUID) -> ScannerPriceTagReading? {
        if pendingTagReads[rowID] != nil { return nil }
        return tagReadings[rowID] ?? .uncertain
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

    func tagCheck(approvals: TagApprovalStore = .shared) -> ShowRescanTagCheck? {
        guard checkPriceTags else { return nil }
        let tags = approvals.isLoaded ? Dictionary(uniqueKeysWithValues: approvals.records.map { ($0.id, $0.approvedTag) }) : [:]
        return ShowRescanTagCheck(readings: tagReadings, approvedTags: tags)
    }

    func rows() throws -> [ShowIncomingCard] {
        try batch.list.orderedCards.map {
            ShowIncomingCard(id: $0.id, card: try JSONDecoder().decode(CardCandidate.self, from: $0.data),
                quantity: $0.quantity)
        }
    }

    private static func isFinished(_ document: Document, in store: ShowBudgetStore) -> Bool {
        switch document.mode {
        case .replace: return store.hasInventoryRescan(document.id)
        case .add: return store.hasOwnedInventory(forListID: document.listID)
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

    private static func load(in directory: URL) throws -> Document {
        let url = documentURL(in: directory)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber, size.int64Value <= Int64(ShowBudgetStore.maximumBytes) else {
            throw ShowInventoryRescanFailure.draftUnavailable
        }
        let bytes = try Data(contentsOf: url)
        guard bytes.count <= ShowBudgetStore.maximumBytes else { throw ShowInventoryRescanFailure.draftUnavailable }
        let document = try JSONDecoder().decode(Document.self, from: bytes)
        guard document.version == 1, document.reads.count <= ShowBudgetBook.maximumInventoryItems,
              document.mode == .replace ? document.baseline?.inventoryHash.count == 32
                  : document.baseline == nil && !document.checkPriceTags,
              document.checkPriceTags || document.reads.isEmpty,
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
