import Foundation
import SwiftData

/// The working stock state when a source download was authorized. A pending
/// handoff cannot overwrite local movements recorded after that download.
struct ShowInventorySyncRevision: Codable, Equatable, Sendable {
    let mutations: Int
    let lots: Int
    private let scopedReconciliations: Int?
    let locationID: Int?

    init(mutations: Int, lots: Int, locationID: Int? = nil) {
        self.mutations = mutations; self.lots = lots; self.locationID = locationID
        scopedReconciliations = nil
    }

    @MainActor init(store: ShowBudgetStore, websiteLocation: ShowInventoryLocation? = nil) {
        if let location = websiteLocation {
            mutations = store.book.costMutations.lazy.filter { mutation in
                (mutation.kind.resetsInventory && mutation.location == location) || mutation.changes.contains {
                    $0.changesQuantity(in: location) || (mutation.kind == .adjustment &&
                        $0.after.quantity(in: location) > 0 && $0.before?.remainingCostCents != $0.after.remainingCostCents)
                }
            }.count
            lots = store.inventory.lazy.filter { $0.quantity(in: location) > 0 }.count
            locationID = store.inventorySourceLocationID(in: location)
            scopedReconciliations = store.inventoryReconciliations.lazy.filter { $0.scope == location }.count
            return
        }
        mutations = store.book.costMutations.count
        lots = store.inventory.count
        locationID = store.inventorySourceLocationID
        scopedReconciliations = nil
    }

    var isValid: Bool {
        let maximumMutations = ShowBudgetBook.maximumTransactions * 2 +
            ShowBudgetBook.maximumCostAdjustments + ShowBudgetBook.maximumInventoryReconciliations +
            ShowBudgetBook.maximumInventoryListAdditions + ShowBudgetBook.maximumInventoryMoves
        return (0...maximumMutations).contains(mutations) &&
            (0...ShowBudgetBook.maximumInventoryItems).contains(lots) &&
            (locationID.map { $0 > 0 } ?? true) &&
            (scopedReconciliations.map { (0...ShowBudgetBook.maximumInventoryReconciliations).contains($0) } ?? true)
    }
}

/// Source identity and freshness commit in the same store as the imported rows.
/// No sidecar UUID can outlive a failed save or recreate a deleted local list.
struct CardShowInventoryLink: Codable, Equatable, Sendable {
    let version: Int
    let locationID: Int
    let locationName: String
    let refreshedAt: Date
    let syncID: UUID?
    let pendingWorkingSync: Bool?
    let workingRevision: ShowInventorySyncRevision?
    let workingImportMode: ShowInventoryImportMode?
    let workingDestination: ShowInventoryLocation?
    let websiteLocation: ShowInventoryLocation?

    init(locationID: Int, locationName: String, refreshedAt: Date, version: Int = 1,
         syncID: UUID? = nil, pendingWorkingSync: Bool? = nil,
         workingRevision: ShowInventorySyncRevision? = nil, workingImportMode: ShowInventoryImportMode? = nil,
         workingDestination: ShowInventoryLocation? = nil, websiteLocation: ShowInventoryLocation? = nil) {
        self.version = version; self.locationID = locationID
        self.locationName = locationName; self.refreshedAt = refreshedAt
        self.syncID = syncID; self.pendingWorkingSync = pendingWorkingSync
        self.workingRevision = workingRevision
        self.workingImportMode = workingImportMode
        self.workingDestination = workingDestination
        self.websiteLocation = websiteLocation
    }

    /// This token survives acknowledgement unchanged, so a retry can identify
    /// a source snapshot already applied to the independent financial store.
    var inventorySnapshotID: Data? {
        guard (2...3).contains(version), let syncID else { return nil }
        return Data(syncID.uuidString.utf8)
    }

    /// Older pending downloads were authorized as website-authoritative replacements.
    var effectiveImportMode: ShowInventoryImportMode { workingImportMode ?? .replace }
    var effectiveWorkingDestination: ShowInventoryLocation { workingDestination ?? .legacyDefault }

