import Foundation
import SwiftData
import Observation

/// A camera-only batch has no models in a persistence context. Its first
/// confirmed card promotes a newly committed pair with these stable IDs.
@MainActor @Observable final class ScanBatchDraft: Identifiable, Hashable {
    nonisolated let id: UUID
    private(set) var session: ScanSession
    private(set) var list: CardList
    private(set) var isCommitted = false

    fileprivate init(session: ScanSession, list: CardList) {
        id = session.id; self.session = session; self.list = list
    }

    fileprivate func promote(session: ScanSession, list: CardList) {
        self.session = session; self.list = list; isCommitted = true
    }

    nonisolated static func == (lhs: ScanBatchDraft, rhs: ScanBatchDraft) -> Bool { lhs.id == rhs.id }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

enum BatchFailure: LocalizedError {
    case activeSessionExists, unavailable, wrongGame, invalidRates, invalidQuantity, invalidOfferAmount
    var errorDescription: String? {
        switch self {
        case .activeSessionExists: return "Finish the active session before starting another batch."
        case .unavailable: return "This session is completed or its list is no longer available."
        case .wrongGame: return "A batch can contain only its selected game. Start another session to change games."
        case .invalidRates: return "Each offer percentage must be between 0 and 100."
        case .invalidQuantity: return "Quantity must be at least one."
        case .invalidOfferAmount: return "Enter a custom cash offer from $0 to $999,999,999.99 with at most two decimal places."
        }
    }
}

/// An in-memory undo target for one committed physical card, never a merged quantity.
/// Values keep later edits or a newer row from changing what Undo would remove.
struct ScannerAddReceipt: Sendable {
    let inventoryID: UUID
    fileprivate let tailID: UUID
    let listID: UUID
    let sessionID: UUID
    let card: CardCandidate
    let addedAt: Date
    let previousRecognitionRef: String?
    let consumedRecognitionRef: String?
    fileprivate let data: Data
    fileprivate let quantity: Int
    fileprivate let cashOverrideText: String?
    fileprivate let tradeOverrideText: String?
    fileprivate let maximumOverrideText: String?
    fileprivate let inventoryLocationRaw: String?
    var inventoryLocation: ShowInventoryLocation? {
        inventoryLocationRaw.flatMap(ShowInventoryLocation.init(rawValue:))
    }

    @MainActor init(item: InventoryCard, session: ScanSession, list: CardList,
                    previousRecognitionRef: String?, pageInsertion: Bool = false) {
        tailID = pageInsertion ? (list.orderedCards.last?.id ?? item.id) : item.id
        inventoryID = item.id; listID = list.id; sessionID = session.id
        card = item.snapshot; data = item.data; quantity = item.quantity; addedAt = item.addedAt
        cashOverrideText = item.cashOverrideText; tradeOverrideText = item.tradeOverrideText
        maximumOverrideText = item.maximumOverrideText
        inventoryLocationRaw = item.inventoryLocationRaw
        self.previousRecognitionRef = previousRecognitionRef
        consumedRecognitionRef = session.lastConsumedRecognitionRef
    }
}

enum ScannerUndoFailure: LocalizedError, Equatable {
    case noLongerAvailable
    var errorDescription: String? {
        "This addition can no longer be undone here. Review the saved list to edit or remove it."
    }
}

enum ScannerRowRemovalFailure: LocalizedError {
    case missingRow, usedInShowInventory

    var errorDescription: String? {
        switch self {
        case .missingRow: return "This scanned row is no longer available in this list."
        case .usedInShowInventory: return "This row is part of a recorded transaction or was already added to show inventory."
        }
    }
}

enum ListQuantityFailure: LocalizedError {
    case changed, outOfRange, totalTooLarge

    var errorDescription: String? {
        switch self {
        case .changed: return "The quantity changed. Reopen the row to use its current count."
        case .outOfRange: return "Enter a whole quantity within the range shown."
        case .totalTooLarge: return "The total number of cards in this list is too large."
        }
    }
}

@MainActor enum SessionService {
    typealias CardSave = @MainActor (CardCandidate, ScanSession, CardList, ModelContext, String?, ShowInventoryLocation?) throws -> Void

