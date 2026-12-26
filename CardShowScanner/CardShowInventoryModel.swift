import Foundation
import Observation
import SwiftData

private struct InventoryRefreshBaseline: Sendable {
    let listID: UUID?
    let sourceData: Data?
    let workingRevision: ShowInventorySyncRevision
}

struct CardShowInventoryRefreshPreview: Identifiable, Sendable {
    let id: UUID
    let mode: ShowInventoryImportMode
    let beforeQuantity: Int
    let websiteQuantity: Int
    fileprivate let summary: ShowInventoryReconciliationSummary
    fileprivate let snapshot: CardShowInventorySnapshot
    fileprivate let baseline: InventoryRefreshBaseline

    var location: CardShowInventoryLocation { snapshot.location }
    var websiteRowCount: Int { snapshot.rows.count }
    var afterQuantity: Int { summary.totalQuantity }
    var addedQuantity: Int { summary.addedQuantity }
    var removedQuantity: Int { summary.removedQuantity }

    fileprivate var diagnosticFields: [String: String] {
        ["import_mode": mode.rawValue, "before_quantity": String(beforeQuantity), "after_quantity": String(afterQuantity),
         "added_quantity": String(addedQuantity), "removed_quantity": String(removedQuantity)]
    }

    /// The immutable SwiftData-free calculation may run off the UI thread for a large location.
    fileprivate static func prepare(snapshot: CardShowInventorySnapshot, mode: ShowInventoryImportMode,
                                    scope: ShowInventoryLocation?, book: ShowBudgetBook,
                                    baseline: InventoryRefreshBaseline) async throws -> Self {
        try Task.checkCancellation()
        guard snapshot.fetchedAt.timeIntervalSince1970.isFinite, snapshot.rows.count <= ShowBudgetBook.maximumInventorySeeds else {
            throw CardShowInventoryFailure.invalidResponse
        }
        let seeds = snapshot.rows.map { ShowInventorySeed(sourceInventoryID: $0.inventoryID, card: $0.card, quantity: $0.quantity) }
        let summary = try book.previewInventoryReconciliation(seeds, sourceLocationID: snapshot.location.id, mode: mode, scope: scope)
        try Task.checkCancellation()
        return .init(id: UUID(), mode: mode,
            beforeQuantity: try ShowInventoryReconciliationMath.totalQuantity(book.inventory, in: scope),
            websiteQuantity: seeds.reduce(0) { $0 + $1.quantity }, summary: summary, snapshot: snapshot, baseline: baseline)
    }
}

/// The importer never clears a saved list while a download is in progress.
/// Only one complete, current foreground response can reach persistence.
@MainActor @Observable final class CardShowInventoryModel {
    private(set) var isRefreshing = false
    private(set) var preview: CardShowInventoryRefreshPreview?
    private(set) var message: String?
    private(set) var needsSignIn = false
    private(set) var lastImportedListID: UUID?
    private(set) var workingSyncFailed = false
    private(set) var requiresFreshInventoryRefresh = false
    let workingStore: ShowBudgetStore
    let websiteLocations: ShowWebsiteLocations
    private let websiteLocation: ShowInventoryLocation?
    private let provider: any CardShowInventoryProviding
    private let applySnapshot: @MainActor (CardShowInventorySnapshot, ModelContext, ShowInventoryImportMode) throws -> CardList
    private let synchronizeWorkingInventory: @MainActor (CardList, ModelContext, ShowBudgetStore) throws -> ShowInventoryReconciliationSummary
    private var active = false
    private var lookup: Task<Void, Never>?
    private var requestID = UUID()

    init(provider: (any CardShowInventoryProviding)? = nil,
         workingStore: ShowBudgetStore? = nil,
         inventoryLocation: ShowInventoryLocation? = nil,
         websiteLocations: ShowWebsiteLocations? = nil,
         applySnapshot: (@MainActor (CardShowInventorySnapshot, ModelContext) throws -> CardList)? = nil,
         synchronizeWorkingInventory: @escaping @MainActor (CardList, ModelContext, ShowBudgetStore) throws -> ShowInventoryReconciliationSummary = {
        let workingStore = workingStore ?? .shared
             try ShowInventoryBridge.synchronizeImportedList($0, context: $1, store: $2)
         }) {
        self.websiteLocations = websiteLocations ?? .shared
        self.websiteLocation = inventoryLocation
        self.provider = provider ?? CardShowInventoryWebsiteClient()
        self.applySnapshot = { snapshot, context, mode in
            if let applySnapshot { return try applySnapshot(snapshot, context) }
            return try CardShowInventoryService.apply(snapshot, context: context,
                workingRevision: ShowInventorySyncRevision(store: workingStore, websiteLocation: inventoryLocation), workingImportMode: mode,
                websiteLocation: inventoryLocation)
        }
        self.workingStore = workingStore; self.synchronizeWorkingInventory = synchronizeWorkingInventory
    }