    private enum CodingKeys: String, CodingKey {
        case version, locationID, locationName, refreshedAt, syncID, pendingWorkingSync, workingRevision, workingImportMode, workingDestination, websiteLocation
    }
    private var valid: Bool {
        guard locationID > 0, !locationName.isEmpty, locationName.count <= 200,
              refreshedAt.timeIntervalSince1970.isFinite else { return false }
        switch version {
        case 1:
            return syncID == nil && pendingWorkingSync == nil && workingRevision == nil &&
                workingImportMode == nil && workingDestination == nil && websiteLocation == nil
        case 2: return websiteLocation == nil && syncID != nil && pendingWorkingSync != nil && (workingRevision?.isValid ?? true)
        case 3:
            guard let websiteLocation, workingDestination == websiteLocation,
                  CardShowInventoryDecoder.isValidLocationName(locationName),
                  websiteLocation.websiteID.map({ $0 == locationID }) ?? true else { return false }
            return syncID != nil && pendingWorkingSync != nil && workingImportMode != nil && (workingRevision?.isValid ?? true)
        default: return false
        }
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        locationID = try values.decode(Int.self, forKey: .locationID)
        locationName = try values.decode(String.self, forKey: .locationName)
        refreshedAt = try values.decode(Date.self, forKey: .refreshedAt)
        syncID = try values.decodeIfPresent(UUID.self, forKey: .syncID)
        pendingWorkingSync = try values.decodeIfPresent(Bool.self, forKey: .pendingWorkingSync)
        workingRevision = try values.decodeIfPresent(ShowInventorySyncRevision.self, forKey: .workingRevision)
        workingImportMode = try values.decodeIfPresent(ShowInventoryImportMode.self, forKey: .workingImportMode)
        workingDestination = try values.decodeIfPresent(ShowInventoryLocation.self, forKey: .workingDestination)
        websiteLocation = try values.decodeIfPresent(ShowInventoryLocation.self, forKey: .websiteLocation)
        guard valid else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid inventory link."))
        }
    }
    func encode(to encoder: Encoder) throws {
        guard valid else {
            throw EncodingError.invalidValue(self, .init(codingPath: encoder.codingPath, debugDescription: "Invalid inventory link."))
        }
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version); try values.encode(locationID, forKey: .locationID)
        try values.encode(locationName, forKey: .locationName); try values.encode(refreshedAt, forKey: .refreshedAt)
        try values.encodeIfPresent(syncID, forKey: .syncID)
        try values.encodeIfPresent(pendingWorkingSync, forKey: .pendingWorkingSync)
        try values.encodeIfPresent(workingRevision, forKey: .workingRevision)
        try values.encodeIfPresent(workingImportMode, forKey: .workingImportMode)
        try values.encodeIfPresent(workingDestination, forKey: .workingDestination)
        try values.encodeIfPresent(websiteLocation, forKey: .websiteLocation)
    }
}

extension CardList {
    /// Even damaged metadata keeps source rows protected from local edits.
    var isCardShowInventory: Bool { inventorySourceData != nil }
    var cardShowInventory: CardShowInventoryLink? {
        guard let inventorySourceData, inventorySourceData.count <= 4096 else { return nil }
        return try? JSONDecoder().decode(CardShowInventoryLink.self, from: inventorySourceData)
    }
}

@MainActor enum CardShowInventoryService {
    static func importedList(context: ModelContext, websiteLocation: ShowInventoryLocation? = nil) throws -> CardList? {
        try importedLists(context: context).first { $0.cardShowInventory?.websiteLocation == websiteLocation }
    }

    static func importedLists(context: ModelContext) throws -> [CardList] {
        let linked = try context.fetch(FetchDescriptor<CardList>()).filter(\.isCardShowInventory)
        var scopes = Set<ShowInventoryLocation?>()
        var namedLocationIDs = Set<Int>()
        for list in linked {
            guard let link = list.cardShowInventory, scopes.insert(link.websiteLocation).inserted,
                  link.websiteLocation == nil || namedLocationIDs.insert(link.locationID).inserted else {
                DiagnosticLog.shared.record("inventory_import.save_blocked", ["phase": "persistence", "reason": "invalid_source_link"])
                throw CardShowInventoryFailure.invalidResponse
            }
        }
        return linked
    }

