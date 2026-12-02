import XCTest
import SwiftData
@testable import CardShowScanner

@MainActor final class ScannerUndoTests: XCTestCase {
    private enum InjectedFailure: Error { case saveRefused }

    private func store() throws -> ModelContainer {
        try ModelContainer(for: CardList.self, InventoryCard.self, ScanSession.self,
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }
    private func card(_ ref: String, price: Decimal?) -> CardCandidate {
        var card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]
        card.identity.productID = ref; card.identity.skuID = "12345"
        card.identity.printing = "Holofoil"; card.identity.condition = "Lightly Played"
        card.name = ref; card.marketPrice = price
        return card
    }
    private func batch(_ context: ModelContext) throws -> (ScanSession, CardList) {
        let session = try SessionService.start(game: "Pokémon", context: context)
        return (session, try XCTUnwrap(SessionService.list(for: session, context: context)))
    }
    @discardableResult private func add(_ card: CardCandidate, session: ScanSession, list: CardList,
                                       context: ModelContext) throws -> ScannerAddReceipt {
        let previous = session.lastConsumedRecognitionRef
        try SessionService.add(card, session: session, list: list, context: context)
        let item = try XCTUnwrap(list.orderedCards.last)
        return ScannerAddReceipt(item: item, session: session, list: list, previousRecognitionRef: previous)
    }

    func testUndoRemovesOnlyLastPhysicalDuplicateAndKeepsOrderAndHistoricalOffers() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let a = card("p:100", price: Decimal(string: "12.50")), b = card("p:200", price: Decimal(string: "2.25"))
        try add(a, session: session, list: list, context: context)
        try add(b, session: session, list: list, context: context)
        let keptIDs = list.orderedCards.map(\.id), keptDates = list.orderedCards.map(\.addedAt)
        let undo = try add(a, session: session, list: list, context: context)
        try SessionService.saveOffer(session, list: list, context: context, customCashOffer: 15)
        let offers = session.savedOffersData, listID = list.id, sessionID = session.id
        XCTAssertTrue(SessionService.canUndoScannerAdd(undo, session: session, list: list))