    var destination: CardShowInventoryLocation? { websiteLocation.flatMap { websiteLocations.destination(for: $0) } }

    /// Making the page active opens only the saved copy. Refresh stays explicit.
    func setActive(_ active: Bool) {
        self.active = active
        if !active { cancel() }
    }

    /// Downloads only. An explicit applyPreview is required to update either store.
    func refresh(context: ModelContext, mode: ShowInventoryImportMode = .merge) {
        guard active, !isRefreshing else { return }
        discardPreview()
        let expectedLocationID: Int?, baseline: InventoryRefreshBaseline
        let websiteLocation = self.websiteLocation
        do {
            guard !context.hasChanges else { throw CardShowInventoryFailure.persistenceFailed }
            try reloadWorkingStore()
            let mirrors = try CardShowInventoryService.importedLists(context: context)
            if let websiteLocation {
                guard destination != nil else {
                    message = "Choose a website location in Settings before importing."
                    return
                }
                if let selected = destination, let bound = workingStore.book.boundInventoryLocation(forWebsiteID: selected.id),
                   bound != websiteLocation { throw CardShowInventoryFailure.locationChanged }
            }
            let saved = mirrors.first { $0.cardShowInventory?.websiteLocation == websiteLocation }
            let boundIDs = [saved?.cardShowInventory?.locationID, workingLocationID, destination?.id].compactMap { $0 }
            guard Set(boundIDs).count <= 1 else { throw CardShowInventoryFailure.locationChanged }
            expectedLocationID = boundIDs.first
            // Finish a previous interrupted handoff before replacing its durable marker.
            if let saved, saved.cardShowInventory?.pendingWorkingSync == true, !pendingSnapshotIsStale(saved) {
                if let pendingMode = saved.cardShowInventory?.effectiveImportMode, pendingMode != mode {
                    workingSyncFailed = true; needsSignIn = false; requiresFreshInventoryRefresh = false
                    message = "A \(pendingMode.title) inventory update is pending. Finish it with Retry Inventory Update before starting \(mode.title)."
                    return
                }
                workingSyncFailed = true; needsSignIn = false; requiresFreshInventoryRefresh = false
                message = "Finish the pending update with Retry Inventory Update before downloading a new preview."
                return
            }
            baseline = .init(listID: saved?.id, sourceData: saved?.inventorySourceData,
                workingRevision: ShowInventorySyncRevision(store: workingStore, websiteLocation: websiteLocation))
        } catch { showFailure(error); return }
        isRefreshing = true; message = nil; needsSignIn = false; workingSyncFailed = false
        requiresFreshInventoryRefresh = false; lastImportedListID = nil
        let id = UUID(); requestID = id
        DiagnosticLog.shared.record("inventory_import.started", ["phase": expectedLocationID == nil ? "import" : "refresh"])
        lookup = Task { [weak self, provider] in
            do {
                let snapshot: CardShowInventorySnapshot
                if websiteLocation != nil {
                    guard let expectedLocationID else { throw CardShowInventoryFailure.locationChanged }
                    snapshot = try await provider.fetch(locationID: expectedLocationID)
                } else {
                    snapshot = try await provider.fetch(expectedLocationID: expectedLocationID)
                }
                try Task.checkCancellation()
                guard let self, self.active, self.requestID == id else { return }
                guard expectedLocationID.map({ $0 == snapshot.location.id }) ?? true,
                      CardShowInventoryDecoder.isValidLocationName(snapshot.location.name) else {
                    throw CardShowInventoryFailure.locationChanged
                }
                let prepared = try await CardShowInventoryRefreshPreview.prepare(snapshot: snapshot, mode: mode,
                    scope: websiteLocation, book: self.workingStore.book, baseline: baseline)
                try Task.checkCancellation()
                guard self.active, self.requestID == id else { return }
                guard try self.isCurrent(baseline, snapshot: snapshot, context: context) else {
                    self.isRefreshing = false; self.lookup = nil
                    return
                }
                self.preview = prepared
                DiagnosticLog.shared.record("inventory_import.previewed", prepared.diagnosticFields)
                self.isRefreshing = false
                self.lookup = nil
            } catch {
                guard let self, !Task.isCancelled, self.active, self.requestID == id else { return }
                self.isRefreshing = false; self.lookup = nil
                if !(error is CancellationError) { self.showFailure(error) }
            }
        }
    }

