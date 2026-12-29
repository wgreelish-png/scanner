import Foundation
import CryptoKit
import SwiftData

enum ShowTransactionListFailure: LocalizedError, Equatable {
    case unsavedChanges, listUnavailable, sourceChanged, inventoryRefreshRequired, invalidCards, invalidOffer, alreadyRecorded, alreadyInInventory
    var errorDescription: String? {
        switch self {
        case .unsavedChanges: return "Finish or cancel your card edits before recording a transaction."
        case .listUnavailable: return "This scanned list is no longer available. Select it again before recording."
        case .sourceChanged: return "The scanned list changed while you were reviewing this deal. Select it again to review the current cards."
        case .inventoryRefreshRequired: return "Working inventory changed after the download. Open Inventory Settings → From TCGTracking and tap Preview Import to review a new website copy."
        case .invalidCards: return "Choose a nonempty scanned list with valid cards and quantities."
        case .invalidOffer: return "The list’s offer settings are invalid. Review its percentages and per-card values."
        case .alreadyRecorded: return "This list already has a recorded transaction. Review or undo that transaction before recording it again."
        case .alreadyInInventory: return "This list was added as cards you already own. Open Inventory to sell or trade those cards."
        }
    }
}

/// Scanned lists remain the historical source. The durable stock/budget ledger
/// owns completed acquisitions, so there is no second financial projection or
/// mutation of a scanner's physical rows after a successful transaction.
@MainActor enum ShowTransactionListService {
    struct IncomingSnapshot: Equatable {
        let listID: UUID
        let name: String
        let cards: [ShowIncomingCard]
        let defaultValueCents: Int64?
        // A list quote can differ from the saved card. Keep the unmodified
        // source for the final change check, outside the persisted draft.
        fileprivate let sourceCards: [ShowIncomingCard]?

        fileprivate func matchesReviewedCards(_ incoming: [ShowIncomingCard]) -> Bool {
            cards.elementsEqual(incoming) { reviewed, submitted in
                // Only the seller's explicit cost allocation may change in checkout.
                var expected = reviewed
                expected.allocatedCostCents = submitted.allocatedCostCents
                return expected == submitted
            }
        }
    }

    static func incomingCards(for list: CardList) throws -> [ShowIncomingCard] {
        guard !list.isCardShowInventory, !list.cards.isEmpty, list.cards.count <= 10_000 else {
            throw ShowTransactionListFailure.invalidCards
        }
        var seen = Set<UUID>()
        return try list.orderedCards.map { row in
            guard seen.insert(row.id).inserted, (1...1_000_000).contains(row.quantity),
                  let card = try? JSONDecoder().decode(CardCandidate.self, from: row.data),
                  !card.name.isEmpty, !card.identity.productID.isEmpty else {
                throw ShowTransactionListFailure.invalidCards
            }
            return ShowIncomingCard(id: row.id, card: card, quantity: row.quantity, inventoryLocation: row.inventoryLocation, binderPosition: row.binderPosition)
        }
    }

    /// Allocation weights are calculated offers, not acquisition costs. The
    /// actual confirmed payment (or carried trade cost) is allocated later.
    static func incomingSnapshot(for list: CardList, kind: ShowTransactionKind, context: ModelContext,
                                 listMarket: ListMarketSnapshot? = nil) throws -> IncomingSnapshot {
        var rows = try incomingCards(for: list)
        let sourceCards = listMarket == nil ? nil : rows
        let rates = try offerRates(for: list, context: context)
        let items = Dictionary(uniqueKeysWithValues: list.cards.map { ($0.id, $0) })
        var lines: [OfferLine] = []
        for index in rows.indices {
            guard let item = items[rows[index].id] else { throw ShowTransactionListFailure.invalidCards }
            if let listMarket {
                rows[index].card = listMarket.applying(to: item.id, card: rows[index].card)
            }
            lines.append(item.offerLine(at: rows[index].card.marketPrice))
            let override = kind == .purchase ? item.cashOverrideText : item.tradeOverrideText
            let rate = kind == .purchase ? rates.cash : rates.trade
            let perCopy: Decimal?
            if let override { perCopy = CustomOfferAmount.parse(override) }
            else if let market = rows[index].card.marketPrice { perCopy = market * rate / 100 }
            else { perCopy = nil }
            if let perCopy {
                rows[index].costWeightCents = try exactCents(OfferCalculator.cents(perCopy * Decimal(rows[index].quantity)))
            }
        }
        // A partial total must never become the agreed value for the whole list.
        let totals = OfferCalculator.calculate(lines, rates: rates)
        let value = kind == .purchase ? totals.cash : totals.trade
        let suggested = totals.unpricedQuantity == 0 ? try exactCents(value) : nil
        return IncomingSnapshot(listID: list.id, name: list.name, cards: rows,
                                defaultValueCents: suggested, sourceCards: sourceCards)
    }