    /// Apply one fully fetched snapshot, preserving source quantities as given.
    /// Source order is retained on first import; new rows append thereafter.
    @discardableResult static func apply(_ snapshot: CardShowInventorySnapshot, context: ModelContext,
        workingRevision: ShowInventorySyncRevision? = nil,
        workingImportMode: ShowInventoryImportMode = .merge,
        workingDestination: ShowInventoryLocation? = nil,
        websiteLocation: ShowInventoryLocation? = nil,
        save: (@MainActor (ModelContext) throws -> Void)? = nil) throws -> CardList {
        guard snapshot.location.id > 0, snapshot.location.name.count <= 200,
              CardShowInventoryDecoder.isValidLocationName(snapshot.location.name),
              (websiteLocation?.websiteID).map({ $0 == snapshot.location.id }) ?? true,
              websiteLocation == nil || workingDestination == nil || websiteLocation == workingDestination, snapshot.fetchedAt.timeIntervalSince1970.isFinite,
              snapshot.rows.count <= 10_000 else { throw CardShowInventoryFailure.invalidResponse }
        var identifiers = Set<Int>()
        let encoder = JSONEncoder()
        let prepared = try snapshot.rows.map { row -> (row: CardShowInventoryRow, data: Data) in
            guard row.inventoryID > 0, identifiers.insert(row.inventoryID).inserted,
                  (0...1_000_000).contains(row.quantity), !row.card.name.isEmpty,
                  !row.card.identity.productID.isEmpty else { throw CardShowInventoryFailure.invalidResponse }
            return (row, try encoder.encode(row.card))
        }
        let mirrors = try importedLists(context: context)
        if let websiteLocation, mirrors.contains(where: { list in
            guard let other = list.cardShowInventory, let scope = other.websiteLocation else { return false }
            return scope != websiteLocation && other.locationID == snapshot.location.id
        }) { throw CardShowInventoryFailure.locationChanged }
        let existing = mirrors.first { $0.cardShowInventory?.websiteLocation == websiteLocation }
        if let existing, existing.cardShowInventory?.locationID != snapshot.location.id {
            throw CardShowInventoryFailure.locationChanged
        }
        // A rollback of a sync must never discard somebody else's unsaved draft.
        guard !context.hasChanges else {
            DiagnosticLog.shared.record("inventory_import.save_blocked", ["phase": "persistence", "reason": "unsaved_changes"])
            throw CardShowInventoryFailure.persistenceFailed
        }
        let list = existing ?? CardList(name: snapshot.location.name)
        let previous = State(list: list)
        var bySource: [Int: InventoryCard] = [:]
        for item in list.cards {
            guard let sourceID = item.sourceInventoryID, sourceID > 0, bySource[sourceID] == nil,
                  item.list?.id == list.id, (try? JSONDecoder().decode(CardCandidate.self, from: item.data)) != nil else {
                throw CardShowInventoryFailure.invalidResponse
            }
            bySource[sourceID] = item
        }
        let metadata = try encoder.encode(CardShowInventoryLink(locationID: snapshot.location.id,
            locationName: snapshot.location.name, refreshedAt: snapshot.fetchedAt,
            version: websiteLocation == nil ? 2 : 3, syncID: UUID(), pendingWorkingSync: true, workingRevision: workingRevision,
            workingImportMode: workingImportMode, workingDestination: websiteLocation ?? workingDestination,
            websiteLocation: websiteLocation))
        do {
            if existing == nil { context.insert(list) }
            if websiteLocation != nil { list.name = snapshot.location.name }
            var nextDate = list.orderedCards.last?.addedAt ?? snapshot.fetchedAt.addingTimeInterval(-0.001)
            var nextRows = list.orderedCards.filter { identifiers.contains($0.sourceInventoryID ?? -1) }
            for value in prepared {
                if let item = bySource[value.row.inventoryID] {
                    item.data = value.data; item.quantity = value.row.quantity
                } else {
                    let item = try InventoryCard(card: value.row.card, quantity: value.row.quantity)
                    item.sourceInventoryID = value.row.inventoryID
                    nextDate = nextDate.addingTimeInterval(0.001); item.addedAt = nextDate
                    context.insert(item); nextRows.append(item)
                }
            }
            let removed = list.cards.filter { !identifiers.contains($0.sourceInventoryID ?? -1) }
            list.cards = nextRows
            list.inventorySourceData = metadata
            for item in removed { context.delete(item) }
            if let save { try save(context) } else { try context.save() }
            DiagnosticLog.shared.record("inventory_import.saved", ["records": String(nextRows.count), "quantity": String(list.quantity)])
            return list
        } catch {
            context.rollback()
            if existing != nil {
                previous.restore(context: context)
                // Reconcile any cached relationship repair to the unchanged
                // store savepoint. Never leave our repairs as a dirty draft
                // that the next explicit retry would reject.
                if context.hasChanges { context.rollback() }
            }
            // Initial inserts are discarded by rollback. Deleting them here
            // would introduce new pending changes after a failed save.
            context.processPendingChanges()
            DiagnosticLog.shared.failure("inventory_import.persistence_error", error)
            DiagnosticLog.shared.record("inventory_import.save_failed", ServiceDiagnosticFields.failure(error)
                .merging(["phase": "persistence", "reason": "persistence_failed"]) { _, value in value })
            throw CardShowInventoryFailure.persistenceFailed
        }
    }