    func discardPreview() { preview = nil }

    func applyPreview(id: UUID, context: ModelContext) {
        guard active, !isRefreshing, let preview, preview.id == id else { return }
        discardPreview()
        do {
            // A second window can write the same SwiftData mirror while this sheet is open.
            // Its durable token can be newer than an object already registered in this context.
            let readContext = ModelContext(context.container)
            let durableMirrorMatches = try withExtendedLifetime(readContext) {
                try mirrorMatches(CardShowInventoryService.importedList(context: readContext, websiteLocation: websiteLocation),
                                  baseline: preview.baseline)
            }
            guard durableMirrorMatches,
                  try isCurrent(preview.baseline, snapshot: preview.snapshot, context: context) else { return }
            DiagnosticLog.shared.record("inventory_import.confirmed", preview.diagnosticFields)
            commit(preview.snapshot, mode: preview.mode, context: context)
        } catch { showFailure(error) }
    }

    /// Recheck the durable mirror, ledger and selected destination without yielding between validation and apply.
    private func isCurrent(_ baseline: InventoryRefreshBaseline, snapshot: CardShowInventorySnapshot,
                           context: ModelContext) throws -> Bool {
        guard !context.hasChanges else { throw CardShowInventoryFailure.persistenceFailed }
        let current = try CardShowInventoryService.importedList(context: context, websiteLocation: websiteLocation)
        guard mirrorMatches(current, baseline: baseline) else { return false }
        try reloadWorkingStore()
        guard ShowInventorySyncRevision(store: workingStore, websiteLocation: websiteLocation) == baseline.workingRevision else {
            message = "Working inventory changed. Preview the import again to review the latest quantities."
            DiagnosticLog.shared.record("inventory_import.discarded", ["reason": "working_inventory_changed"])
            return false
        }
        if let websiteLocation {
            guard destination?.id == snapshot.location.id,
                  workingStore.book.boundInventoryLocation(forWebsiteID: snapshot.location.id).map({ $0 == websiteLocation }) ?? true
            else { throw CardShowInventoryFailure.locationChanged }
        }
        return true
    }

    private func mirrorMatches(_ mirror: CardList?, baseline: InventoryRefreshBaseline) -> Bool {
        guard mirror?.id == baseline.listID, mirror?.inventorySourceData == baseline.sourceData else {
            message = "Saved inventory changed. Preview the import again to review the latest quantities."
            DiagnosticLog.shared.record("inventory_import.discarded", ["reason": "saved_inventory_changed"])
            return false
        }
        return true
    }

    private func commit(_ snapshot: CardShowInventorySnapshot, mode: ShowInventoryImportMode, context: ModelContext) {
        var sourceSaved = false
        do {
            DiagnosticLog.shared.record("inventory_import.working_before", ["records": String(workingInventory.count), "quantity": String(workingQuantity)])
            DiagnosticLog.shared.record("inventory_import.apply_started", ["phase": "persistence", "records": String(snapshot.rows.count)])
            let list = try applySnapshot(snapshot, context, mode)
            sourceSaved = true
            if let active = snapshot.activeLocations { websiteLocations.updateNames(from: active) }
            if let websiteLocation { websiteLocations.rememberName(snapshot.location, for: websiteLocation) }
            _ = try synchronizeWorkingInventory(list, context, workingStore)
            lastImportedListID = list.id
            message = "Updated inventory: \(snapshot.rows.count) rows, \(list.quantity) physical cards."
            DiagnosticLog.shared.record("inventory_import.working_after", ["records": String(workingInventory.count), "quantity": String(workingQuantity)])
            DiagnosticLog.shared.record("inventory_import.finished", ["records": String(snapshot.rows.count), "quantity": String(list.quantity)])
        } catch {
            if sourceSaved {
                showWorkingSyncFailure(error, list: try? CardShowInventoryService.importedList(context: context, websiteLocation: websiteLocation))
            } else { showFailure(error) }
        }
    }