        try SessionService.undoScannerAdd(undo, session: session, list: list, context: context)
        XCTAssertEqual(list.orderedCards.map(\.id), keptIDs); XCTAssertEqual(list.orderedCards.map(\.addedAt), keptDates)
        XCTAssertEqual(list.orderedCards.map(\.snapshot), [a, b]); XCTAssertTrue(list.cards.allSatisfy { $0.quantity == 1 })
        XCTAssertEqual(list.id, listID); XCTAssertEqual(session.id, sessionID); XCTAssertEqual(session.listID, listID)
        XCTAssertEqual(session.addedQuantity, 2); XCTAssertEqual(session.knownValue, Decimal(string: "14.75"))
        XCTAssertEqual(session.unpricedQuantity, 0); XCTAssertEqual(session.lastConsumedRecognitionRef, b.identity.productID)
        XCTAssertEqual(session.savedOffersData, offers)
        XCTAssertEqual(try session.savedOffers().first?.lines.count, 3)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<InventoryCard>()), 2)
        XCTAssertFalse(SessionService.canUndoScannerAdd(undo, session: session, list: list))
        XCTAssertThrowsError(try SessionService.undoScannerAdd(undo, session: session, list: list, context: context))
        XCTAssertEqual(list.quantity, 2); XCTAssertEqual(session.addedQuantity, 2)
    }

    func testUndoKnownZeroDoesNotCountAsUnpriced() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        try add(card("p:100", price: Decimal(string: "4.25")), session: session, list: list, context: context)
        let undo = try add(card("p:200", price: 0), session: session, list: list, context: context)
        XCTAssertEqual(list.unpricedQuantity, 0); XCTAssertEqual(session.unpricedQuantity, 0)
        XCTAssertEqual(undo.card.marketPrice, 0)
        try SessionService.undoScannerAdd(undo, session: session, list: list, context: context)
        XCTAssertEqual(session.addedQuantity, 1); XCTAssertEqual(session.knownValue, Decimal(string: "4.25"))
        XCTAssertEqual(session.unpricedQuantity, 0); XCTAssertEqual(list.unpricedQuantity, 0)
    }

    func testSwipingOneMultiCopyRowKeepsHistoricalOfferAndRollsBackFailedSave() throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let first = try add(card("priced", price: 3), session: session, list: list, context: context)
        let second = try add(card("unpriced", price: nil), session: session, list: list, context: context)
        let multiple = try XCTUnwrap(list.cards.first { $0.id == first.inventoryID })
        multiple.quantity = 4
        try SessionService.saveOffer(session, list: list, context: context)
        let offer = session.savedOffersData
        XCTAssertThrowsError(try SessionService.removeScannedRow(multiple, from: list, session: session, context: context,
            save: { _ in throw InjectedFailure.saveRefused }))
        XCTAssertEqual(list.quantity, 5)
        XCTAssertEqual(session.addedQuantity, 2)
        XCTAssertEqual(multiple.list?.id, list.id)
        try SessionService.removeScannedRow(multiple, from: list, session: session, context: context)
        XCTAssertEqual(list.orderedCards.map(\.id), [second.inventoryID])
        XCTAssertEqual(session.addedQuantity, 1)
        XCTAssertEqual(session.unpricedQuantity, 1)
        XCTAssertEqual(session.knownValue, 0)
        XCTAssertEqual(session.savedOffersData, offer)
    }

    func testSwipeKeepsOwnedInventoryRowsAndAllowsRemovingAnUnpostedRow() throws {
        let container = try store(), context = container.mainContext
        let ledger = ShowBudgetStore(read: { _ in nil }, write: { _, _ in })
        let (session, list) = try batch(context)
        let first = try add(card("owned", price: 2), session: session, list: list, context: context)
        let owned = try XCTUnwrap(list.cards.first { $0.id == first.inventoryID })
        _ = try ShowOwnedInventoryListService.add(list, context: context, store: ledger)
        try add(card("new", price: 1), session: session, list: list, context: context)
        let extra = try XCTUnwrap(list.orderedCards.last)
        XCTAssertThrowsError(try SessionService.removeScannedRow(owned, from: list, session: session, context: context, store: ledger))
        XCTAssertEqual(list.quantity, 2)
        try SessionService.removeScannedRow(extra, from: list, session: session, context: context, store: ledger)
        XCTAssertEqual(list.orderedCards.map(\.id), [first.inventoryID])
        XCTAssertEqual(ledger.inventory.map(\.quantity), [1])
    }

    func testRemovingScanFromContinuedPersonalListKeepsPreSessionCardsOutOfBatchTotals() throws {
        let container = try store(), context = container.mainContext
        let list = CardList(name: "Existing list")
        context.insert(list)
        try CardListService.add(card("older", price: 9), to: list, context: context)
        let original = try XCTUnwrap(list.cards.first)
        original.addedAt = .distantPast
        let originalID = original.id
        try context.save()
        let session = try SessionService.continueList(list, game: "Pokémon", context: context)
        try add(card("new", price: 4), session: session, list: list, context: context)
        try SessionService.removeScannedRow(XCTUnwrap(list.orderedCards.last), from: list, session: session, context: context)
        XCTAssertEqual(list.orderedCards.map(\.id), [originalID])
        XCTAssertEqual(list.knownValue, 9)
        XCTAssertEqual(session.addedQuantity, 0)
        XCTAssertEqual(session.knownValue, 0)
    }

    func testQuantityEditUpdatesActiveListAndBatchCopyTotalsWithoutRewritingSavedOffers() throws {
        let container = try store(), context = container.mainContext
        let list = CardList(name: "Continued personal list")
        context.insert(list)
        try CardListService.add(card("p:9", price: 9), to: list, context: context)
        let original = try XCTUnwrap(list.orderedCards.first)
        original.addedAt = .distantPast
        try context.save()
        let session = try SessionService.continueList(list, game: "Pokémon", context: context)
        session.setRates(.init(cash: 70, trade: 80, maximum: 75))
        let priced = card("p:4", price: 4)
        let edited = try add(priced, session: session, list: list, context: context)
        try add(priced, session: session, list: list, context: context)
        try add(card("p:1", price: 0), session: session, list: list, context: context)
        let unpriced = try add(card("p:2", price: nil), session: session, list: list, context: context)
        let rows = list.orderedCards
        let selected = try XCTUnwrap(rows.first { $0.id == edited.inventoryID })
        let unknown = try XCTUnwrap(rows.first { $0.id == unpriced.inventoryID })
        selected.cashOverrideText = "2.50"
        selected.tradeOverrideText = "3.30"
        selected.maximumOverrideText = "2.80"
        try SessionService.saveOffer(session, list: list, context: context, customCashOffer: 7)
        let savedOffer = session.savedOffersData
        let ids = rows.map(\.id), cardData = rows.map(\.data), dates = rows.map(\.addedAt)
        let recognition = session.lastConsumedRecognitionRef

        var attemptedSave = false
        XCTAssertThrowsError(try SessionService.setRowQuantity(selected, in: list, to: 3, expectedQuantity: 1,
            context: context, save: { _ in
                attemptedSave = true
                throw InjectedFailure.saveRefused
            }))
        XCTAssertTrue(attemptedSave)
        XCTAssertEqual(list.quantity, 5)
        XCTAssertEqual(session.addedQuantity, 4)
        XCTAssertEqual(session.knownValue, 8)
        XCTAssertEqual(session.unpricedQuantity, 1)
        XCTAssertEqual(session.savedOffersData, savedOffer)
        let reader = ModelContext(container)
        let persisted = try XCTUnwrap(reader.fetch(FetchDescriptor<ScanSession>()).first)
        XCTAssertEqual(persisted.addedQuantity, 4)
        XCTAssertEqual(persisted.knownValue, 8)
        XCTAssertEqual(persisted.unpricedQuantity, 1)
        try SessionService.setRowQuantity(selected, in: list, to: 3, expectedQuantity: 1, context: context)
        try SessionService.setRowQuantity(unknown, in: list, to: 2, expectedQuantity: 1, context: context)
        try SessionService.setRowQuantity(original, in: list, to: 4, expectedQuantity: 1, context: context)

        XCTAssertEqual(list.orderedCards.map(\.id), ids)
        XCTAssertEqual(list.orderedCards.map(\.data), cardData)
        XCTAssertEqual(list.orderedCards.map(\.addedAt), dates)
        XCTAssertEqual(list.orderedCards.map(\.quantity), [4, 3, 1, 1, 2])
        XCTAssertEqual(list.quantity, 11)
        XCTAssertEqual(list.knownValue, 52)
        XCTAssertEqual(list.unpricedQuantity, 2)
        XCTAssertEqual(session.addedQuantity, 7)
        XCTAssertEqual(session.knownValue, 16)
        XCTAssertEqual(session.unpricedQuantity, 2)
        XCTAssertEqual(session.lastConsumedRecognitionRef, recognition)
        XCTAssertFalse(SessionService.canUndoScannerAdd(unpriced, session: session, list: list))
        XCTAssertEqual(session.savedOffersData, savedOffer)
        XCTAssertEqual(selected.cashOverrideText, "2.50")
        XCTAssertEqual(selected.tradeOverrideText, "3.30")
        XCTAssertEqual(selected.maximumOverrideText, "2.80")

        try SessionService.saveOffer(session, list: list, context: context)
        let offers = try session.savedOffers()
        XCTAssertEqual(offers.map { $0.totals.quantity }, [5, 11])
        XCTAssertEqual(offers.first?.customCashOffer, 7)
        XCTAssertEqual(offers.first?.lines.map(\.quantity), [1, 1, 1, 1, 1])
        XCTAssertEqual(offers.last?.lines.map(\.quantity), [4, 3, 1, 1, 2])
        XCTAssertEqual(offers.last?.totals.cash, Decimal(string: "35.50"))
        XCTAssertEqual(offers.last?.totals.trade, Decimal(string: "41.90"))
        XCTAssertEqual(offers.last?.totals.maximum, Decimal(string: "38.40"))
    }

    func testFullCardEditorPreservesANewerCountAndRecalculatesBatchTotalsWhenCountIsEdited() throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        try add(card("p:4", price: 4), session: session, list: list, context: context)
        let row = try XCTUnwrap(list.orderedCards.first)
        let openedQuantity = row.quantity
        try SessionService.setRowQuantity(row, in: list, to: 3, expectedQuantity: openedQuantity, context: context)
        var changed = row.snapshot
        changed.marketPrice = 7

        try CardListService.edit(row, card: changed, quantity: openedQuantity, cashOverride: nil,
            tradeOverride: nil, maximumOverride: nil, context: context, expectedQuantity: openedQuantity)
        XCTAssertEqual(row.quantity, 3)
        XCTAssertEqual(row.snapshot.marketPrice, 7)
        XCTAssertEqual(list.knownValue, 21)
        XCTAssertEqual(session.knownValue, 21)

        let savedData = row.data
        var anotherCard = changed
        anotherCard.marketPrice = nil
        XCTAssertThrowsError(try SessionService.editRow(row, in: list, to: 4, expectedQuantity: 3, context: context,
            save: { _ in throw InjectedFailure.saveRefused }) {
            try row.update(anotherCard)
            row.cashOverrideText = "2.50"
        })
        XCTAssertEqual(row.data, savedData)
        XCTAssertNil(row.cashOverrideText)
        XCTAssertEqual(row.quantity, 3)
        XCTAssertEqual(session.knownValue, 21)
        XCTAssertEqual(session.unpricedQuantity, 0)

        try CardListService.edit(row, card: changed, quantity: 4, cashOverride: nil,
            tradeOverride: nil, maximumOverride: nil, context: context, expectedQuantity: 3)
        XCTAssertEqual(list.quantity, 4)
        XCTAssertEqual(session.addedQuantity, 4)
        XCTAssertEqual(session.knownValue, 28)
    }

    func testCompletedListQuantityEditPersistsAndExportsOnlyTheEditedRowsNewCount() throws {
        let container = try store(), context = container.mainContext
        let (completed, list) = try batch(context)
        let priced = card("p:44", price: Decimal(string: "4.25"))
        let original = try add(priced, session: completed, list: list, context: context)
        let duplicate = try add(priced, session: completed, list: list, context: context)
        try add(card("p:99", price: nil), session: completed, list: list, context: context)
        try SessionService.saveOffer(completed, list: list, context: context, customCashOffer: 5)
        try SessionService.finish(completed, context: context)
        let completedAt = completed.completedAt, savedOffer = completed.savedOffersData
        let ids = list.orderedCards.map(\.id)
        let (active, activeList) = try batch(context)
        try add(card("p:55", price: 8), session: active, list: activeList, context: context)
        let selected = try XCTUnwrap(list.orderedCards.first { $0.id == original.inventoryID })

        try SessionService.setRowQuantity(selected, in: list, to: 7, expectedQuantity: 1, context: context)

        let reopened = ModelContext(container)
        let savedList = try XCTUnwrap(reopened.fetch(FetchDescriptor<CardList>()).first { $0.id == list.id })
        let savedSession = try XCTUnwrap(reopened.fetch(FetchDescriptor<ScanSession>()).first { $0.id == completed.id })
        XCTAssertEqual(savedList.orderedCards.map(\.id), ids)
        XCTAssertEqual(savedList.orderedCards.map(\.quantity), [7, 1, 1])
        XCTAssertEqual(savedList.orderedCards.first { $0.id == duplicate.inventoryID }?.snapshot, priced)
        XCTAssertEqual(savedList.knownValue, 34)
        XCTAssertEqual(savedList.unpricedQuantity, 1)
        XCTAssertEqual(savedSession.addedQuantity, 9)
        XCTAssertEqual(savedSession.knownValue, 34)
        XCTAssertEqual(savedSession.unpricedQuantity, 1)
        XCTAssertFalse(savedSession.isActive)
        XCTAssertEqual(savedSession.completedAt, completedAt)
        XCTAssertEqual(savedSession.savedOffersData, savedOffer)
        XCTAssertEqual(active.addedQuantity, 1)
        XCTAssertEqual(active.knownValue, 8)
        XCTAssertTrue(active.isActive)

        let csv = CSVExportService.render(savedList.orderedCards.map { .init(card: $0.snapshot, quantity: $0.quantity) })
        let lines = csv.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines.count, 4)
        XCTAssertTrue(lines.dropFirst().first?.hasSuffix("\"7\",\"4.25\",\"29.75\"") == true)
        XCTAssertTrue(lines.dropFirst(2).first?.hasSuffix("\"1\",\"4.25\",\"4.25\"") == true)
        XCTAssertTrue(lines.last?.hasSuffix("\"1\",\"\",\"\"") == true)
    }

    func testStandaloneListQuantityEditRejectsStaleAndInvalidCountsAndRollsBackFailedSave() throws {
        let container = try store(), context = container.mainContext
        let list = CardList(name: "Standalone list")
        context.insert(list)
        let row = try InventoryCard(card: card("p:legacy", price: 3), quantity: 120_000)
        context.insert(row)
        list.cards.append(row)
        try context.save()
        let id = row.id, data = row.data
        let upper = SessionService.editableQuantityRange(for: row.quantity).upperBound

        XCTAssertEqual(upper, 120_000)
        for invalid in [0, upper + 1] {
            XCTAssertThrowsError(try SessionService.setRowQuantity(row, in: list, to: invalid, expectedQuantity: upper, context: context)) {
                guard case .outOfRange? = $0 as? ListQuantityFailure else { return XCTFail("Expected an out-of-range quantity") }
            }
        }
        XCTAssertThrowsError(try SessionService.setRowQuantity(row, in: list, to: 5, expectedQuantity: upper,
            context: context, save: { _ in throw InjectedFailure.saveRefused }))
        XCTAssertEqual(row.quantity, 120_000)
        XCTAssertEqual(list.quantity, 120_000)
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<InventoryCard>()).first?.quantity, 120_000)

        try SessionService.setRowQuantity(row, in: list, to: 110_000, expectedQuantity: upper, context: context)
        XCTAssertThrowsError(try SessionService.setRowQuantity(row, in: list, to: 9, expectedQuantity: upper, context: context)) {
            guard case .changed? = $0 as? ListQuantityFailure else { return XCTFail("Expected a stale quantity") }
        }
        XCTAssertEqual(row.quantity, 110_000)
        try SessionService.setRowQuantity(row, in: list, to: 5, expectedQuantity: 110_000, context: context)
        XCTAssertEqual(list.orderedCards.map(\.id), [id])
        XCTAssertEqual(row.data, data)
        XCTAssertEqual(list.quantity, 5)
        XCTAssertEqual(list.knownValue, 15)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ScanSession>()), 0)
    }

    func testQuantityEditRejectsTheImportedWebsiteMirror() throws {
        let container = try store(), context = container.mainContext
        let snapshot = CardShowInventorySnapshot(location: .init(id: 7, name: "Card Show"),
            rows: [.init(inventoryID: 9, card: card("p:10", price: 3), quantity: 4)], fetchedAt: .now)
        let mirror = try CardShowInventoryService.apply(snapshot, context: context)
        let row = try XCTUnwrap(mirror.orderedCards.first)
        let source = mirror.inventorySourceData, data = row.data
        XCTAssertThrowsError(try SessionService.setRowQuantity(row, in: mirror, to: 5, expectedQuantity: 4, context: context)) {
            XCTAssertEqual($0 as? CardShowInventoryFailure, .readOnlyList)
        }
        XCTAssertEqual(row.quantity, 4)
        XCTAssertEqual(row.data, data)
        XCTAssertEqual(mirror.inventorySourceData, source)
        XCTAssertEqual(row.sourceInventoryID, 9)
    }

    func testUndoUnpricedRowRestoresOnlyUnpricedCounter() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        try add(card("p:100", price: Decimal(string: "4.25")), session: session, list: list, context: context)
        let undo = try add(card("p:200", price: nil), session: session, list: list, context: context)
        XCTAssertEqual(session.unpricedQuantity, 1)
        try SessionService.undoScannerAdd(undo, session: session, list: list, context: context)
        XCTAssertEqual(session.addedQuantity, 1); XCTAssertEqual(session.knownValue, Decimal(string: "4.25"))
        XCTAssertEqual(session.unpricedQuantity, 0); XCTAssertEqual(list.unpricedQuantity, 0)
    }

    func testUndoSubtractsFromCurrentHistoryAndDoesNotOverwriteLaterRecognitionState() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        try add(card("p:100", price: 10), session: session, list: list, context: context)
        let undo = try add(card("p:200", price: 2), session: session, list: list, context: context)
        // Historical scan counters can include another row removed in list review.
        session.record(card("p:300", price: 7)); session.lastConsumedRecognitionRef = "p:300"
        try context.save()
        try SessionService.undoScannerAdd(undo, session: session, list: list, context: context)
        XCTAssertEqual(session.addedQuantity, 2); XCTAssertEqual(session.knownValue, 17)
        XCTAssertEqual(session.lastConsumedRecognitionRef, "p:300"); XCTAssertEqual(list.quantity, 1)
    }

    func testUndoRejectsAnOlderReceiptWhenAnotherPhysicalRowWasAdded() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let older = try add(card("p:100", price: 10), session: session, list: list, context: context)
        try add(card("p:200", price: 2), session: session, list: list, context: context)
        let order = list.orderedCards.map(\.id)
        XCTAssertFalse(SessionService.canUndoScannerAdd(older, session: session, list: list))
        XCTAssertThrowsError(try SessionService.undoScannerAdd(older, session: session, list: list, context: context))
        XCTAssertEqual(list.orderedCards.map(\.id), order); XCTAssertEqual(session.addedQuantity, 2)
    }

    func testUndoRefusesCounterUnderflowAndInvalidKnownValueWithoutChangingTheRow() async throws {
        for change in ["quantity", "known", "invalid", "unpriced"] {
            let container = try store(), context = container.mainContext
            let (session, list) = try batch(context)
            let receipt = try add(card("p:100", price: change == "unpriced" ? nil : 10),
                                  session: session, list: list, context: context)
            switch change {
            case "quantity": session.addedQuantity = 0
            case "known": session.knownValueText = "1"
            case "invalid": session.knownValueText = "invalid"
            default: session.unpricedQuantity = 0
            }
            try context.save()
            let quantity = session.addedQuantity, value = session.knownValueText, unpriced = session.unpricedQuantity
            XCTAssertThrowsError(try SessionService.undoScannerAdd(receipt, session: session, list: list, context: context), change)
            XCTAssertEqual(list.cards.first?.id, receipt.inventoryID); XCTAssertEqual(list.quantity, 1)
            XCTAssertEqual(session.addedQuantity, quantity); XCTAssertEqual(session.knownValueText, value)
            XCTAssertEqual(session.unpricedQuantity, unpriced)
        }
    }

    func testUndoRejectsEditedDataOrderQuantityAndOfferOverrides() async throws {
        for change in ["data", "date", "quantity", "override"] {
            let container = try store(), context = container.mainContext
            let (session, list) = try batch(context)
            let undo = try add(card("p:100", price: 10), session: session, list: list, context: context)
            let item = try XCTUnwrap(list.cards.first)
            switch change {
            case "data": var edited = item.snapshot; edited.identity.condition = "Damaged"; try item.update(edited)
            case "date": item.addedAt = item.addedAt.addingTimeInterval(1)
            case "quantity": item.quantity = 2
            default: item.cashOverrideText = "80"
            }
            try context.save()
            let data = item.data, quantity = item.quantity, date = item.addedAt, override = item.cashOverrideText
            XCTAssertFalse(SessionService.canUndoScannerAdd(undo, session: session, list: list), change)
            XCTAssertThrowsError(try SessionService.undoScannerAdd(undo, session: session, list: list, context: context), change)
            XCTAssertEqual(item.data, data); XCTAssertEqual(item.quantity, quantity); XCTAssertEqual(item.addedAt, date)
            XCTAssertEqual(item.cashOverrideText, override); XCTAssertEqual(session.addedQuantity, 1)
        }
    }

    func testUndoNeverRemovesALegacyMergedQuantity() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let legacy = try InventoryCard(card: card("p:100", price: 10), quantity: 4)
        context.insert(legacy); list.cards.append(legacy); session.record(legacy.snapshot); try context.save()
        let receipt = ScannerAddReceipt(item: legacy, session: session, list: list, previousRecognitionRef: nil)
        XCTAssertFalse(SessionService.canUndoScannerAdd(receipt, session: session, list: list))
        XCTAssertThrowsError(try SessionService.undoScannerAdd(receipt, session: session, list: list, context: context))
        XCTAssertEqual(list.quantity, 4); XCTAssertEqual(list.cards.first?.id, legacy.id)
    }

    func testUndoRejectsWrongListSessionInactiveSessionAndDeletedTarget() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let receipt = try add(card("p:100", price: 10), session: session, list: list, context: context)
        let otherList = CardList(name: "Other"), otherSession = ScanSession(listName: "Other")
        otherSession.listID = list.id; otherSession.game = "Pokémon"; otherSession.statusRaw = "active"
        context.insert(otherList); context.insert(otherSession); try context.save()
        XCTAssertThrowsError(try SessionService.undoScannerAdd(receipt, session: session, list: otherList, context: context))
        XCTAssertThrowsError(try SessionService.undoScannerAdd(receipt, session: otherSession, list: list, context: context))
        session.statusRaw = "completed"; try context.save()
        XCTAssertThrowsError(try SessionService.undoScannerAdd(receipt, session: session, list: list, context: context))
        session.statusRaw = "active"; context.delete(try XCTUnwrap(list.cards.first)); try context.save()
        XCTAssertThrowsError(try SessionService.undoScannerAdd(receipt, session: session, list: list, context: context))
        XCTAssertEqual(session.addedQuantity, 1); XCTAssertEqual(try context.fetchCount(FetchDescriptor<CardList>()), 2)
    }

    func testStagedSaveFailureRestoresTheRowAndCountersThenRetryPreservesPendingOtherList() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        try add(card("p:100", price: 10), session: session, list: list, context: context)
        let receipt = try add(card("p:200", price: nil), session: session, list: list, context: context)
        try SessionService.saveOffer(session, list: list, context: context, customCashOffer: 8)
        let offers = session.savedOffersData, order = list.orderedCards.map(\.id), dates = list.orderedCards.map(\.addedAt)
        let other = CardList(name: "Preserve this pending list"); context.insert(other)
        let otherID = other.id
        var attempts = 0
        XCTAssertThrowsError(try SessionService.undoScannerAdd(receipt, session: session, list: list, context: context, save: { staged in
            attempts += 1
            staged.processPendingChanges()
            XCTAssertEqual(list.quantity, 1); XCTAssertEqual(session.addedQuantity, 1)
            throw InjectedFailure.saveRefused
        }))
        XCTAssertEqual(attempts, 1); XCTAssertEqual(list.orderedCards.map(\.id), order)
        XCTAssertEqual(list.orderedCards.map(\.addedAt), dates); XCTAssertTrue(list.cards.allSatisfy { $0.list?.id == list.id })
        XCTAssertEqual(session.addedQuantity, 2); XCTAssertEqual(session.knownValue, 10); XCTAssertEqual(session.unpricedQuantity, 1)
        XCTAssertEqual(session.savedOffersData, offers); XCTAssertEqual(session.lastConsumedRecognitionRef, receipt.consumedRecognitionRef)
        XCTAssertTrue(try context.fetch(FetchDescriptor<CardList>()).contains { $0.id == otherID })
        XCTAssertTrue(SessionService.canUndoScannerAdd(receipt, session: session, list: list))
        try SessionService.undoScannerAdd(receipt, session: session, list: list, context: context)
        XCTAssertEqual(list.quantity, 1); XCTAssertEqual(session.addedQuantity, 1); XCTAssertEqual(session.unpricedQuantity, 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<InventoryCard>()), 1)
        XCTAssertTrue(try context.fetch(FetchDescriptor<CardList>()).contains { $0.id == otherID })
        XCTAssertEqual(session.savedOffersData, offers)
    }

    func testUndoPersistsAcrossReopeningAndKeepsLegacyQuantitiesOrderAndOffers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("scanner-undo.store")
        func write() throws -> (UUID, UUID, [UUID], [Date], Data?) {
            let container = try AppPersistence.open(url: url), context = container.mainContext
            let (session, list) = try batch(context)
            let legacy = try InventoryCard(card: card("p:50", price: 1), quantity: 4)
            context.insert(legacy); list.cards.append(legacy); try context.save()
            try add(card("p:100", price: Decimal(string: "12.50")), session: session, list: list, context: context)
            try add(card("p:200", price: Decimal(string: "1.75")), session: session, list: list, context: context)
            let keptIDs = list.orderedCards.map(\.id), keptDates = list.orderedCards.map(\.addedAt)
            let receipt = try add(card("p:100", price: Decimal(string: "12.50")), session: session, list: list, context: context)
            try SessionService.saveOffer(session, list: list, context: context, customCashOffer: 20)
            let offers = session.savedOffersData
            try SessionService.undoScannerAdd(receipt, session: session, list: list, context: context)
            return (list.id, session.id, keptIDs, keptDates, offers)
        }
        let expected = try write()
        let reopened = try AppPersistence.open(url: url), context = reopened.mainContext
        let list = try XCTUnwrap(context.fetch(FetchDescriptor<CardList>()).first { $0.id == expected.0 })
        let session = try XCTUnwrap(context.fetch(FetchDescriptor<ScanSession>()).first { $0.id == expected.1 })
        XCTAssertEqual(list.orderedCards.map(\.id), expected.2); XCTAssertEqual(list.orderedCards.map(\.addedAt), expected.3)
        XCTAssertEqual(list.orderedCards.map(\.quantity), [4, 1, 1])
        XCTAssertEqual(list.orderedCards.map { $0.snapshot.identity.productID }, ["p:50", "p:100", "p:200"])
        XCTAssertEqual(list.quantity, 6); XCTAssertEqual(session.addedQuantity, 2)
        XCTAssertEqual(session.knownValue, Decimal(string: "14.25")); XCTAssertEqual(session.savedOffersData, expected.4)
        XCTAssertEqual(try session.savedOffers().first?.lines.count, 4)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<InventoryCard>()), 3)
    }
}
