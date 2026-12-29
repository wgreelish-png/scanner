import Foundation
import CryptoKit
import SwiftData
import Observation

/// The regular scanner saves into a dedicated store until the user finishes.
@MainActor @Observable final class ShowInventoryScanDraft: Identifiable {
    // On disk .replace identifies a post-show count with a stock baseline.
    // The user can still choose either outcome when reviewing that count.
    enum Mode: String, Codable, Hashable, Sendable { case replace, add }

    struct HomeResume: Identifiable, Hashable, Sendable {
        let id: UUID
        let location: ShowInventoryLocation
        let mode: Mode
        let modifiedAt: Date
        let game: String?
        let quantity: Int?
    }

    /// A disposable shortcut for paused scans. Opening a scan always validates
    /// its real manifest, staging store and stock baseline again.
    private struct HomeIndex: Codable {
        let id: UUID
        let mode: Mode
        let listID: UUID
        let continuationOf: UUID?
        let location: ShowInventoryLocation
        let manifestDate: Date
        let game: String?
        let quantity: Int?

        init(_ document: Document, manifestDate: Date, game: String? = nil, quantity: Int? = nil) {
            id = document.id
            mode = document.mode
            listID = document.listID
            continuationOf = document.continuationOf
            location = document.effectiveLocation
            self.manifestDate = manifestDate
            self.game = game
            self.quantity = quantity
        }
    }

    private struct Baseline: Codable, Equatable {
        private struct Lot: Encodable {
            let id: UUID
            let card: CardIdentity
            let quantity: Int
        }

        let inventoryHash: Data
        let mutationCount: Int
        let sourceLocationID: Int?
        let rescanID: UUID?

        @MainActor init(store: ShowBudgetStore, location: ShowInventoryLocation?) throws {
            if let location {
                // Another bin can share a lot and its cost basis. Only this
                // bin's stock identity and copy counts are being replaced.
                let lots = store.inventory(in: location).map { Lot(id: $0.id,
                    card: $0.card.showRescanIdentity, quantity: $0.quantity) }
                inventoryHash = try Self.hash(lots)
                mutationCount = store.book.costMutations.lazy.filter { Self.changesStock($0, in: location) }.count
                sourceLocationID = nil
                rescanID = store.lastInventoryRescanID(in: location)
            } else {
                // Preserve an exact comparison with existing draft manifests.
                inventoryHash = try Self.hash(store.inventory)
                mutationCount = store.book.costMutations.count
                sourceLocationID = store.inventorySourceLocationID
                rescanID = store.lastInventoryRescanID
            }
        }

        @MainActor func matchesLegacyStock(in store: ShowBudgetStore) throws -> Bool {
            if try Baseline(store: store, location: nil) == self { return true }
            let location = ShowInventoryLocation.legacyDefault
            let mutations = store.book.costMutations
            guard mutationCount >= 0, mutationCount <= mutations.count,
                  !mutations.dropFirst(mutationCount).contains(where: { Self.changesStock($0, in: location) }),
                  store.lastInventoryRescanID(in: location) == rescanID else { return false }
            // Verify the original whole-book checksum after changes that left
            // the Top Loaders count unchanged.
            var states = Dictionary(uniqueKeysWithValues: store.book.costLedgerBaseline.map { ($0.id, $0) })
            if sourceLocationID == nil, store.inventorySourceLocationID != nil {
                for item in store.inventory where item.sourceInventoryID != nil && item.acquiredByReconciliationID == nil {
                    guard let seeded = states[item.id] else { continue }
                    guard seeded.quantity(in: location) == 0 else { return false }
                    states.removeValue(forKey: item.id)
                }
            }
            for mutation in mutations.prefix(mutationCount) {
                for change in mutation.changes { states[change.after.id] = change.after }
            }
            let original = store.inventory.compactMap { item -> ShowInventoryItem? in
                guard let state = states[item.id] else { return nil }
                var restored = item
                restored.restore(state)
                return restored
            }
            return try Self.hash(original) == inventoryHash
        }