    static func costedIncomingCards(for list: CardList, kind: ShowTransactionKind,
                                    context: ModelContext) throws -> [ShowIncomingCard] {
        try incomingSnapshot(for: list, kind: kind, context: context).cards
    }

    private static func offerRates(for list: CardList, context: ModelContext) throws -> OfferRates {
        let sessions = try context.fetch(FetchDescriptor<ScanSession>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)]))
        let rates = sessions.first { $0.listID == list.id }?.rates ?? SessionService.defaults()
        guard rates.isValid else { throw ShowTransactionListFailure.invalidOffer }
        for item in list.cards {
            for raw in [item.cashOverrideText, item.tradeOverrideText] {
                if let raw, CustomOfferAmount.parse(raw) == nil { throw ShowTransactionListFailure.invalidOffer }
            }
        }
        return rates
    }

    private static func exactCents(_ value: Decimal) throws -> Int64 {
        guard !value.isNaN, value >= 0, value <= ShowBudgetMoney.decimal(ShowBudgetMoney.maximumCents) else {
            throw ShowTransactionListFailure.invalidOffer
        }
        let scaled = value * 100
        let cents = NSDecimalNumber(decimal: scaled).int64Value
        guard ShowBudgetMoney.isValid(cents), Decimal(cents) == scaled else { throw ShowTransactionListFailure.invalidOffer }
        return cents
    }

    private static func sameCards(_ source: [ShowIncomingCard], _ draft: [ShowIncomingCard]) -> Bool {
        guard source.count == draft.count else { return false }
        return zip(source, draft).allSatisfy { pair in
            pair.0.id == pair.1.id && pair.0.card == pair.1.card && pair.0.quantity == pair.1.quantity &&
                pair.0.inventoryLocation == pair.1.inventoryLocation
        }
    }

    /// A partial price total is not silently used as the whole agreed amount.
    /// The form may accept an explicitly entered amount for an unpriced lot.
    static func defaultIncomingValue(for list: CardList, kind: ShowTransactionKind,
                                     context: ModelContext) throws -> Int64? {
        try incomingSnapshot(for: list, kind: kind, context: context).defaultValueCents
    }

    static func record(_ draft: ShowTransactionDraft, showID: UUID, context: ModelContext,
                       store: ShowBudgetStore? = nil, reviewed: IncomingSnapshot? = nil) throws -> ShowTransactionReceipt {
        let store = store ?? .shared
        // A committed retry is independent of later edits/deletion of its source.
        if let old = store.transactions.first(where: { $0.id == draft.id }) {
            guard old.draft == draft, old.showID == showID else { throw ShowBudgetStoreFailure.conflictingEntry }
            return try store.recordTransaction(draft, showID: showID)
        }
        guard !context.hasChanges else { throw ShowTransactionListFailure.unsavedChanges }
        if let listID = draft.incomingListID {
            guard !store.hasOwnedInventory(forListID: listID) else { throw ShowTransactionListFailure.alreadyInInventory }
            guard let list = try context.fetch(FetchDescriptor<CardList>(predicate: #Predicate { $0.id == listID })).first,
                  !list.isCardShowInventory else { throw ShowTransactionListFailure.listUnavailable }
            let source = try incomingCards(for: list)
            guard list.name == draft.incomingListName else { throw ShowTransactionListFailure.sourceChanged }
            if let reviewed, let original = reviewed.sourceCards {
                // Validate both sides. Re-applying a quote to today's source
                // could conceal an edit to the saved market price itself.
                guard reviewed.listID == listID, reviewed.name == list.name, original == source,
                      reviewed.matchesReviewedCards(draft.incoming) else {
                    throw ShowTransactionListFailure.sourceChanged
                }
            } else if !sameCards(source, draft.incoming) {
                throw ShowTransactionListFailure.sourceChanged
            }
            guard store.transaction(forListID: listID) == nil,
                  list.transactionOutcomeData == nil || list.outcomeRecord?.kind == .nothingHappened else {
                throw ShowTransactionListFailure.alreadyRecorded
            }
        } else if !draft.incoming.isEmpty || draft.kind != .sale {
            throw ShowTransactionListFailure.listUnavailable
        }
        let receipt = try store.recordTransaction(draft, showID: showID)
        DiagnosticLog.shared.record("show_transaction.recorded", ["reason": receipt.kind.rawValue,
            "records": String(receipt.incoming.count + receipt.outgoing.count)])
        return receipt
    }

    static func outcomeTitle(for list: CardList, store: ShowBudgetStore? = nil) -> String {
        let store = store ?? .shared
        if let receipt = store.transaction(forListID: list.id) { return receipt.kind.title }
        if store.hasOwnedInventory(forListID: list.id) { return "Added to Inventory" }
        if let reversed = store.transactions.filter({ $0.incomingListID == list.id }).compactMap(\.reversedAt).max(),
           list.outcomeRecord.map({ $0.recordedAt < reversed }) ?? true { return "Transaction undone" }
        return list.outcomeTitle
    }
}

/// Owned stock enters the local ledger without inventing a purchase, payment or
/// acquisition cost. The source list remains available as its scan record.
@MainActor enum ShowOwnedInventoryListService {
    struct InventoryReview: Identifiable, Equatable {
        let listID: UUID
        let name: String
        let location: ShowInventoryLocation
        let newRows: [ShowIncomingCard]
        let clearedRows: [ShowIncomingCard]
        var rows: [ShowIncomingCard] { newRows + clearedRows }
        var id: UUID { listID }
        var quantity: Int { rows.reduce(0) { $0 + $1.quantity } }
    }

    struct PendingPlacements {
        var assigned: [ShowInventoryLocation: Int] = [:]
        var unassigned = 0
        var largestRow = 0

        var quantity: Int { assigned.values.reduce(unassigned, +) }
        @MainActor var fitsLabelBatch: Bool {
            (1...LabelPrintQueue.maximumLabels).contains(quantity) && largestRow <= InventoryLabelDraft.maximumCopies
        }

        func quantities(using fallback: ShowInventoryLocation) -> [ShowInventoryLocation: Int] {
            var quantities = assigned
            if unassigned > 0 { quantities[fallback, default: 0] += unassigned }
            return quantities
        }
    }

    static func pendingPlacements(for list: CardList, store: ShowBudgetStore) -> PendingPlacements {
        let acquiredRows = Set(additions(for: list.id, store: store).flatMap { $0.rows.map(\.sourceRowID) })
        return list.cards.reduce(into: PendingPlacements()) { totals, row in
            guard !acquiredRows.contains(row.id), (1...ShowBudgetBook.maximumQuantity).contains(row.quantity) else { return }
            totals.largestRow = max(totals.largestRow, row.quantity)
            if let location = row.inventoryLocation {
                totals.assigned[location, default: 0] += row.quantity
            } else {
                totals.unassigned += row.quantity
            }
        }
    }

    private static func additions(for listID: UUID, store: ShowBudgetStore) -> [ShowOwnedInventoryAddition] {
        store.inventoryListAdditions.filter { $0.listID == listID }
    }

    /// Offer only physical copies the latest explicit Clear actually removed
    /// from this location. The generated source row key is stable for retries
    /// of that Clear and distinct for each later Clear of the same saved list.
    static func clearedRows(in location: ShowInventoryLocation,
                            store: ShowBudgetStore) -> [UUID: [ShowIncomingCard]] {
        let imports = Set(store.inventoryReconciliations.lazy
            .filter { $0.scope == nil || $0.scope == location }.map(\.id))
        guard let clear = store.book.costMutations.last(where: { mutation in
            (mutation.kind.resetsInventory && mutation.location == location) || imports.contains(mutation.operationID)
        }), clear.kind == .clear else { return [:] }
        let quantities = Dictionary(uniqueKeysWithValues: clear.changes.compactMap { change -> (UUID, Int)? in
            guard let before = change.before else { return nil }
            let removed = before.quantity(in: location) - change.after.quantity(in: location)
            return removed > 0 ? (before.id, removed) : nil
        })
        let receipts = store.inventoryListAdditions
        let used = Set(receipts.lazy.flatMap(\.rows).map(\.sourceRowID))
        var result: [UUID: [ShowIncomingCard]] = [:]
        for receipt in receipts {
            for original in receipt.rows {
                guard let quantity = quantities[original.inventoryID] else { continue }
                let id = restoredRowID(clearID: clear.operationID, lotID: original.inventoryID)
                guard !used.contains(id) else { continue }
                result[receipt.listID, default: []].append(.init(id: id, card: original.card, quantity: quantity))
            }
        }
        return result
    }

    private static func restoredRowID(clearID: UUID, lotID: UUID) -> UUID {
        let key = "show-inventory-clear/" + clearID.uuidString + "/" + lotID.uuidString
        let bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    static func review(_ list: CardList, to location: ShowInventoryLocation,
                       store: ShowBudgetStore) throws -> InventoryReview {
        let acquired = Set(additions(for: list.id, store: store).flatMap { $0.rows.map(\.sourceRowID) })
        let newRows = try ShowTransactionListService.incomingCards(for: list).filter { !acquired.contains($0.id) }
        let cleared = clearedRows(in: location, store: store)[list.id] ?? []
        guard !newRows.isEmpty || !cleared.isEmpty else { throw ShowTransactionListFailure.alreadyInInventory }
        return InventoryReview(listID: list.id, name: list.name, location: location, newRows: newRows, clearedRows: cleared)
    }

    static func add(_ list: CardList, context: ModelContext,
                    store: ShowBudgetStore? = nil,
                    location: ShowInventoryLocation = .legacyDefault,
                    review: InventoryReview? = nil) throws -> ShowOwnedInventoryAdditionSummary {
        let store = store ?? .shared
        if review != nil {
            guard !store.isSaving else { throw ShowBudgetStoreFailure.saving }
            store.reload()
            guard store.isLoaded else { throw ShowBudgetStoreFailure.notLoaded }
        }
        guard !context.hasChanges else { throw ShowTransactionListFailure.unsavedChanges }
        let listID = list.id
        guard let saved = try context.fetch(FetchDescriptor<CardList>(predicate: #Predicate { $0.id == listID })).first,
              saved === list, !saved.isCardShowInventory else { throw ShowTransactionListFailure.listUnavailable }
        guard store.transaction(forListID: listID) == nil,
              saved.transactionOutcomeData == nil || saved.outcomeRecord?.kind == .nothingHappened else {
            throw ShowTransactionListFailure.alreadyRecorded
        }
        let history = additions(for: listID, store: store)
        let committedRows = Dictionary(uniqueKeysWithValues: history.flatMap(\.rows).map { ($0.sourceRowID, $0) })
        let incoming = try ShowTransactionListService.incomingCards(for: saved)
        let rows: [ShowIncomingCard]
        if let review {
            let pending = incoming.filter { committedRows[$0.id] == nil }
            let cleared = clearedRows(in: location, store: store)[listID] ?? []
            let committedHere = Set(history.filter { $0.location == location }.flatMap { $0.rows.map(\.sourceRowID) })
            guard review.listID == listID, review.name == saved.name, review.location == location,
                  pending == review.newRows.filter({ committedRows[$0.id] == nil }),
                  cleared == review.clearedRows.filter({ committedRows[$0.id] == nil }),
                  review.rows.allSatisfy({ row in
                      guard let prior = committedRows[row.id] else { return true }
                      return committedHere.contains(row.id) && prior.card == row.card && prior.quantity == row.quantity
                  }) else { throw ShowTransactionListFailure.sourceChanged }
            rows = review.rows.map { row in
                ShowIncomingCard(id: row.id, card: row.card, quantity: row.quantity, inventoryLocation: location, binderPosition: row.binderPosition)
            }
        } else {
            rows = incoming.map { row in
                // Acquired rows retain their original receipt even if the saved list was edited.
                guard let committed = committedRows[row.id] else { return row }
                return ShowIncomingCard(id: row.id, card: committed.card, quantity: committed.quantity, binderPosition: committed.binderPosition)
            }
        }
        let result = try store.addOwnedInventory(listID: listID, listName: saved.name, rows: rows, location: location)
        DiagnosticLog.shared.record("show_inventory.list_added", ["quantity": String(result.addedQuantity),
            "records": String(result.addedLots), "reason": "owned_cards"])
        return result
    }
}

/// A fresh source snapshot first commits its pending marker with the source
/// rows. The working ledger applies that marker once, then acknowledges it.
/// Acknowledgment failures can retry without replaying stock after local sales.
@MainActor enum ShowInventoryBridge {
    static func seedFromImportedList(context: ModelContext, store: ShowBudgetStore? = nil,
                                     websiteLocations: ShowWebsiteLocations? = nil) throws {
        let store = store ?? .shared
        let websiteLocations = websiteLocations ?? .shared
        guard !context.hasChanges else { throw ShowTransactionListFailure.unsavedChanges }
        let lists = try CardShowInventoryService.importedLists(context: context)
        websiteLocations.restoreBindings(store: store, mirrors: lists)
        let hasNamedMirrors = lists.contains { $0.cardShowInventory?.websiteLocation != nil }
        var firstFailure: Error?
        for list in lists {
            do { try finishSavedImport(list, context: context, store: store, hasNamedMirrors: hasNamedMirrors, websiteLocations: websiteLocations) }
            catch { if firstFailure == nil { firstFailure = error } }
        }
        if let firstFailure { throw firstFailure }
    }

    static func seedFromImportedList(context: ModelContext, store: ShowBudgetStore? = nil,
                                     websiteLocation: ShowInventoryLocation, websiteLocations: ShowWebsiteLocations? = nil) throws {
        let store = store ?? .shared
        let websiteLocations = websiteLocations ?? .shared
        guard !context.hasChanges else { throw ShowTransactionListFailure.unsavedChanges }
        let lists = try CardShowInventoryService.importedLists(context: context)
        websiteLocations.restoreBindings(store: store, mirrors: lists)
        if let list = lists.first(where: { $0.cardShowInventory?.websiteLocation == websiteLocation }) {
            try finishSavedImport(list, context: context, store: store, hasNamedMirrors: true, websiteLocations: websiteLocations)
        } else if websiteLocation == .legacyDefault, lists.count == 1,
                  let original = lists.first, original.cardShowInventory?.version == 1 {
            try finishSavedImport(original, context: context, store: store, hasNamedMirrors: false, websiteLocations: websiteLocations)
        }
    }

    private static func finishSavedImport(_ list: CardList, context: ModelContext, store: ShowBudgetStore,
                                          hasNamedMirrors: Bool, websiteLocations: ShowWebsiteLocations) throws {
        guard let link = list.cardShowInventory else { throw ShowTransactionListFailure.sourceChanged }
        if let scope = link.websiteLocation, websiteLocations.destination(for: scope)?.id != link.locationID {
            guard link.pendingWorkingSync == true, let marker = link.inventorySnapshotID else { return }
            store.reload()
            guard store.isLoaded else { throw ShowBudgetStoreFailure.notLoaded }
            guard store.inventoryReconciliations.contains(where: { $0.scope == scope && $0.snapshotID == marker }) else { return }
        }
        if link.websiteLocation == nil {
            store.reload()
            guard store.isLoaded else { throw ShowBudgetStoreFailure.notLoaded }
            let hasNamedSource = store.inventoryReconciliations.contains { $0.scope != nil }
            let mayUseLegacyStock = !websiteLocations.hasConfiguredWebsiteLocations ||
                (websiteLocations.availableLocations.contains(.legacyDefault) && websiteLocations.destination(for: .legacyDefault) == nil)
            if hasNamedMirrors || hasNamedSource || !mayUseLegacyStock {
                // Only finish acknowledgment of an already committed combined download.
                guard let marker = link.inventorySnapshotID, store.inventoryReconciliations.contains(where: {
                    $0.scope == nil && $0.snapshotID == marker
                }) else { return }
            }
        }
        if link.pendingWorkingSync == true {
            _ = try synchronizeImportedList(list, context: context, store: store)
        } else if link.version == 1, store.inventorySourceLocationID == nil,
                  store.inventory.isEmpty, store.transactions.isEmpty {
            try store.seedInventory(try seeds(from: list), sourceLocationID: link.locationID)
        }
    }

    @discardableResult
    static func synchronizeImportedList(_ list: CardList, context: ModelContext,
        store: ShowBudgetStore? = nil) throws -> ShowInventoryReconciliationSummary {
        let store = store ?? .shared
        guard !context.hasChanges else { throw ShowTransactionListFailure.unsavedChanges }
        guard let link = list.cardShowInventory,
              let source = try CardShowInventoryService.importedList(context: context, websiteLocation: link.websiteLocation),
              source.id == list.id, source.inventorySourceData == list.inventorySourceData else { throw ShowTransactionListFailure.sourceChanged }
        // A write may have completed before its caller reported a failure.
        // Reopen the durable book before deciding whether a marker is new.
        store.reload()
        guard store.isLoaded else { throw ShowBudgetStoreFailure.notLoaded }
        let rows = try seeds(from: source)
        guard let marker = link.inventorySnapshotID else { return try unchangedSummary(store, in: link.websiteLocation) }
        let boundID: Int?
        if let location = link.websiteLocation { boundID = store.inventorySourceLocationID(in: location) }
        else { boundID = store.inventorySourceLocationID }
        guard boundID.map({ $0 == link.locationID }) ?? true else {
            throw ShowTransactionFailure.inventoryLocationConflict
        }
        let markerWasApplied = store.inventoryReconciliations.contains { $0.scope == link.websiteLocation && $0.snapshotID == marker }
        func reconcile() throws -> ShowInventoryReconciliationSummary {
            if let scope = link.websiteLocation {
                return try store.reconcileInventory(rows, sourceLocationID: link.locationID, snapshotID: marker,
                    mode: link.effectiveImportMode, scope: scope)
            }
            return try store.reconcileInventory(rows, sourceLocationID: link.locationID, snapshotID: marker,
                mode: link.effectiveImportMode, location: link.effectiveWorkingDestination)
        }
        if link.pendingWorkingSync != true {
            // Acknowledged source rows are historical. A known marker may be
            // checked through core deduplication, but never applied as fresh.
            guard markerWasApplied else {
                return try unchangedSummary(store, in: link.websiteLocation)
            }
            return try reconcile()
        }
        // A source saved before its first ledger write must not overwrite a
        // local sale/cost edit made before retry. Already committed markers
        // ignore this revision so a later sale cannot block acknowledgment.
        if !markerWasApplied, let expected = link.workingRevision,
           expected != ShowInventorySyncRevision(store: store, websiteLocation: link.websiteLocation) {
            throw ShowTransactionListFailure.inventoryRefreshRequired
        }
        let summary = try reconcile()
        try CardShowInventoryService.acknowledgeWorkingSync(list: source,
            expectedSnapshotID: marker, context: context)
        return summary
    }

    private static func seeds(from list: CardList) throws -> [ShowInventorySeed] {
        guard list.cards.count <= ShowBudgetBook.maximumInventorySeeds else { throw ShowBudgetFailure.capacityExceeded }
        var rowIDs = Set<UUID>()
        let seeds = try list.orderedCards.map { row -> ShowInventorySeed in
            guard rowIDs.insert(row.id).inserted, row.list?.id == list.id,
                  let id = row.sourceInventoryID, id > 0,
                  let card = try? JSONDecoder().decode(CardCandidate.self, from: row.data),
                  (0...ShowBudgetBook.maximumQuantity).contains(row.quantity),
                  ShowTransactionMath.validCard(card) else { throw ShowTransactionListFailure.invalidCards }
            return ShowInventorySeed(sourceInventoryID: id, card: card, quantity: row.quantity)
        }
        try ShowInventoryReconciliationMath.validate(seeds)
        return seeds
    }

    private static func unchangedSummary(_ store: ShowBudgetStore, in location: ShowInventoryLocation?) throws -> ShowInventoryReconciliationSummary {
        .init(addedQuantity: 0, removedQuantity: 0, unchangedSnapshot: true,
            totalQuantity: try ShowInventoryReconciliationMath.totalQuantity(location.map { store.inventory(in: $0) } ?? store.inventory))
    }
}