    /// Clear only the exact source operation already committed to working
    /// inventory. The token and imported rows stay intact for durable retries.
    static func acknowledgeWorkingSync(list: CardList, expectedSnapshotID: Data, context: ModelContext,
        save: (@MainActor (ModelContext) throws -> Void)? = nil) throws {
        guard !context.hasChanges else {
            DiagnosticLog.shared.record("inventory_import.save_blocked", ["phase": "acknowledgement", "reason": "unsaved_changes"])
            throw CardShowInventoryFailure.persistenceFailed
        }
        guard let link = list.cardShowInventory,
              let current = try importedList(context: context, websiteLocation: link.websiteLocation), current === list,
              link.pendingWorkingSync == true, link.inventorySnapshotID == expectedSnapshotID else {
            throw CardShowInventoryFailure.invalidResponse
        }
        let previous = list.inventorySourceData
        let acknowledged = CardShowInventoryLink(locationID: link.locationID,
            locationName: link.locationName, refreshedAt: link.refreshedAt,
            version: link.version, syncID: link.syncID, pendingWorkingSync: false, workingRevision: link.workingRevision,
            workingImportMode: link.workingImportMode, workingDestination: link.workingDestination, websiteLocation: link.websiteLocation)
        let metadata = try JSONEncoder().encode(acknowledged)
        do {
            list.inventorySourceData = metadata
            if let save { try save(context) } else { try context.save() }
            DiagnosticLog.shared.record("inventory_import.working_sync_acknowledged")
        } catch {
            context.rollback()
            if list.inventorySourceData != previous {
                list.inventorySourceData = previous
                if context.hasChanges { context.rollback() }
            }
            context.processPendingChanges()
            DiagnosticLog.shared.failure("inventory_import.acknowledgement_error", error)
            DiagnosticLog.shared.record("inventory_import.save_failed", ServiceDiagnosticFields.failure(error)
                .merging(["phase": "acknowledgement", "reason": "persistence_failed"]) { _, value in value })
            throw CardShowInventoryFailure.persistenceFailed
        }
    }

    private struct State {
        let list: CardList
        let sourceData: Data?
        let name: String
        let rows: [RowState]
        init(list: CardList) { self.list = list; name = list.name; sourceData = list.inventorySourceData; rows = list.cards.map(RowState.init) }
        func restore(context: ModelContext) {
            if list.name != name { list.name = name }
            if list.inventorySourceData != sourceData { list.inventorySourceData = sourceData }
            for row in rows { row.restore() }
            if Set(list.cards.map(\.id)) != Set(rows.map { $0.item.id }) { list.cards = rows.map(\.item) }
            context.processPendingChanges()
        }
    }
    private struct RowState {
        let item: InventoryCard
        let data: Data
        let quantity: Int
        let addedAt: Date
        let sourceID: Int?
        let cash: String?, trade: String?, maximum: String?
        init(_ item: InventoryCard) {
            self.item = item; data = item.data; quantity = item.quantity; addedAt = item.addedAt
            sourceID = item.sourceInventoryID; cash = item.cashOverrideText
            trade = item.tradeOverrideText; maximum = item.maximumOverrideText
        }
        func restore() {
            if item.data != data { item.data = data }; if item.quantity != quantity { item.quantity = quantity }
            if item.addedAt != addedAt { item.addedAt = addedAt }; if item.sourceInventoryID != sourceID { item.sourceInventoryID = sourceID }
            if item.cashOverrideText != cash { item.cashOverrideText = cash }
            if item.tradeOverrideText != trade { item.tradeOverrideText = trade }
            if item.maximumOverrideText != maximum { item.maximumOverrideText = maximum }
        }
    }
}