        private static func changesStock(_ mutation: ShowCostLedgerMutation, in location: ShowInventoryLocation) -> Bool {
            mutation.kind == .rescan && mutation.location == location ||
                mutation.changes.contains { $0.changesQuantity(in: location) }
        }

        private static func hash(_ value: some Encodable) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return Data(SHA256.hash(data: try encoder.encode(value)))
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

    private struct SavedDecision: Codable, Equatable {
        let missing: Int
        let value: ShowCountDecision
    }

    private struct Document: Codable {
        static let currentVersion = 2

        var version = Self.currentVersion
        let id: UUID
        let mode: Mode
        let sessionID: UUID
        let listID: UUID
        var baseline: Baseline?
        var checkPriceTags: Bool
        let continuationOf: UUID?
        var reads: [UUID: StoredRead] = [:]
        var decisions: [UUID: SavedDecision]? = nil
        var uncheckedRowIDs: Set<UUID>? = nil
        var location: ShowInventoryLocation? = nil

        var hasLegacyAdditivePreference: Bool { version == 1 && mode == .add }
        var effectiveLocation: ShowInventoryLocation { location ?? .legacyDefault }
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
    let rescanConditions: RescanConditionIndex?
    let checkPriceTags: Bool
    let location: ShowInventoryLocation
    private let directory: URL
    private var document: Document
    private var retired = false
    private var paused = false
    private var pendingTagReads: [UUID: Task<Void, Never>] = [:]
    private var tagReadings: [UUID: ScannerPriceTagReading]
    @ObservationIgnored private var needsReadingSave = false

    var isReadingTags: Bool { !pendingTagReads.isEmpty }
    var continuedSourceID: UUID? { document.continuationOf }

    private init(directory: URL, container: ModelContainer, batch: ScanBatchDraft, document: Document, store: ShowBudgetStore) {
        self.directory = directory
        self.container = container
        self.batch = batch
        self.document = document
        id = document.id
        mode = document.mode
        rescanConditions = document.mode == .replace && store.isLoaded
            ? RescanConditionIndex(inventory: store.inventory, location: document.effectiveLocation) : nil
        checkPriceTags = document.checkPriceTags
        location = document.effectiveLocation
        let currentIDs = Set(batch.list.cards.map(\.id))
        tagReadings = document.reads.filter { currentIDs.contains($0.key) }.mapValues(\.reading)
        // SwiftData may have saved a pocket immediately before the process
        // stopped, before the separate sticker manifest could be written.
        if checkPriceTags {
            let pockets = batch.list.cards.compactMap { $0.binderPosition == nil ? nil : $0.id }
            if !pockets.isEmpty {
                self.document.uncheckedRowIDs = (document.uncheckedRowIDs ?? []).union(pockets)
            }
        }
        Self.leases = Self.leases.filter { $0.value.draft != nil }
        Self.leases[directory] = Lease(self)
    }

    static func start(game: String, store: ShowBudgetStore, checkPriceTags: Bool = false,
                      mode: Mode = .replace, continuing source: ShowInventoryScanSource? = nil,
                      location: ShowInventoryLocation = .legacyDefault) throws -> ShowInventoryScanDraft {
        guard store.isLoaded else { throw ShowBudgetStoreFailure.notLoaded }
        guard !store.isSaving else { throw ShowBudgetStoreFailure.saving }
        guard ShowInventoryLocation(rawValue: location.rawValue) != nil else { throw ShowInventoryRescanFailure.draftUnavailable }
        let directory = draftDirectory(store: store, location: location)
        guard !FileManager.default.fileExists(atPath: directory.path) else { throw ShowInventoryRescanFailure.draftExists }
        let template = try SessionService.prepareDraft(game: game, rememberGame: false)
        if let source {
            guard mode == .add, let current = store.scanSources.first(where: { $0.id == source.id && $0.location == location }) else {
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
            baseline: mode == .replace ? try Baseline(store: store, location: location) : nil,
            checkPriceTags: checkPriceTags, continuationOf: source?.id, location: location)

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let container = try AppPersistence.open(url: scanURL(in: directory))
            let context = container.mainContext
            context.insert(template.list)
            context.insert(template.session)
            try context.save()
            let batch = try SessionService.restoreStagedDraft(session: template.session, list: template.list, context: context)
            try save(document, in: directory)
            return ShowInventoryScanDraft(directory: directory, container: container, batch: batch, document: document, store: store)
        } catch {
            try? retire(at: directory)
            throw ShowInventoryRescanFailure.draftSaveFailed
        }
    }