    /// Complete a saved download without another website request. The financial
    /// marker makes retries safe even if its write succeeded before an error.
    func retryWorkingInventory(context: ModelContext) {
        guard active, !isRefreshing else { return }
        var pendingList: CardList?
        do {
            guard let list = try CardShowInventoryService.importedList(context: context, websiteLocation: websiteLocation),
                  list.cardShowInventory?.pendingWorkingSync == true else { return }
            if let websiteLocation {
                guard websiteLocations.destination(for: websiteLocation)?.id == list.cardShowInventory?.locationID else {
                    message = "Choose this website location in Settings before finishing its inventory update."
                    return
                }
            }
            pendingList = list
            let result = try synchronizeWorkingInventory(list, context, workingStore)
            workingSyncFailed = false; requiresFreshInventoryRefresh = false
            needsSignIn = false; lastImportedListID = list.id
            message = "Inventory update finished. \(result.totalQuantity) physical cards available."
            DiagnosticLog.shared.record("inventory_import.working_retry_finished", ["records": String(workingInventory.count), "quantity": String(workingQuantity)])
        } catch { showWorkingSyncFailure(error, list: pendingList) }
    }

    private var workingLocationID: Int? {
        if let websiteLocation { return workingStore.inventorySourceLocationID(in: websiteLocation) }
        return workingStore.inventorySourceLocationID
    }

    private var workingInventory: [ShowInventoryItem] {
        if let websiteLocation { return workingStore.inventory(in: websiteLocation) }
        return workingStore.inventory.filter { $0.quantity > 0 }
    }
    private var workingQuantity: Int { workingInventory.reduce(0) { $0 + $1.quantity } }

    private func reloadWorkingStore() throws {
        guard !workingStore.isSaving else { throw ShowBudgetStoreFailure.saving }
        workingStore.reload()
        guard workingStore.isLoaded else { throw ShowBudgetStoreFailure.notLoaded }
    }

    private func pendingSnapshotIsStale(_ list: CardList) -> Bool {
        guard workingStore.isLoaded, let link = list.cardShowInventory,
              let marker = link.inventorySnapshotID, let revision = link.workingRevision,
              !workingStore.inventoryReconciliations.contains(where: { $0.scope == link.websiteLocation && $0.snapshotID == marker }) else { return false }
        return revision != ShowInventorySyncRevision(store: workingStore, websiteLocation: websiteLocation)
    }

    private func showWorkingSyncFailure(_ error: Error, list: CardList? = nil) {
        workingSyncFailed = true; needsSignIn = false; lastImportedListID = nil
        requiresFreshInventoryRefresh = list.map(pendingSnapshotIsStale) ?? false
        message = requiresFreshInventoryRefresh
            ? "Working inventory changed after this download. Tap Preview Import to review a new website copy."
            : "Website inventory was downloaded, but finishing the local inventory update failed. Tap Retry Inventory Update."
        DiagnosticLog.shared.record("inventory_import.working_sync_failed", ServiceDiagnosticFields.failure(error).merging(["phase": "working_inventory"]) { _, value in value })
    }

    func cancel() {
        requestID = UUID(); lookup?.cancel(); lookup = nil
        provider.cancel(); isRefreshing = false; discardPreview()
    }

    private func showFailure(_ error: Error) {
        let failure = error as? CardShowInventoryFailure
        if case .signInRequired? = failure { needsSignIn = true } else { needsSignIn = false }
        if let failure, let destination {
            message = failure.message(forDestination: destination)
        } else if failure == .locationChanged, websiteLocation != nil {
            message = "Website location selection changed during this import. Choose the desired location in Settings."
        } else { message = failure?.errorDescription ?? CardShowInventoryFailure.persistenceFailed.errorDescription }
        var fields = ServiceDiagnosticFields.failure(error)
        fields["phase"] = needsSignIn ? "sign_in" : "import"
        DiagnosticLog.shared.record("inventory_import.failed", fields)
    }
}
