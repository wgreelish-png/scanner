import Foundation
import Observation
import SwiftData

/// The importer never clears a saved list while a download is in progress.
/// Only one complete, current foreground response can reach persistence.
@MainActor @Observable final class CardShowInventoryModel {
    private(set) var isRefreshing = false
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
         workingStore: ShowBudgetStore = .shared,
         inventoryLocation: ShowInventoryLocation? = nil,
         websiteLocations: ShowWebsiteLocations = .shared,
         applySnapshot: (@MainActor (CardShowInventorySnapshot, ModelContext) throws -> CardList)? = nil,
         synchronizeWorkingInventory: @escaping @MainActor (CardList, ModelContext, ShowBudgetStore) throws -> ShowInventoryReconciliationSummary = {
             try ShowInventoryBridge.synchronizeImportedList($0, context: $1, store: $2)
         }) {
        self.websiteLocations = websiteLocations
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

    func refresh(context: ModelContext, mode: ShowInventoryImportMode = .merge) {
        guard active, !isRefreshing else { return }
        let expectedLocationID: Int?, importedListID: UUID?, sourceData: Data?
        let websiteLocation = self.websiteLocation
        let workingVersion: ShowInventorySyncRevision
        do {
            guard !context.hasChanges else { throw CardShowInventoryFailure.persistenceFailed }
            try reloadWorkingStore()
            let mirrors = try CardShowInventoryService.importedLists(context: context)
            if let websiteLocation {
                websiteLocations.restoreBindings(store: workingStore, mirrors: mirrors)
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
                do { _ = try synchronizeWorkingInventory(saved, context, workingStore) }
                catch { showWorkingSyncFailure(error); return }
            }
            importedListID = saved?.id; sourceData = saved?.inventorySourceData
            workingVersion = ShowInventorySyncRevision(store: workingStore, websiteLocation: websiteLocation)
        } catch { showFailure(error); return }
        isRefreshing = true; message = nil; needsSignIn = false; workingSyncFailed = false
        requiresFreshInventoryRefresh = false; lastImportedListID = nil
        let id = UUID(); requestID = id
        DiagnosticLog.shared.record("inventory_import.started", ["phase": expectedLocationID == nil ? "import" : "refresh"])
        lookup = Task { [weak self, provider] in
            var sourceSaved = false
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
                // Another page may have deleted, replaced or refreshed this copy
                // while the website request was suspended. A late response must
                // never recreate it or overwrite that newer committed snapshot.
                let current = try CardShowInventoryService.importedList(context: context, websiteLocation: websiteLocation)
                guard current?.id == importedListID, current?.inventorySourceData == sourceData else {
                    self.isRefreshing = false; self.lookup = nil; self.needsSignIn = false
                    self.message = "Saved inventory changed during this download. Its current copy is kept; tap Refresh again."
                    DiagnosticLog.shared.record("inventory_import.discarded", ["reason": "saved_inventory_changed"])
                    return
                }
                try self.reloadWorkingStore()
                guard ShowInventorySyncRevision(store: self.workingStore, websiteLocation: websiteLocation) == workingVersion else {
                    self.isRefreshing = false; self.lookup = nil
                    self.message = "Working inventory changed during this download. Your changes are kept; tap Refresh again."
                    DiagnosticLog.shared.record("inventory_import.discarded", ["reason": "working_inventory_changed"])
                    return
                }
                guard expectedLocationID.map({ $0 == snapshot.location.id }) ?? true,
                      CardShowInventoryDecoder.isValidLocationName(snapshot.location.name) else {
                    throw CardShowInventoryFailure.locationChanged
                }
                if let websiteLocation {
                    guard self.destination?.id == snapshot.location.id,
                          self.workingStore.book.boundInventoryLocation(forWebsiteID: snapshot.location.id).map({ $0 == websiteLocation }) ?? true
                    else { throw CardShowInventoryFailure.locationChanged }
                }
                DiagnosticLog.shared.record("inventory_import.working_before", ["records": String(self.workingInventory.count), "quantity": String(self.workingQuantity)])
                DiagnosticLog.shared.record("inventory_import.apply_started", ["phase": "persistence", "records": String(snapshot.rows.count)])
                let list = try self.applySnapshot(snapshot, context, mode)
                sourceSaved = true
                if let active = snapshot.activeLocations { self.websiteLocations.updateNames(from: active) }
                if let websiteLocation { self.websiteLocations.rememberName(snapshot.location, for: websiteLocation) }
                _ = try self.synchronizeWorkingInventory(list, context, self.workingStore)
                self.lastImportedListID = list.id
                self.isRefreshing = false; self.lookup = nil
                self.message = "Updated inventory: \(snapshot.rows.count) rows, \(list.quantity) physical cards."
                DiagnosticLog.shared.record("inventory_import.working_after", ["records": String(self.workingInventory.count), "quantity": String(self.workingQuantity)])
                DiagnosticLog.shared.record("inventory_import.finished", ["records": String(snapshot.rows.count), "quantity": String(list.quantity)])
            } catch {
                guard let self, !Task.isCancelled, self.active, self.requestID == id else { return }
                self.isRefreshing = false; self.lookup = nil
                if error is CancellationError { return }
                if sourceSaved {
                    self.showWorkingSyncFailure(error, list: try? CardShowInventoryService.importedList(context: context, websiteLocation: websiteLocation))
                } else { self.showFailure(error) }
            }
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
            ? "Working inventory changed after this download. Your changes are kept; tap Refresh Inventory for a new website copy."
            : "Website inventory was downloaded, but finishing the local inventory update failed. Tap Retry Inventory Update."
        DiagnosticLog.shared.record("inventory_import.working_sync_failed", ServiceDiagnosticFields.failure(error).merging(["phase": "working_inventory"]) { _, value in value })
    }

    func cancel() {
        requestID = UUID(); lookup?.cancel(); lookup = nil
        provider.cancel(); isRefreshing = false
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