    static func restore(store: ShowBudgetStore,
                        legacyAdditivePriceTagPreference: Bool? = nil,
                        location: ShowInventoryLocation = .legacyDefault,
                        expectedDraftID: UUID? = nil, expectedMode: Mode? = nil) throws -> ShowInventoryScanDraft? {
        let directory = draftDirectory(store: store, location: location)
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        guard leases[directory]?.draft == nil else { throw ShowInventoryRescanFailure.draftInUse }
        guard !store.isSaving else { throw ShowBudgetStoreFailure.saving }
        do {
            var document = try load(in: directory, location: location)
            // A different draft may occupy this location since Home was shown.
            // Check before migrating preferences, retiring, or opening any rows.
            if let expectedDraftID {
                guard expectedDraftID == document.id, expectedMode == nil || expectedMode == document.mode else {
                    throw ShowInventoryRescanFailure.draftExists
                }
            }
            // Recheck the durable book even if the preview was current. Another
            // screen can have moved stock before a shortcut or location switch.
            store.reload()
            guard store.isLoaded else { throw ShowBudgetStoreFailure.notLoaded }
            if isFinished(document, in: store) {
                try retire(at: directory)
                return nil
            }
            let (container, batch) = try openStaging(in: directory, document: document)
            if batch.list.cards.isEmpty {
                try retire(at: directory)
                return nil
            }
            // A new additive scan can clear an already acknowledged or empty
            // staging store, but must leave an unfinished count alone.
            if let expectedMode, expectedMode != document.mode { throw ShowInventoryRescanFailure.draftExists }
            // No lease, condition lookup or preference migration for a stale
            // count. The original scan remains available through savedPreview.
            guard try isCurrent(document, in: store) else { throw ShowInventoryRescanFailure.stockChanged }
            var needsSave = false
            if document.location == nil {
                if document.baseline != nil { document.baseline = try Baseline(store: store, location: location) }
                document.location = location
                needsSave = true
            }
            if document.hasLegacyAdditivePreference, let preference = legacyAdditivePriceTagPreference {
                // Version 1 hardcoded false for additive scans. It could not
                // express an explicit choice to leave checking off.
                updatePriceTagPreference(preference, document: &document, rowIDs: Set(batch.list.cards.map(\.id)))
                needsSave = true
            }
            if needsSave { try save(document, in: directory) }
            // If interrupted during this session, fall back to the manifest
            // rather than showing the previous session's copy count.
            try? FileManager.default.removeItem(at: homeIndexURL(in: directory))
            return ShowInventoryScanDraft(directory: directory, container: container, batch: batch, document: document, store: store)
        } catch let error as ShowBudgetStoreFailure {
            throw error
        } catch ShowInventoryRescanFailure.stockChanged {
            throw ShowInventoryRescanFailure.stockChanged
        } catch ShowInventoryRescanFailure.draftExists {
            throw ShowInventoryRescanFailure.draftExists
        } catch {
            throw ShowInventoryRescanFailure.draftUnavailable
        }
    }

    static func hasSavedDraft(store: ShowBudgetStore, location: ShowInventoryLocation = .legacyDefault) -> Bool {
        FileManager.default.fileExists(atPath: draftDirectory(store: store, location: location).path)
    }