    static func editableQuantityRange(for current: Int) -> ClosedRange<Int> { 1...max(100_000, current) }

    static func canEditQuantity(of item: InventoryCard, in list: CardList) -> Bool {
        item.list === list && !list.isCardShowInventory && item.sourceInventoryID == nil
    }

    static func setRowQuantity(_ item: InventoryCard, in list: CardList, to quantity: Int, expectedQuantity: Int,
                               context: ModelContext, save: @MainActor (ModelContext) throws -> Void = { try $0.save() }) throws {
        try editRow(item, in: list, to: quantity, expectedQuantity: expectedQuantity, context: context, save: save)
    }

    /// Only a full card edit supplies updateFields. A quantity edit never re-encodes a card snapshot.
    static func editRow(_ item: InventoryCard, in list: CardList, to quantity: Int, expectedQuantity: Int,
                        context: ModelContext, labelQueue: LabelPrintQueue? = nil,
                        save: @MainActor (ModelContext) throws -> Void = { try $0.save() },
                        updateFields: (() throws -> Void)? = nil) throws {
        guard list.modelContext === context, item.modelContext === context, item.list === list,
              list.cards.contains(where: { $0 === item }),
              !context.deletedModelsArray.contains(where: { $0 === item || $0 === list }) else {
            throw ScannerRowRemovalFailure.missingRow
        }
        guard canEditQuantity(of: item, in: list) else { throw CardShowInventoryFailure.readOnlyList }
        guard item.quantity == expectedQuantity else { throw ListQuantityFailure.changed }
        guard editableQuantityRange(for: item.quantity).contains(quantity) else { throw ListQuantityFailure.outOfRange }
        let changed = item.quantity != quantity
        guard changed || updateFields != nil else { return }
        // A second context can save while the quantity or card editor still holds the old model.
        if !context.insertedModelsArray.contains(where: { $0 === item }) {
            let rowID = item.id
            var descriptor = FetchDescriptor<InventoryCard>(predicate: #Predicate { $0.id == rowID })
            descriptor.fetchLimit = 1
            let reader = ModelContext(context.container)
            guard let saved = try reader.fetch(descriptor).first, saved.list?.id == list.id else {
                throw ScannerRowRemovalFailure.missingRow
            }
            guard saved.quantity == expectedQuantity else { throw ListQuantityFailure.changed }
        }
        if changed {
            var remaining = Int.max
            for row in list.cards {
                let count = row === item ? quantity : row.quantity
                guard count >= 0, count <= remaining else { throw ListQuantityFailure.totalTooLarge }
                remaining -= count
            }
        }
        // Save a clean baseline so a failed row edit cannot roll back unrelated pending work.
        if context.hasChanges { try context.save() }
        let previousPrice = updateFields == nil ? nil : item.snapshot.marketPrice
        let previousIdentity = updateFields == nil ? nil : SavedListLabelProof.identity(for: item.snapshot)
        let previousDetails = updateFields == nil ? nil :
            (item.data, item.cashOverrideText, item.tradeOverrideText, item.maximumOverrideText)
        var previousTotals: (session: ScanSession, quantity: Int, knownValue: String, unpriced: Int)?
        do {
            try updateFields?()
            if changed { item.quantity = quantity }
            if changed || (updateFields != nil && item.snapshot.marketPrice != previousPrice) {
                let listID = list.id
                let sessions = try context.fetch(FetchDescriptor<ScanSession>(predicate: #Predicate { $0.listID == listID },
                    sortBy: [SortDescriptor(\ScanSession.startedAt, order: .reverse)]))
                if let index = sessions.firstIndex(where: { item.addedAt >= $0.startedAt }) {
                    let session = sessions[index]
                    previousTotals = (session, session.addedQuantity, session.knownValueText, session.unpricedQuantity)
                    updateScanTotals(session, from: list, until: index > 0 ? sessions[index - 1].startedAt : nil)
                }
            }
            // A removed copy must not regain its sticker history if the row
            // grows again. Retire only the affected proof before committing.
            // A later SwiftData failure can leave a label eligible for review,
            // but can never assign an old sticker to a newly added copy.
            let changedCard = previousIdentity.map { $0 != SavedListLabelProof.identity(for: item.snapshot) } ?? false
            if changedCard || quantity < expectedQuantity {
                let queue = labelQueue ?? LabelPrintQueue.shared
                // An unreadable journal can look like a list with no labels.
                // Re-read it before retiring copies, or roll this edit back.
                if !queue.isLoaded { queue.reload() }
                guard queue.isLoaded else { throw LabelPrintQueueFailure.notLoaded }
                if queue.savedListHistory.contains(item.id) ||
                    queue.entries.contains(where: { $0.savedListRowID == item.id && $0.savedListProof != nil }) {
                    try queue.trimSavedListHistory(rowID: item.id, to: changedCard ? 0 : quantity)
                }
            }
            try save(context)
        } catch {
            context.processPendingChanges()
            context.rollback()
            // A failed save can leave SwiftData's live objects displaying the attempted edit.
            if item.quantity != expectedQuantity { item.quantity = expectedQuantity }
            if let (data, cash, trade, maximum) = previousDetails {
                if item.data != data { item.data = data }
                if item.cashOverrideText != cash { item.cashOverrideText = cash }
                if item.tradeOverrideText != trade { item.tradeOverrideText = trade }
                if item.maximumOverrideText != maximum { item.maximumOverrideText = maximum }
            }
            if let (session, quantity, known, unpriced) = previousTotals {
                if session.addedQuantity != quantity { session.addedQuantity = quantity }
                if session.knownValueText != known { session.knownValueText = known }
                if session.unpricedQuantity != unpriced { session.unpricedQuantity = unpriced }
            }
            context.processPendingChanges()
            throw error
        }
    }

    private static func updateScanTotals(_ session: ScanSession, from list: CardList, until nextBatch: Date? = nil) {
        // A personal list may already have rows when its scanning session starts.
        var quantity = 0, unpriced = 0
        var known = Decimal.zero
        for row in list.cards where row.addedAt >= session.startedAt {
            if let nextBatch, row.addedAt >= nextBatch { continue }
            quantity += row.quantity
            if let price = row.snapshot.marketPrice { known += price * Decimal(row.quantity) }
            else { unpriced += row.quantity }
        }
        session.addedQuantity = quantity
        session.knownValueText = CSVExportService.number(known)
        session.unpricedQuantity = unpriced
    }

    static func list(for session: ScanSession, context: ModelContext) throws -> CardList? {
        guard let id = session.listID else { return nil }
        return try context.fetch(FetchDescriptor<CardList>(predicate: #Predicate { $0.id == id })).first
    }
    static func active(context: ModelContext) throws -> ScanSession? {
        let sessions = try context.fetch(FetchDescriptor<ScanSession>(sortBy: [SortDescriptor(\ScanSession.startedAt, order: .reverse)]))
        return sessions.first { $0.isActive }
    }
    static func prepareDefaults(_ defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: "batchPricingDefaultsMigrated") else { return }
        if defaults.object(forKey: "cashPercentage") == nil,
           defaults.object(forKey: "pricingPercentage") != nil {
            let legacy = defaults.double(forKey: "pricingPercentage")
            defaults.set(legacy.isFinite ? min(100, max(0, legacy)) : 70, forKey: "cashPercentage")
        }
        defaults.set(true, forKey: "batchPricingDefaultsMigrated")
    }
    static func defaults(_ defaults: UserDefaults = .standard) -> OfferRates {
        func rate(_ key: String, fallback: Double) -> Decimal {
            let value = defaults.object(forKey: key) == nil ? fallback : defaults.double(forKey: key)
            return Decimal(value.isFinite ? min(100, max(0, value)) : (fallback.isFinite ? min(100, max(0, fallback)) : 70))
        }
        return OfferRates(cash: rate("cashPercentage", fallback: defaults.object(forKey: "pricingPercentage") == nil ? 70 : defaults.double(forKey: "pricingPercentage")),
            trade: rate("tradePercentage", fallback: 80), maximum: rate("maximumBuyPercentage", fallback: 75))
    }
    static func prepareDraft(game: String, rememberGame: Bool = true, defaults: UserDefaults = .standard, now: Date = .now) throws -> ScanBatchDraft {
        guard TCGGameRegistry.scannerKey(for: game) != nil else { throw BatchFailure.wrongGame }
        let formatter = DateFormatter(); formatter.dateFormat = "MMM d, yyyy - h:mm a"
        let list = CardList(name: formatter.string(from: now) + " - " + game); list.createdAt = now
        let session = ScanSession(listName: list.name)
        session.startedAt = now; session.listID = list.id; session.game = game; session.statusRaw = "active"
        session.setRates(Self.defaults(defaults))
        if rememberGame { defaults.set(game, forKey: "defaultGame") }
        return ScanBatchDraft(session: session, list: list)
    }

    /// Reattach a scanner to the already saved session in its isolated staging store.
    static func restoreStagedDraft(session: ScanSession, list: CardList, context: ModelContext) throws -> ScanBatchDraft {
        guard session.isActive, session.listID == list.id, !list.isCardShowInventory,
              session.modelContext === context, list.modelContext === context,
              let game = session.game, TCGGameRegistry.scannerKey(for: game) != nil else {
            throw BatchFailure.unavailable
        }
        let draft = ScanBatchDraft(session: session, list: list)
        draft.promote(session: session, list: list)
        return draft
    }

    /// The templates never enter SwiftData: a failed save can discard its
    /// staged copies without invalidating the live scanner's retry targets.
    static func commitDraft(_ draft: ScanBatchDraft, card: CardCandidate, context: ModelContext,
                            recognitionRef: String? = nil, inventoryLocation: ShowInventoryLocation? = nil,
                            saveCard: CardSave = {
                                try SessionService.add($0, session: $1, list: $2, context: $3, recognitionRef: $4, inventoryLocation: $5)
                            }) throws {
        if draft.isCommitted {
            guard draft.session.modelContext === context, draft.list.modelContext === context else {
                throw BatchFailure.unavailable
            }
            try withScanSave(session: draft.session, list: draft.list, context: context) {
                try saveCard(card, draft.session, draft.list, context, recognitionRef, inventoryLocation)
            }
            return
        }
        let templateSession = draft.session, templateList = draft.list
        guard templateSession.isActive, templateSession.listID == templateList.id,
              templateSession.modelContext == nil, templateList.modelContext == nil,
              templateList.cards.isEmpty, templateSession.addedQuantity == 0 else { throw BatchFailure.unavailable }
        guard !templateList.isCardShowInventory else { throw CardShowInventoryFailure.readOnlyList }
        guard templateSession.game == card.identity.game else { throw BatchFailure.wrongGame }

        // Preserve unrelated edits before a first-card transaction that may
        // need rollback. No draft model has been inserted at this point.
        if context.hasChanges { try context.save() }
        let previous = try active(context: context)
        let previousStatus = previous?.statusRaw, previousCompletion = previous?.completedAt
        guard previous?.id != templateSession.id else { throw BatchFailure.unavailable }

        let list = CardList(name: templateList.name)
        list.id = templateList.id; list.createdAt = templateList.createdAt
        list.transactionOutcomeData = templateList.transactionOutcomeData
        list.inventorySourceData = templateList.inventorySourceData
        let session = ScanSession(listName: templateSession.listName)
        session.id = templateSession.id; session.startedAt = templateSession.startedAt
        session.listID = list.id; session.game = templateSession.game; session.statusRaw = "active"
        session.cashRateText = templateSession.cashRateText
        session.tradeRateText = templateSession.tradeRateText
        session.maximumRateText = templateSession.maximumRateText
        session.savedOffersData = templateSession.savedOffersData
        session.lastConsumedRecognitionRef = templateSession.lastConsumedRecognitionRef
        do {
            previous?.statusRaw = "completed"; previous?.completedAt = .now
            context.insert(list); context.insert(session)
            try saveCard(card, session, list, context, recognitionRef, inventoryLocation)
            guard !list.cards.isEmpty, session.addedQuantity > 0 else { throw BatchFailure.unavailable }
            if context.hasChanges { try context.save() }
            draft.promote(session: session, list: list)
            DiagnosticLog.shared.record("batch.started")
        } catch {
            context.rollback()
            // Restore the cached live values as well as the durable baseline.
            if let previous, let previousStatus {
                previous.statusRaw = previousStatus; previous.completedAt = previousCompletion
            }
            context.processPendingChanges()
            throw error
        }
    }

    static func start(game: String, context: ModelContext, defaults: UserDefaults = .standard, now: Date = .now) throws -> ScanSession {
        guard try active(context: context) == nil else { throw BatchFailure.activeSessionExists }
        guard TCGGameRegistry.scannerKey(for: game) != nil else { throw BatchFailure.wrongGame }
        let formatter = DateFormatter(); formatter.dateFormat = "MMM d, yyyy - h:mm a"
        let list = CardList(name: formatter.string(from: now) + " - " + game); list.createdAt = now
        let session = ScanSession(listName: list.name)
        session.startedAt = now; session.listID = list.id; session.game = game; session.statusRaw = "active"
        session.setRates(Self.defaults(defaults))
        context.insert(list); context.insert(session)
        do { try context.save() }
        catch {
            // A failed start must not discard other edits staged in this context.
            context.delete(session); context.delete(list); context.processPendingChanges()
            throw error
        }
        defaults.set(game, forKey: "defaultGame")
        DiagnosticLog.shared.record("batch.started")
        return session
    }
    static func finish(_ session: ScanSession, context: ModelContext) throws {
        guard session.isActive else { throw BatchFailure.unavailable }
        session.statusRaw = "completed"; session.completedAt = .now
        try CardListService.save(context)
        DiagnosticLog.shared.record("batch.completed")
    }
    /// Both operations commit together: a failed replacement keeps the old active batch.
    static func replace(_ current: ScanSession, game: String, context: ModelContext, defaults: UserDefaults = .standard) throws -> ScanSession {
        guard current.isActive else { throw BatchFailure.unavailable }
        guard TCGGameRegistry.scannerKey(for: game) != nil else { throw BatchFailure.wrongGame }
        let previousStatus = current.statusRaw, previousCompletion = current.completedAt
        current.statusRaw = "completed"; current.completedAt = .now
        do { return try start(game: game, context: context, defaults: defaults) }
        catch {
            current.statusRaw = previousStatus; current.completedAt = previousCompletion
            context.processPendingChanges()
            throw error
        }
    }
    static func continueList(_ list: CardList, game: String, context: ModelContext, finishingOtherSession: Bool = false) throws -> ScanSession {
        guard !list.isCardShowInventory else { throw CardShowInventoryFailure.readOnlyList }
        guard TCGGameRegistry.scannerKey(for: game) != nil, list.cards.allSatisfy({ $0.snapshot.identity.game == game }) else { throw BatchFailure.wrongGame }
        let sessions = try context.fetch(FetchDescriptor<ScanSession>())
        if let existing = sessions.first(where: { $0.listID == list.id }) {
            try resume(existing, context: context, finishingOtherSession: finishingOtherSession); return existing
        }
        if let current = try active(context: context) {
            guard finishingOtherSession else { throw BatchFailure.activeSessionExists }
            current.statusRaw = "completed"; current.completedAt = .now
        }
        let session = ScanSession(listName: list.name)
        session.listID = list.id; session.game = game; session.statusRaw = "active"
        session.setRates(defaults()); context.insert(session)
        try CardListService.save(context)
        return session
    }
    static func resume(_ session: ScanSession, context: ModelContext, finishingOtherSession: Bool = false) throws {
        guard let list = try list(for: session, context: context), let game = session.game,
              TCGGameRegistry.scannerKey(for: game) != nil, list.cards.allSatisfy({ $0.snapshot.identity.game == game }) else {
            throw BatchFailure.unavailable
        }
        guard !list.isCardShowInventory else { throw CardShowInventoryFailure.readOnlyList }
        if let current = try active(context: context), current.id != session.id {
            guard finishingOtherSession else { throw BatchFailure.activeSessionExists }
            current.statusRaw = "completed"; current.completedAt = .now
        }
        session.statusRaw = "active"; session.completedAt = nil
        session.lastConsumedRecognitionRef = nil
        try CardListService.save(context)
    }
    static func scannerSave(at scannedAt: Date?, placement: BinderPlacement? = nil) -> CardSave {
        { card, session, list, context, ref, location in
            if let placement {
                try placement.save(in: list) {
                    try add(card, session: session, list: list, context: context, recognitionRef: ref,
                            inventoryLocation: location, scannedAt: placement.date, binderPosition: placement.position)
                }
            } else {
                try add(card, session: session, list: list, context: context, recognitionRef: ref,
                        inventoryLocation: location, scannedAt: scannedAt)
            }
        }
    }

    static func add(_ card: CardCandidate, session: ScanSession, list: CardList, context: ModelContext,
                    recognitionRef: String? = nil, inventoryLocation: ShowInventoryLocation? = nil,
                    scannedAt: Date? = nil, binderPosition: BinderPosition? = nil) throws {
        guard !list.isCardShowInventory else { throw CardShowInventoryFailure.readOnlyList }
        guard session.isActive, session.listID == list.id else { throw BatchFailure.unavailable }
        guard session.game == card.identity.game else { throw BatchFailure.wrongGame }
        try withScanSave(session: session, list: list, context: context) {
            try CardListService.add(card, to: list, context: context, inventoryLocation: inventoryLocation,
                                    scannedAt: scannedAt, binderPosition: binderPosition)
            session.record(card)
            session.lastConsumedRecognitionRef = recognitionRef ?? card.identity.productID
            try context.save()
        }
    }
    static func canUndoScannerAdd(_ receipt: ScannerAddReceipt, session: ScanSession, list: CardList) -> Bool {
        guard session.isActive, session.id == receipt.sessionID, session.listID == list.id,
              list.id == receipt.listID, session.game == receipt.card.identity.game,
              receipt.quantity == 1, list.orderedCards.last?.id == receipt.tailID,
              let item = list.cards.first(where: { $0.id == receipt.inventoryID }), item.list?.id == list.id,
              item.quantity == 1, item.data == receipt.data, item.addedAt == receipt.addedAt,
              item.cashOverrideText == receipt.cashOverrideText,
              item.tradeOverrideText == receipt.tradeOverrideText,
              item.maximumOverrideText == receipt.maximumOverrideText,
              item.inventoryLocationRaw == receipt.inventoryLocationRaw,
              session.addedQuantity > 0 else { return false }
        if let price = receipt.card.marketPrice {
            guard let knownValue = Decimal(string: session.knownValueText) else { return false }
            return NSDecimalNumber(decimal: price).doubleValue.isFinite && price >= 0 &&
                NSDecimalNumber(decimal: knownValue).doubleValue.isFinite && knownValue >= price
        }
        return session.unpricedQuantity > 0
    }
    /// Delete only the unchanged latest confirmation, even if a page was reviewed out of order. Historical offers remain snapshots.
    /// Committing existing edits first gives rollback a safe baseline without
    /// discarding an unrelated pending list or edit when this deletion fails.
    static func undoScannerAdd(_ receipt: ScannerAddReceipt, session: ScanSession, list: CardList,
                               context: ModelContext,
                               save: @MainActor (ModelContext) throws -> Void = { try $0.save() }) throws {
        guard canUndoScannerAdd(receipt, session: session, list: list),
              let item = list.cards.first(where: { $0.id == receipt.inventoryID }) else {
            throw ScannerUndoFailure.noLongerAvailable
        }
        try deleteRow(item, list: list, session: session, context: context, store: .shared,
                      failureEvent: "inventory.undo_failed", save: save) {
            session.addedQuantity -= 1
            if let price = receipt.card.marketPrice {
                session.knownValueText = CSVExportService.number(session.knownValue - price)
            } else {
                session.unpricedQuantity -= 1
            }
            if session.lastConsumedRecognitionRef == receipt.consumedRecognitionRef {
                session.lastConsumedRecognitionRef = receipt.previousRecognitionRef
            }
        }
        DiagnosticLog.shared.record("inventory.undo_saved")
    }

    /// A swipe removes the selected row (including all its copies) and leaves
    /// the recognition gate armed until a new physical card is presented.
    static func removeScannedRow(_ item: InventoryCard, from list: CardList, session: ScanSession?,
                                 context: ModelContext, store: ShowBudgetStore? = nil,
                                 save: @MainActor (ModelContext) throws -> Void = { try $0.save() }) throws {
        try deleteRow(item, list: list, session: session, context: context, store: store ?? .shared,
                      failureEvent: "inventory.remove_failed", save: save) {
            if let session { updateScanTotals(session, from: list) }
        }
        DiagnosticLog.shared.record("inventory.row_removed")
    }

    private static func deleteRow(_ item: InventoryCard, list: CardList, session: ScanSession?, context: ModelContext,
                                  store: ShowBudgetStore, failureEvent: String, save: @MainActor (ModelContext) throws -> Void,
                                  updateCounters: () -> Void) throws {
        guard list.modelContext === context, item.modelContext === context, item.list === list,
              list.cards.contains(where: { $0 === item }),
              !context.deletedModelsArray.contains(where: { ObjectIdentifier($0) == ObjectIdentifier(item) }) else {
            throw ScannerRowRemovalFailure.missingRow
        }
        guard !list.isCardShowInventory, item.sourceInventoryID == nil else { throw CardShowInventoryFailure.readOnlyList }
        if let session, session.listID != list.id || session.modelContext !== context { throw BatchFailure.unavailable }
        guard store.isLoaded else { throw ShowBudgetStoreFailure.notLoaded }
        let alreadyAdded = store.inventoryListAdditions.contains { addition in
            addition.listID == list.id && addition.rows.contains { $0.sourceRowID == item.id }
        }
        let inReceipt = store.transaction(forListID: list.id)?.draft.incoming.contains { $0.id == item.id } ?? false
        guard !alreadyAdded, !inReceipt,
              list.transactionOutcomeData == nil || list.outcomeRecord?.kind == .nothingHappened else {
            throw ScannerRowRemovalFailure.usedInShowInventory
        }
        // Saving the baseline first preserves unrelated edits on rollback.
        if context.hasChanges { try context.save() }
        let cards = list.cards
        let counters = session.map { ($0.addedQuantity, $0.knownValueText, $0.unpricedQuantity, $0.lastConsumedRecognitionRef) }
        do {
            list.cards.removeAll { $0 === item }
            context.delete(item)
            updateCounters()
            try save(context)
        } catch {
            context.rollback()
            // SwiftData may retain a mutated relationship in a live view even
            // after rollback. Restore its cached state alongside the counters.
            list.cards = cards
            if item.list?.id != list.id { item.list = list }
            if let session, let (quantity, value, unpriced, recognitionRef) = counters {
                session.addedQuantity = quantity; session.knownValueText = value
                session.unpricedQuantity = unpriced; session.lastConsumedRecognitionRef = recognitionRef
            }
            context.processPendingChanges()
            DiagnosticLog.shared.failure(failureEvent, error)
            throw error
        }
    }
    /// SwiftData rollback can leave a live relationship's cached array mutated.
    /// Undo this scan's staged rows and counters explicitly, preserving unrelated edits.
    static func withScanSave(session: ScanSession, list: CardList, context: ModelContext,
                             operation: () throws -> Void) rethrows {
        let cards = list.cards
        let insertedBefore = Set(context.insertedModelsArray.map { ObjectIdentifier($0) })
        let quantity = session.addedQuantity, value = session.knownValueText
        let unpriced = session.unpricedQuantity, recognitionRef = session.lastConsumedRecognitionRef
        do { try operation() }
        catch {
            let listObjects = Set(list.cards.map { ObjectIdentifier($0) })
            let stagedCards = context.insertedModelsArray.compactMap { $0 as? InventoryCard }.filter {
                !insertedBefore.contains(ObjectIdentifier($0)) && listObjects.contains(ObjectIdentifier($0))
            }
            list.cards = cards
            for item in stagedCards { context.delete(item) }
            session.addedQuantity = quantity; session.knownValueText = value
            session.unpricedQuantity = unpriced; session.lastConsumedRecognitionRef = recognitionRef
            context.processPendingChanges()
            throw error
        }
    }
    static func saveOffer(_ session: ScanSession, list: CardList, context: ModelContext, customCashOffer: Decimal? = nil,
                          transactionInput: TradeTransactionInput? = nil) throws {
        guard session.listID == list.id, session.rates.isValid else { throw BatchFailure.invalidRates }
        guard customCashOffer.map(CustomOfferAmount.isValid) ?? true else { throw BatchFailure.invalidOfferAmount }
        let lines = list.orderedCards.map { item in
            let card = item.snapshot, input = item.offerLine
            return SavedOfferLine(inventoryID: item.id, name: card.name, productID: card.identity.productID,
                printing: card.identity.printing, condition: card.identity.condition, language: card.identity.language,
                price: input.price, quantity: input.quantity, cashOverride: input.cashOverride,
                tradeOverride: input.tradeOverride, maximumOverride: input.maximumOverride)
        }
        let totals = OfferCalculator.calculate(list.cards.map(\.offerLine), rates: session.rates)
        let transaction = try transactionInput.map {
            try TradeTransactionCalculator.calculate(totals: totals, input: $0, customCashOffer: customCashOffer)
        }
        var saved = try session.savedOffers()
        saved.append(OfferSnapshot(rates: session.rates, totals: totals, lines: lines, customCashOffer: customCashOffer,
                                   tradeTransaction: transaction))
        session.savedOffersData = try JSONEncoder().encode(saved)
        try CardListService.save(context)
        DiagnosticLog.shared.record("offer.snapshot_saved")
    }
    /// Re-fetch and delete a multi-selection in one persistence transaction.
    static func deleteLists(ids: Set<UUID>, context: ModelContext,
        save: (@MainActor (ModelContext) throws -> Void)? = nil) throws {
        try ListBulkDeletionService.delete(ids: ids, context: context, save: save)
    }
    static func deleteList(_ list: CardList, context: ModelContext) throws {
        do {
            let id = list.id
            let quantity = list.quantity
            let sessions = try context.fetch(FetchDescriptor<ScanSession>())
            for session in sessions where session.listID == id {
                session.listName = list.name
                session.listID = nil
                if session.isActive || session.statusRaw == "active" { session.statusRaw = "completed"; session.completedAt = .now }
            }
            context.delete(list)
            try CardListService.save(context)
            DiagnosticLog.shared.record("list.deleted", ["quantity": String(quantity)])
        } catch {
            DiagnosticLog.shared.failure("list.delete_failed", error)
            throw error
        }
    }
    /// Resolve the target at confirmation time instead of holding a live model
    /// through query updates or the confirmation's presentation lifecycle.
    static func deleteList(id: UUID, context: ModelContext) throws {
        var descriptor = FetchDescriptor<CardList>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        let list: CardList?
        do { list = try context.fetch(descriptor).first }
        catch {
            DiagnosticLog.shared.failure("list.delete_failed", error)
            throw error
        }
        guard let list else {
            DiagnosticLog.shared.record("list.delete_absent")
            return
        }
        try deleteList(list, context: context)
    }
}