    /// No leases, migrations, stock checksums or SwiftData connections on Home.
    static func homeResumes(store: ShowBudgetStore, locations: [ShowInventoryLocation]) -> [HomeResume] {
        guard store.isLoaded, !locations.isEmpty else { return [] }
        let files = FileManager.default
        let parent = store.rescanDraftDirectory.deletingLastPathComponent()
        guard let names = try? files.contentsOfDirectory(atPath: parent.path) else { return [] }
        let directories = Set(names)
        return Set(locations).compactMap { location -> HomeResume? in
            let directory = draftDirectory(store: store, location: location)
            guard directories.contains(directory.lastPathComponent), leases[directory]?.draft == nil,
                  files.fileExists(atPath: scanURL(in: directory).path),
                  let manifestDate = Self.manifestDate(in: directory) else { return nil }
            let cache = homeIndexURL(in: directory)
            let index: HomeIndex
            let date: Date
            if let values = try? cache.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
               let modified = values.contentModificationDate, let size = values.fileSize, size <= 4096,
               let cached = try? JSONDecoder().decode(HomeIndex.self, from: Data(contentsOf: cache)),
               cached.manifestDate == manifestDate, cached.location == location {
                index = cached
                date = modified
            } else {
                // Older builds and interrupted sessions have no cached totals.
                guard let document = try? load(in: directory, location: location) else { return nil }
                index = HomeIndex(document, manifestDate: manifestDate)
                date = manifestDate
            }
            guard !isFinished(id: index.id, mode: index.mode, listID: index.listID,
                              continuationOf: index.continuationOf, in: store) else { return nil }
            return HomeResume(id: index.id, location: location, mode: index.mode,
                              modifiedAt: date, game: index.game, quantity: index.quantity)
        }.sorted {
            if $0.modifiedAt != $1.modifiedAt { return $0.modifiedAt > $1.modifiedAt }
            return $0.location.rawValue < $1.location.rawValue
        }
    }

    static func savedMode(store: ShowBudgetStore, location: ShowInventoryLocation = .legacyDefault) -> Mode? {
        (try? load(in: draftDirectory(store: store, location: location), location: location))?.mode
    }

    static func savedPriceTagPreference(store: ShowBudgetStore, location: ShowInventoryLocation = .legacyDefault) -> Bool? {
        guard let document = try? load(in: draftDirectory(store: store, location: location), location: location),
              !document.hasLegacyAdditivePreference else { return nil }
        return document.checkPriceTags
    }

    static func setSavedPriceTagPreference(_ enabled: Bool, store: ShowBudgetStore,
                                           location: ShowInventoryLocation = .legacyDefault) throws {
        let directory = draftDirectory(store: store, location: location)
        guard leases[directory]?.draft == nil else { throw ShowInventoryRescanFailure.draftInUse }
        guard var document = try? load(in: directory, location: location) else { throw ShowInventoryRescanFailure.draftUnavailable }
        guard document.hasLegacyAdditivePreference || document.checkPriceTags != enabled else { return }
        let rowIDs: Set<UUID>
        do {
            let (container, batch) = try openStaging(in: directory, document: document, forInspection: true)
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

    static func discardSavedDraft(store: ShowBudgetStore, location: ShowInventoryLocation = .legacyDefault) throws {
        let directory = draftDirectory(store: store, location: location)
        guard leases[directory]?.draft == nil else { throw ShowInventoryRescanFailure.draftInUse }
        try retire(at: directory)
    }

    func isCurrent(in store: ShowBudgetStore) throws -> Bool {
        try Self.isCurrent(document, in: store)
    }

    private static func isCurrent(_ document: Document, in store: ShowBudgetStore) throws -> Bool {
        guard store.isLoaded else { return false }
        guard let baseline = document.baseline else { return true }
        guard let location = document.location else { return try baseline.matchesLegacyStock(in: store) }
        return try Baseline(store: store, location: location) == baseline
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
        } else if let date = Self.manifestDate(in: directory) {
            let index = HomeIndex(document, manifestDate: date, game: batch.session.game, quantity: batch.list.quantity)
            try? JSONEncoder().encode(index).write(to: Self.homeIndexURL(in: directory),
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        paused = true
        releaseLease()
    }

    /// Preview the same physical lots as finish, without saving, retiring, or
    /// acknowledging this draft. An empty count is reviewable but cannot commit.
    func review(in store: ShowBudgetStore) throws -> ShowRescanReview {
        guard mode == .replace, Self.draftDirectory(store: store, location: location) == directory else {
            throw ShowInventoryRescanFailure.draftUnavailable
        }
        guard !store.isSaving else { throw ShowBudgetStoreFailure.saving }
        try verifyCurrentDraft()
        guard !isReadingTags else { throw ShowInventoryRescanFailure.readingTags }
        store.reload()
        guard store.isLoaded else { throw ShowBudgetStoreFailure.notLoaded }
        guard !Self.isFinished(document, in: store), try isCurrent(in: store) else {
            throw ShowInventoryRescanFailure.stockChanged
        }
        let scannedRows = try rows()
        let plan = try store.rescanPlan(for: scannedRows, in: location).plan
        var review = ShowRescanReview(id: id, location: location, scannedRows: scannedRows, plan: plan)
        if let check = tagCheck() {
            review.stickers = scannedRows.map { .init(row: $0, check: check) }
        }
        if let decisions = document.decisions {
            for row in review.missingRows {
                guard let saved = decisions[row.id], saved.missing == row.quantity else { continue }
                review.decisions[row.id] = saved.value
            }
            // A newly counted copy may have filled a shortage. Do not apply
            // a previous answer to a different number of missing copies.
            if review.decisions.count != decisions.count { try saveDecisions(review) }
        }
        return review
    }

    func saveDecisions(_ review: ShowRescanReview) throws {
        try verifyCurrentDraft()
        guard mode == .replace, review.id == id, review.location == location, try rows() == review.scannedRows else {
            throw ShowInventoryRescanFailure.stockChanged
        }
        var decisions: [UUID: SavedDecision] = [:]
        for row in review.missingRows {
            guard let value = review.decisions[row.id] else { continue }
            guard value.isValid(forMissing: row.quantity), value != ShowCountDecision() else {
                throw ShowInventoryRescanFailure.draftSaveFailed
            }
            decisions[row.id] = SavedDecision(missing: row.quantity, value: value)
        }
        guard decisions.count == review.decisions.count else { throw ShowInventoryRescanFailure.draftSaveFailed }
        var updated = document
        updated.decisions = decisions.isEmpty ? nil : decisions
        do { try Self.save(updated, in: directory) }
        catch { throw ShowInventoryRescanFailure.draftSaveFailed }
        document = updated
    }

    func finish(in store: ShowBudgetStore, approvals: TagApprovalStore? = nil,
                reviewed: ShowRescanReview? = nil, action: Mode? = nil) throws {
        guard Self.draftDirectory(store: store, location: location) == directory else { throw ShowInventoryRescanFailure.draftUnavailable }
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
        switch action ?? mode {
        case .replace:
            guard mode == .replace else { throw ShowInventoryRescanFailure.draftUnavailable }
            guard (reviewed?.decisions ?? [:]) == (document.decisions?.mapValues(\.value) ?? [:]) else {
                throw ShowInventoryRescanFailure.stockChanged
            }
            try store.replaceWithOwnedCount(stagedRows, expectedInventory: store.inventory(in: location),
                expectedRescanID: document.baseline?.rescanID, tagCheck: tagCheck, operationID: id,
                sourceListID: batch.list.id, sourceListName: batch.list.name, sourceGame: batch.session.game,
                location: location, reviewed: reviewed)
        case .add:
            if mode == .replace {
                // Every row in this scan represents an additional physical copy,
                // even if it matched an existing lot in the replacement preview.
                guard let reviewed, reviewed.id == id, reviewed.location == location,
                      reviewed.scannedRows == stagedRows else { throw ShowInventoryRescanFailure.stockChanged }
            } else if reviewed != nil {
                throw ShowInventoryRescanFailure.draftUnavailable
            }
            try store.addOwnedInventory(listID: batch.list.id, listName: batch.list.name,
                rows: stagedRows, source: .showScan, tagCheck: tagCheck, operationID: id, location: location)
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

    func isTagUnchecked(for rowID: UUID) -> Bool {
        document.uncheckedRowIDs?.contains(rowID) == true
    }

    /// A binder pocket has no independent sticker photo. Keep it out of
    /// automatic repricing without changing the user's single-card preference.
    func skipBinderPageTag(for rowID: UUID) throws {
        guard checkPriceTags, !retired, !paused, tagReadings[rowID] == nil,
              pendingTagReads[rowID] == nil, batch.list.cards.contains(where: { $0.id == rowID }) else { return }
        document.version = Document.currentVersion
        document.uncheckedRowIDs = (document.uncheckedRowIDs ?? []).union([rowID])
        needsReadingSave = true
        try persistPendingChanges()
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

    func tagCheck(approvals: TagApprovalStore? = nil) -> ShowRescanTagCheck? {
        let approvals = approvals ?? .shared
        let readings = readingsForCurrentRows()
        guard checkPriceTags || !readings.isEmpty else { return nil }
        let tags = approvals.isLoaded ? Dictionary(uniqueKeysWithValues: approvals.records.map { ($0.id, $0.approvedTag) }) : [:]
        let pockets = batch.list.cards.compactMap { $0.binderPosition == nil ? nil : $0.id }
        return ShowRescanTagCheck(readings: readings, approvedTags: tags, reviewUnobservedRows: checkPriceTags,
            uncheckedRowIDs: (document.uncheckedRowIDs ?? []).union(pockets))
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
                quantity: $0.quantity, inventoryLocation: $0.inventoryLocation, binderPosition: $0.binderPosition)
        }
    }

    private static func isFinished(_ document: Document, in store: ShowBudgetStore) -> Bool {
        isFinished(id: document.id, mode: document.mode, listID: document.listID,
                   continuationOf: document.continuationOf, in: store)
    }

    private static func isFinished(id: UUID, mode: Mode, listID: UUID, continuationOf: UUID?, in store: ShowBudgetStore) -> Bool {
        // A count may have been added before a crash prevented draft cleanup.
        if store.hasOwnedInventoryOperation(id) { return true }
        switch mode {
        case .replace: return store.hasInventoryRescan(id)
        case .add:
            // Initial drafts from older builds used the list ID to identify
            // their first transfer. A continuation already has that receipt.
            return continuationOf == nil && store.hasOwnedInventory(forListID: listID)
        }
    }

    private func verifyCurrentDraft() throws {
        guard !retired, !paused, Self.leases[directory]?.draft === self,
              try Self.load(in: directory, location: location).id == id else { throw ShowInventoryRescanFailure.draftUnavailable }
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
    private static func homeIndexURL(in directory: URL) -> URL { directory.appendingPathComponent("home.json") }
    private static func manifestDate(in directory: URL) -> Date? {
        try? documentURL(in: directory).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    private static func draftDirectory(store: ShowBudgetStore, location: ShowInventoryLocation) -> URL {
        if location == .legacyDefault { return store.rescanDraftDirectory }
        let suffix = location.rawValue.replacingOccurrences(of: ":", with: "-")
        return store.rescanDraftDirectory.appendingPathExtension(suffix)
    }

    private static func openStaging(in directory: URL, document: Document,
                                    forInspection: Bool = false) throws -> (ModelContainer, ScanBatchDraft) {
        let url = scanURL(in: directory)
        guard FileManager.default.fileExists(atPath: url.path) else { throw ShowInventoryRescanFailure.draftUnavailable }
        // SwiftData needs a writable SQLite connection to migrate paused drafts.
        let container = try AppPersistence.open(url: url)
        let context = container.mainContext
        if forInspection { context.autosaveEnabled = false }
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

    private static func load(in directory: URL, location: ShowInventoryLocation) throws -> Document {
        let url = documentURL(in: directory)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber, size.int64Value <= Int64(ShowBudgetStore.maximumBytes) else {
            throw ShowInventoryRescanFailure.draftUnavailable
        }
        let bytes = try Data(contentsOf: url)
        guard bytes.count <= ShowBudgetStore.maximumBytes else { throw ShowInventoryRescanFailure.draftUnavailable }
        let document = try JSONDecoder().decode(Document.self, from: bytes)
        guard document.effectiveLocation == location,
              (1...Document.currentVersion).contains(document.version),
              document.reads.count <= ShowBudgetBook.maximumInventoryItems,
              document.decisions.map({ choices in
                  document.mode == .replace && choices.count <= ShowBudgetBook.maximumInventoryItems &&
                      choices.values.allSatisfy { $0.value.isValid(forMissing: $0.missing) && $0.value != ShowCountDecision() }
              }) ?? true,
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

struct ShowRescanReview: Identifiable, Equatable, Sendable {
    struct Row: Identifiable, Equatable, Sendable {
        let id: UUID
        let card: CardCandidate
        let quantity: Int

        var gameID: String { ShowRescanMatching.Variant(card.identity, purpose: .workingInventory).game }
    }

    struct Game: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let quantity: Int
    }

    let id: UUID
    let location: ShowInventoryLocation
    let scannedRows: [ShowIncomingCard]
    let kept: Int
    let missing: Int
    let added: Int
    var expected: Int { kept + missing }
    var scanned: Int { kept + added }
    var totalAfterAdding: Int { expected + scanned }
    let missingRows: [Row]
    let addedRows: [Row]
    let missingGames: [Game]
    let differences: [Difference]
    var decisions: [UUID: ShowCountDecision] = [:]
    var stickers: [Sticker] = []

    init(id: UUID, location: ShowInventoryLocation, scannedRows: [ShowIncomingCard], plan: ShowRescanMatching.Plan) {
        self.id = id
        self.location = location
        self.scannedRows = scannedRows
        differences = Difference.compare(plan, rows: scannedRows, location: location)
        kept = plan.retained.reduce(0) { $0 + $1.quantity }
        missingRows = plan.retained.compactMap { entry in
            let removed = entry.lot.quantity(in: location) - entry.quantity
            guard removed > 0 else { return nil }
            return Row(id: entry.lot.id, card: entry.lot.recountCard, quantity: removed)
        }
        addedRows = plan.additions.map { Row(id: $0.id, card: $0.card, quantity: $0.quantity) }
        missing = missingRows.reduce(0) { $0 + $1.quantity }
        added = addedRows.reduce(0) { $0 + $1.quantity }

        // A game with only new cards is still represented in the physical count.
        var counted = Set(addedRows.map(\.gameID))
        for entry in plan.retained where entry.quantity > 0 {
            counted.insert(ShowRescanMatching.Variant(entry.lot.card.identity, purpose: .workingInventory).game)
        }
        missingGames = Dictionary(grouping: missingRows, by: \.gameID).compactMap { key, rows -> Game? in
            guard !counted.contains(key), let game = rows.first?.card.identity.game else { return nil }
            let name = TCGGameRegistry.categoryID(for: game).flatMap(TCGGameRegistry.name(for:)) ?? game
            return Game(id: key, name: name, quantity: rows.reduce(0) { $0 + $1.quantity })
        }.sorted { $0.name < $1.name }
    }

    func csv() -> String {
        let title = location.title
        var lines = ["Location,Change,Quantity,Game,Card,Set,Number,Printing,Condition,Language,SKU,Product ID"]
        func append(_ change: String, _ quantity: Int, _ card: CardCandidate) {
            guard quantity > 0 else { return }
            let identity = card.identity
            let fields = [title, change, String(quantity), identity.game, card.name, card.set, card.number,
                          identity.printing, identity.condition, identity.language,
                          ShowInventoryCSVExport.storedSKU(for: card) ?? "", identity.productID]
            lines.append(fields.map(Self.safeCSV).joined(separator: ","))
        }
        for row in missingRows {
            let answer = decisions[row.id] ?? ShowCountDecision()
            append("Missing", row.quantity - answer.resolved, row.card)
            append("Still owned", answer.stillOwned, row.card)
            append("Sold", answer.sold, row.card)
            append("Misplaced", answer.misplaced, row.card)
        }
        for row in addedRows { append("Added", row.quantity, row.card) }
        for change in differences { append("Matched", min(change.before, change.counted), change.card) }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    static func safeCSV(_ value: String) -> String {
        let first = value.unicodeScalars.first {
            !CharacterSet.whitespacesAndNewlines.contains($0) && $0.properties.generalCategory != .format
        }
        let prefixes = Set("=+-@＝＋－＠".unicodeScalars)
        return CSVExportService.escape(first.map(prefixes.contains) == true ? "'" + value : value)
    }
}

struct ShowInventoryPendingScanPreview {
    let draftID: UUID
    let sourceID: UUID
    let name: String
    let mode: ShowInventoryScanDraft.Mode
    let location: ShowInventoryLocation
    let isContinuation: Bool
    let rows: [ShowIncomingCard]
    let printedTags: [UUID: StickerPrice]
    let newQuantity: Int
    let totalQuantity: Int
    let stockChanged: Bool

    /// A recovery file always follows physical scan order. It contains only
    /// staged copies, never old source rows or inferred stock changes.
    func csv() -> String {
        var lines = ["Location,Scan Order,Quantity,Game,Card,Set,Number,Printing,Condition,Language,SKU,Product ID,Binder Page,Pocket,Market Price,First Copy Tag"]
        var pages: [UUID: Int] = [:]
        for (offset, row) in rows.enumerated() {
            let card = row.card, identity = card.identity
            var page = "", pocket = ""
            if let position = row.binderPosition {
                let number = pages[position.pageID] ?? (pages.count + 1)
                pages[position.pageID] = number
                page = String(number)
                pocket = String(position.slot)
            }
            let fields = [location.title, String(offset + 1), String(row.quantity), identity.game,
                          card.name, card.set, card.number, identity.printing, identity.condition,
                          identity.language, ShowInventoryCSVExport.storedSKU(for: card) ?? "", identity.productID,
                          page, pocket, CSVExportService.number(card.marketPrice), printedTags[row.id]?.displayText ?? ""]
            lines.append(fields.map(ShowRescanReview.safeCSV).joined(separator: ","))
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }
}

extension ShowInventoryScanDraft {
    /// Reading Source does not acquire the scanner lease or acknowledge a completed draft.
    static func savedPreview(store: ShowBudgetStore, location: ShowInventoryLocation = .legacyDefault) throws -> ShowInventoryPendingScanPreview? {
        let directory = draftDirectory(store: store, location: location)
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        guard leases[directory]?.draft == nil else { throw ShowInventoryRescanFailure.draftInUse }
        guard store.isLoaded else { throw ShowBudgetStoreFailure.notLoaded }
        do {
            let document = try load(in: directory, location: location)
            guard !isFinished(document, in: store) else { return nil }
            let (container, batch) = try openStaging(in: directory, document: document, forInspection: true)
            return try withExtendedLifetime(container) {
                let rows = try incomingRows(in: batch.list)
                guard !rows.isEmpty else { return nil }
                let sourceID = document.continuationOf ?? document.listID
                var previousQuantity = 0
                if document.continuationOf != nil {
                    guard let source = store.scanSources.first(where: { $0.id == sourceID && $0.location == location }) else {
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
                    name: batch.list.name, mode: document.mode, location: location,
                    isContinuation: document.continuationOf != nil,
                    rows: rows, printedTags: tags, newQuantity: newQuantity, totalQuantity: previousQuantity + newQuantity,
                    stockChanged: try !isCurrent(document, in: store))
            }
        } catch {
            throw ShowInventoryRescanFailure.draftUnavailable
        }
    }
}
