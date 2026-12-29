import XCTest
import SwiftData
@testable import CardShowScanner

@MainActor final class ShowTransactionListServiceTests: XCTestCase {
    private final class Disk {
        var data: Data?
        var writes = 0
        var failAfterPersist = false
        let now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private struct Fixture {
        let container: ModelContainer
        let context: ModelContext
        let disk: Disk
        let store: ShowBudgetStore
        let showID: UUID
        let list: CardList
    }

    private func card(_ id: String = "incoming", price: Decimal? = 100) -> CardCandidate {
        CardCandidate(identity: .init(game: "Pokémon", productID: id, printing: "Normal"),
            name: "Synthetic " + id, set: "Fixture", number: "1", marketPrice: price,
            confidence: 100, printings: ["Normal"])
    }

    private func container() throws -> ModelContainer {
        try ModelContainer(for: CardList.self, InventoryCard.self, ScanSession.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func budgetStore(_ disk: Disk) -> ShowBudgetStore {
        ShowBudgetStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("synthetic-show-budget.json"),
            read: { _ in disk.data }, write: { data, _ in
                disk.writes += 1
                disk.data = data
                if disk.failAfterPersist { throw CocoaError(.fileWriteUnknown) }
            }, now: { disk.now })
    }

    private func list(_ cards: [(CardCandidate, Int)], name: String = "Incoming fixture",
                      context: ModelContext) throws -> CardList {
        let result = CardList(name: name)
        context.insert(result)
        for (candidate, quantity) in cards {
            let row = try InventoryCard(card: candidate, quantity: quantity)
            context.insert(row)
            result.cards.append(row)
        }
        return result
    }

    private func fixture() throws -> Fixture {
        let container = try container(), context = container.mainContext
        context.autosaveEnabled = false
        let disk = Disk(), store = budgetStore(disk)
        let showID = try store.create(name: "Synthetic show", startingCents: 30_000)
        let list = try list([(card(), 2)], context: context)
        try context.save()
        return .init(container: container, context: context, disk: disk,
            store: store, showID: showID, list: list)
    }

    func testOwnedListAddsStockWithoutCashAndCannotAlsoBecomeAPurchase() throws {
        let fixture = try fixture()
        let originalShows = fixture.store.book.shows
        let originalListRows = fixture.list.orderedCards.map { ($0.id, $0.quantity, $0.data) }
        let result = try ShowOwnedInventoryListService.add(fixture.list, context: fixture.context, store: fixture.store)
        XCTAssertEqual(result.addedQuantity, 2)
        XCTAssertEqual(result.addedLots, 1)
        XCTAssertEqual(fixture.store.inventory.count, 1)
        XCTAssertEqual(fixture.store.inventory.first?.quantity, 2)
        XCTAssertNil(fixture.store.inventory.first?.remainingCostCents)
        XCTAssertEqual(fixture.store.book.shows, originalShows)
        XCTAssertTrue(fixture.store.transactions.isEmpty)
        XCTAssertEqual(ShowTransactionListService.outcomeTitle(for: fixture.list, store: fixture.store), "Added to Inventory")
        XCTAssertEqual(fixture.list.orderedCards.map(\.id), originalListRows.map { $0.0 })
        XCTAssertEqual(fixture.list.orderedCards.map(\.quantity), originalListRows.map { $0.1 })
        XCTAssertEqual(fixture.list.orderedCards.map(\.data), originalListRows.map { $0.2 })
        XCTAssertFalse(fixture.context.hasChanges)
        let writes = fixture.disk.writes
        XCTAssertEqual(try ShowOwnedInventoryListService.add(fixture.list, context: fixture.context, store: fixture.store).addedQuantity, 0)
        XCTAssertEqual(fixture.disk.writes, writes)
        assertRejected(try purchase(fixture.list), as: .alreadyInInventory, in: fixture)
    }

    func testOwnedListAddsOnlyNewRowsToTheChosenInventoryWithoutChangingCash() throws {
        let fixture = try fixture()
        let original = try XCTUnwrap(fixture.list.orderedCards.first)
        let shows = fixture.store.book.shows
        let first = try ShowOwnedInventoryListService.add(fixture.list, context: fixture.context,
            store: fixture.store, location: .binder)
        XCTAssertEqual(first.addedQuantity, 2)
        XCTAssertTrue(fixture.store.inventory(in: .topLoaders).isEmpty)
        let binderLot = try XCTUnwrap(fixture.store.inventory(in: .binder).first)
        XCTAssertEqual(binderLot.quantity, 2)

        try CardListService.add(original.snapshot, to: fixture.list, context: fixture.context)
        try fixture.context.save()
        let appended = try ShowOwnedInventoryListService.add(fixture.list, context: fixture.context,
            store: fixture.store, location: .topLoaders)
        XCTAssertEqual(appended.addedQuantity, 1)
        XCTAssertEqual(appended.alreadyAddedQuantity, 2)
        let writes = fixture.disk.writes
        XCTAssertEqual(try ShowOwnedInventoryListService.add(fixture.list, context: fixture.context,
            store: fixture.store, location: .binder).alreadyAddedQuantity, 3)
        XCTAssertEqual(fixture.disk.writes, writes)

        let reopened = budgetStore(fixture.disk)
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertEqual(reopened.inventory(in: .topLoaders).map(\.quantity), [1])
        XCTAssertEqual(reopened.inventory(in: .binder).map(\.id), [binderLot.id])
        XCTAssertEqual(reopened.inventory(in: .binder).map(\.quantity), [2])
        XCTAssertEqual(reopened.inventoryListAdditions.map(\.location), [.binder, .topLoaders])
        XCTAssertEqual(reopened.book.shows, shows)
        XCTAssertTrue(reopened.transactions.isEmpty)
    }

    func testReviewedListPostsOnlyNewCopiesToTheChosenNamedInventory() throws {
        let fixture = try fixture(), location = ShowInventoryLocation.website(71)
        let row = try XCTUnwrap(fixture.list.orderedCards.first)
        row.inventoryLocation = .binder
        try fixture.context.save()
        let shows = fixture.store.book.shows
        let stale = try ShowOwnedInventoryListService.review(fixture.list, to: location, store: fixture.store)
        row.quantity = 3
        try fixture.context.save()
        XCTAssertThrowsError(try ShowOwnedInventoryListService.add(fixture.list, context: fixture.context,
            store: fixture.store, location: location, review: stale)) {
            XCTAssertEqual($0 as? ShowTransactionListFailure, .sourceChanged)
        }
        XCTAssertTrue(fixture.store.inventory.isEmpty)

        let review = try ShowOwnedInventoryListService.review(fixture.list, to: location, store: fixture.store)
        XCTAssertEqual(review.quantity, 3)
        let first = try ShowOwnedInventoryListService.add(fixture.list, context: fixture.context,
            store: fixture.store, location: location, review: review)
        XCTAssertEqual(first.addedQuantity, 3)
        XCTAssertEqual(fixture.store.inventory(in: location).map(\.quantity), [3])
        XCTAssertTrue(fixture.store.inventory(in: .binder).isEmpty)
        XCTAssertEqual(fixture.store.inventoryListAdditions.last?.listID, fixture.list.id)
        XCTAssertEqual(row.inventoryLocation, .binder)
        XCTAssertEqual(fixture.store.book.shows, shows)
        XCTAssertTrue(fixture.store.transactions.isEmpty)
        let writes = fixture.disk.writes
        let repeated = try ShowOwnedInventoryListService.add(fixture.list, context: fixture.context,
            store: fixture.store, location: location, review: review)
        XCTAssertEqual(repeated.addedQuantity, 0)
        XCTAssertEqual(repeated.alreadyAddedQuantity, 3)
        XCTAssertEqual(fixture.disk.writes, writes)
    }

    func testClearedListCanBeRestoredOncePerClearWithoutRestoringSoldOrMovedCopies() throws {
        let fixture = try fixture(), store = fixture.store
        let selected = ShowInventoryLocation.website(81), other = ShowInventoryLocation.website(82)
        let row = try XCTUnwrap(fixture.list.orderedCards.first)
        row.quantity = 5
        try fixture.context.save()
        let first = try ShowOwnedInventoryListService.review(fixture.list, to: selected, store: store)
        XCTAssertEqual(try ShowOwnedInventoryListService.add(fixture.list, context: fixture.context,
            store: store, location: selected, review: first).addedQuantity, 5)
        XCTAssertThrowsError(try ShowOwnedInventoryListService.review(fixture.list, to: selected, store: store)) {
            XCTAssertEqual($0 as? ShowTransactionListFailure, .alreadyInInventory)
        }

        let lotID = try XCTUnwrap(store.inventory(in: selected).first?.id)
        try store.moveInventory(itemID: lotID, quantity: 2, from: selected, to: other)
        _ = try store.recordTransaction(.init(kind: .sale, outgoing: [.init(inventoryID: lotID, quantity: 1)],
            saleReceivedCents: 100, location: selected), showID: fixture.showID)
        try store.clearInventory(in: selected)
        let restore = try ShowOwnedInventoryListService.review(fixture.list, to: selected, store: store)
        XCTAssertTrue(restore.newRows.isEmpty)
        XCTAssertEqual(restore.clearedRows.map(\.quantity), [2])
        XCTAssertEqual(restore.clearedRows.map(\.card), [row.snapshot])
        XCTAssertThrowsError(try ShowOwnedInventoryListService.review(fixture.list, to: other, store: store))

        fixture.disk.failAfterPersist = true
        XCTAssertThrowsError(try ShowOwnedInventoryListService.add(fixture.list, context: fixture.context,
            store: store, location: selected, review: restore))
        fixture.disk.failAfterPersist = false
        let writes = fixture.disk.writes
        let reopened = budgetStore(fixture.disk)
        let retry = try ShowOwnedInventoryListService.add(fixture.list, context: fixture.context,
            store: reopened, location: selected, review: restore)
        XCTAssertEqual(retry.addedQuantity, 0)
        XCTAssertEqual(retry.alreadyAddedQuantity, 2)
        XCTAssertEqual(fixture.disk.writes, writes)
        XCTAssertThrowsError(try ShowOwnedInventoryListService.review(fixture.list, to: selected, store: reopened))
        XCTAssertEqual(reopened.availableInventory(forSource: .list(fixture.list.id), location: selected).map(\.quantity), [2])
        XCTAssertEqual(reopened.availableInventory(forSource: .list(fixture.list.id), location: other).map(\.quantity), [2])

        try reopened.clearInventory(in: selected)
        let restoreAgain = try ShowOwnedInventoryListService.review(fixture.list, to: selected, store: reopened)
        XCTAssertNotEqual(restoreAgain.clearedRows.map(\.id), restore.clearedRows.map(\.id))
        XCTAssertEqual(try ShowOwnedInventoryListService.add(fixture.list, context: fixture.context,
            store: reopened, location: selected, review: restoreAgain).addedQuantity, 2)
        XCTAssertEqual(reopened.inventory(in: selected).map(\.quantity), [2])
        XCTAssertEqual(reopened.inventory(in: other).map(\.quantity), [2])
        XCTAssertEqual(reopened.transactions.count, 1)
        XCTAssertEqual(row.quantity, 5)
    }

    func testWebsiteUpdateInvalidatesAnEarlierClearedListReview() throws {
        let fixture = try fixture(), scope = ShowInventoryLocation.website(91)
        let first = try ShowOwnedInventoryListService.review(fixture.list, to: scope, store: fixture.store)
        _ = try ShowOwnedInventoryListService.add(fixture.list, context: fixture.context,
            store: fixture.store, location: scope, review: first)
        try fixture.store.clearInventory(in: scope)
        let restore = try ShowOwnedInventoryListService.review(fixture.list, to: scope, store: fixture.store)
        XCTAssertEqual(restore.clearedRows.map(\.quantity), [2])

        try fixture.store.reconcileInventory([.init(sourceInventoryID: 1, card: first.newRows[0].card, quantity: 2)],
            sourceLocationID: 91, snapshotID: Data("fresh".utf8), scope: scope)
        XCTAssertThrowsError(try ShowOwnedInventoryListService.add(fixture.list, context: fixture.context,
            store: fixture.store, location: scope, review: restore)) {
            XCTAssertEqual($0 as? ShowTransactionListFailure, .sourceChanged)
        }
        XCTAssertEqual(fixture.store.inventory(in: scope).map(\.quantity), [2])
    }

    func testManualInventoryPostRetriesOnceAndRefusesAnExcludedDestination() throws {
        let fixture = try fixture()
        let suite = "ShowManualInventoryAddition-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let locations = ShowWebsiteLocations(defaults: defaults)
        let selected = CardShowInventoryLocation(id: 72, name: "Display cabinet")
        try locations.setIncluded(true, destination: selected, store: fixture.store)
        let scope = ShowInventoryLocation.website(selected.id)
        let destination = ShowInventoryAddDestination(scope, websiteLocations: locations)
        var manualCard = card("p:100", price: nil)
        manualCard.identity.condition = "Lightly Played"
        let draft = ShowManualInventoryAddition()
        let shows = fixture.store.book.shows
        fixture.disk.failAfterPersist = true
        XCTAssertThrowsError(try draft.post(manualCard, quantity: 4, store: fixture.store,
            destination: destination, websiteLocations: locations))
        fixture.disk.failAfterPersist = false
        let writes = fixture.disk.writes
        let retry = try draft.post(manualCard, quantity: 4, store: fixture.store,
            destination: destination, websiteLocations: locations)
        XCTAssertEqual(retry.addedQuantity, 0)
        XCTAssertEqual(retry.alreadyAddedQuantity, 4)
        XCTAssertEqual(fixture.disk.writes, writes)
        let lot = try XCTUnwrap(fixture.store.inventory(in: scope).first)
        XCTAssertEqual(lot.card, manualCard)
        XCTAssertEqual(lot.quantity, 4)
        XCTAssertNil(lot.remainingCostCents)
        XCTAssertEqual(fixture.store.book.shows, shows)
        XCTAssertTrue(fixture.store.transactions.isEmpty)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<CardList>()), 1)

        try locations.setIncluded(false, destination: selected, store: fixture.store)
        XCTAssertThrowsError(try ShowManualInventoryAddition().post(manualCard, quantity: 1, store: fixture.store,
            destination: destination, websiteLocations: locations)) {
            XCTAssertEqual($0 as? ShowInventoryAddFailure, .destinationUnavailable)
        }
        XCTAssertEqual(fixture.store.inventory(in: scope).map(\.quantity), [4])
        XCTAssertEqual(fixture.disk.writes, writes)
    }

    func testBinderTradeAndUndoKeepIdenticalTopLoaderStockOutOfCheckout() throws {
        let fixture = try fixture(), stock = card("p:73", price: 12)
        try fixture.store.addOwnedInventory(listID: UUID(), listName: "Top Loaders", rows: [.init(card: stock, quantity: 3)])
        try fixture.store.addOwnedInventory(listID: UUID(), listName: "Binder", rows: [.init(card: stock, quantity: 2)], location: .binder)
        let top = try XCTUnwrap(fixture.store.inventory(in: .topLoaders).first)
        let binder = try XCTUnwrap(fixture.store.inventory(in: .binder).first)
        try fixture.store.setInventoryCost(itemID: binder.id, totalCostCents: 900)
        try fixture.store.moveInventory(itemID: binder.id, quantity: 1, from: .binder, to: .topLoaders)
        let before = fixture.store.book, bytes = fixture.disk.data
        let incoming = try ShowTransactionListService.incomingCards(for: fixture.list)
        var draft = ShowTransactionDraft(kind: .trade, incomingListID: fixture.list.id, incomingListName: fixture.list.name,
            incoming: incoming, outgoing: [.init(inventoryID: top.id, quantity: 1)], incomingValueCents: 1_200,
            outgoingValueCents: 1_200, location: .binder)
        XCTAssertThrowsError(try ShowTransactionListService.record(draft, showID: fixture.showID,
            context: fixture.context, store: fixture.store)) {
            XCTAssertEqual($0 as? ShowTransactionFailure, .insufficientStock)
        }
        draft.outgoing = [.init(inventoryID: binder.id, quantity: 2)]
        XCTAssertThrowsError(try ShowTransactionListService.record(draft, showID: fixture.showID,
            context: fixture.context, store: fixture.store)) {
            XCTAssertEqual($0 as? ShowTransactionFailure, .insufficientStock)
        }
        XCTAssertEqual(fixture.store.book, before)
        XCTAssertEqual(fixture.disk.data, bytes)

        draft.outgoing = [.init(inventoryID: binder.id, quantity: 1)]
        let receipt = try ShowTransactionListService.record(draft, showID: fixture.showID, context: fixture.context, store: fixture.store)
        XCTAssertEqual(receipt.draft.location, .binder)
        XCTAssertEqual(receipt.outgoing.map(\.inventoryID), [binder.id])
        XCTAssertEqual(receipt.accounting?.outgoing.first?.totalCostCents, 450)
        XCTAssertEqual(receipt.accounting?.incoming.first?.totalCostCents, 450)
        XCTAssertEqual(fixture.store.inventory(in: .topLoaders).first { $0.id == top.id }, top)
        XCTAssertEqual(fixture.store.inventory(in: .topLoaders).first { $0.id == binder.id }?.quantity, 1)
        XCTAssertEqual(fixture.store.inventory(in: .binder).map(\.id), receipt.incoming.map(\.inventoryID))
        XCTAssertEqual(try XCTUnwrap(fixture.store.activeShow).totals().availableCents, 30_000)

        let reopened = budgetStore(fixture.disk)
        XCTAssertEqual(reopened.transactions.first?.draft.location, .binder)
        try reopened.undoTransaction(receipt.id)
        XCTAssertEqual(reopened.inventory(in: .topLoaders).first { $0.id == top.id }, top)
        XCTAssertEqual(reopened.inventory(in: .topLoaders).first { $0.id == binder.id }?.quantity, 1)
        XCTAssertEqual(reopened.inventory(in: .binder).map(\.id), [binder.id])
        XCTAssertEqual(reopened.inventory(in: .binder).map(\.quantity), [1])
        XCTAssertEqual(reopened.inventory.first { $0.id == binder.id }?.remainingCostCents, 900)
    }

    func testBinderPurchaseAddsOnlyToBinderAndUsesTheSharedShowBudget() throws {
        let fixture = try fixture()
        var draft = try purchase(fixture.list)
        draft.location = .binder
        let receipt = try ShowTransactionListService.record(draft, showID: fixture.showID, context: fixture.context, store: fixture.store)

        XCTAssertEqual(receipt.draft.location, .binder)
        XCTAssertEqual(receipt.paidCents, 14_000)
        XCTAssertTrue(fixture.store.inventory(in: .topLoaders).isEmpty)
        XCTAssertEqual(fixture.store.inventory(in: .binder).map(\.quantity), [2])
        XCTAssertEqual(fixture.store.inventory(in: .binder).map(\.id), receipt.incoming.map(\.inventoryID))
        XCTAssertEqual(try XCTUnwrap(fixture.store.activeShow).totals().availableCents, 16_000)
    }

    func testPurchaseUsesScanDestinationsForIdenticalCardsAndUndoRestoresCash() throws {
        let fixture = try fixture()
        let first = try XCTUnwrap(fixture.list.cards.first)
        first.inventoryLocation = .topLoaders
        let other = try InventoryCard(card: first.snapshot, inventoryLocation: .binder)
        fixture.context.insert(other)
        fixture.list.cards.append(other)
        try fixture.context.save()
        var draft = try purchase(fixture.list)
        draft.location = .binder
        draft.incoming = try ShowTransactionListService.costedIncomingCards(for: fixture.list, kind: .purchase,
            context: fixture.context)
        let receipt = try ShowTransactionListService.record(draft, showID: fixture.showID,
            context: fixture.context, store: fixture.store)
        let reopened = budgetStore(fixture.disk)
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertEqual(reopened.inventory(in: .topLoaders).map(\.quantity), [2])
        XCTAssertEqual(reopened.inventory(in: .binder).map(\.quantity), [1])
        XCTAssertEqual(reopened.transactions.first?.draft.incoming, receipt.draft.incoming)
        XCTAssertEqual(try XCTUnwrap(reopened.activeShow).totals().availableCents, 16_000)
        try reopened.undoTransaction(receipt.id)
        let undone = budgetStore(fixture.disk)
        XCTAssertTrue(undone.isLoaded)
        XCTAssertTrue(undone.inventory(in: .binder).isEmpty)
        XCTAssertTrue(undone.inventory(in: .topLoaders).isEmpty)
        XCTAssertEqual(try XCTUnwrap(undone.activeShow).totals().availableCents, 30_000)
    }

    func testChangedScanDestinationRequiresReviewBeforeRecordingAPurchase() throws {
        let fixture = try fixture()
        let row = try XCTUnwrap(fixture.list.cards.first)
        row.inventoryLocation = .topLoaders
        try fixture.context.save()
        let draft = try purchase(fixture.list)
        row.inventoryLocation = .binder
        try fixture.context.save()
        assertRejected(draft, as: .sourceChanged, in: fixture)
    }

    func testOwnedListRequiresSavedRowsAndRefusesAListAlreadyPurchased() throws {
        let fixture = try fixture()
        fixture.list.name = "Unsaved owned list"
        let before = fixture.store.book
        XCTAssertThrowsError(try ShowOwnedInventoryListService.add(fixture.list, context: fixture.context, store: fixture.store)) {
            XCTAssertEqual($0 as? ShowTransactionListFailure, .unsavedChanges)
        }
        XCTAssertEqual(fixture.store.book, before)
        try fixture.context.save()
        _ = try ShowTransactionListService.record(purchase(fixture.list), showID: fixture.showID,
            context: fixture.context, store: fixture.store)
        let purchased = fixture.store.book
        XCTAssertThrowsError(try ShowOwnedInventoryListService.add(fixture.list, context: fixture.context, store: fixture.store)) {
            XCTAssertEqual($0 as? ShowTransactionListFailure, .alreadyRecorded)
        }
        XCTAssertEqual(fixture.store.book, purchased)
    }

    private func purchase(_ list: CardList) throws -> ShowTransactionDraft {
        .init(kind: .purchase, incomingListID: list.id, incomingListName: list.name,
            incoming: try ShowTransactionListService.incomingCards(for: list), incomingValueCents: 14_000)
    }

    private func assertRejected(_ draft: ShowTransactionDraft, as expected: ShowTransactionListFailure,
                                in fixture: Fixture, reviewed: ShowTransactionListService.IncomingSnapshot? = nil,
                                file: StaticString = #filePath, line: UInt = #line) {
        let before = fixture.store.book, data = fixture.disk.data, writes = fixture.disk.writes
        XCTAssertThrowsError(try ShowTransactionListService.record(draft, showID: fixture.showID,
            context: fixture.context, store: fixture.store, reviewed: reviewed), file: file, line: line) {
                XCTAssertEqual($0 as? ShowTransactionListFailure, expected, file: file, line: line)
            }
        XCTAssertEqual(fixture.store.book, before, file: file, line: line)
        XCTAssertEqual(fixture.disk.data, data, file: file, line: line)
        XCTAssertEqual(fixture.disk.writes, writes, file: file, line: line)
    }

    func testUnsetSessionRatesSuggestSeventyPercentCashAndEightyPercentTrade() throws {
        let fixture = try fixture()
        let session = ScanSession(listName: fixture.list.name)
        session.listID = fixture.list.id
        fixture.context.insert(session)
        try fixture.context.save()

        XCTAssertEqual(try ShowTransactionListService.defaultIncomingValue(for: fixture.list,
            kind: .purchase, context: fixture.context), 14_000)
        for kind in [ShowTransactionKind.trade, .tradePayCustomer, .tradeReceiveCash] {
            XCTAssertEqual(try ShowTransactionListService.defaultIncomingValue(for: fixture.list,
                kind: kind, context: fixture.context), 16_000)
        }
        XCTAssertEqual(fixture.list.knownValue, 200)
        XCTAssertTrue(fixture.store.transactions.isEmpty)
    }

    func testLatestMatchingSessionAndPerCardOverridesDetermineSuggestions() throws {
        let fixture = try fixture()
        let overridden = try XCTUnwrap(fixture.list.cards.first)
        overridden.cashOverrideText = "55"
        overridden.tradeOverrideText = "85"
        let other = try InventoryCard(card: card("other", price: 20), quantity: 3)
        fixture.context.insert(other)
        fixture.list.cards.append(other)
        for (offset, listID, rates) in [
            (-100.0, fixture.list.id, OfferRates(cash: 10, trade: 20, maximum: 30)),
            (0.0, fixture.list.id, OfferRates(cash: 50, trade: 90, maximum: 75)),
            (100.0, UUID(), OfferRates(cash: 100, trade: 100, maximum: 100))
        ] {
            let session = ScanSession(listName: "Synthetic session")
            session.listID = listID
            session.startedAt = fixture.disk.now.addingTimeInterval(offset)
            session.setRates(rates)
            fixture.context.insert(session)
        }
        try fixture.context.save()

        XCTAssertEqual(try ShowTransactionListService.defaultIncomingValue(for: fixture.list,
            kind: .purchase, context: fixture.context), 14_000)
        XCTAssertEqual(try ShowTransactionListService.defaultIncomingValue(for: fixture.list,
            kind: .trade, context: fixture.context), 22_400)
        XCTAssertEqual(overridden.snapshot.marketPrice, 100)
        XCTAssertEqual(other.snapshot.marketPrice, 20)
    }

    func testUnpricedLotHasNoSuggestedAmountWhileKnownZeroIsZero() throws {
        let container = try container(), context = container.mainContext
        context.autosaveEnabled = false
        let mixed = try list([(card("priced", price: 10), 1), (card("unknown", price: nil), 2)], context: context)
        let zero = try list([(card("zero", price: 0), 3)], name: "Known zero", context: context)
        try context.save()

        for kind in [ShowTransactionKind.purchase, .trade] {
            XCTAssertNil(try ShowTransactionListService.defaultIncomingValue(for: mixed, kind: kind, context: context))
            XCTAssertEqual(try ShowTransactionListService.defaultIncomingValue(for: zero, kind: kind, context: context), 0)
        }
        XCTAssertEqual(mixed.knownValue, 10)
        XCTAssertEqual(mixed.unpricedQuantity, 2)
        XCTAssertEqual(zero.unpricedQuantity, 0)
    }

    func testDirtyContextMissingSourceAndChangedSourceCannotMoveCashOrStock() throws {
        let fixture = try fixture(), draft = try purchase(fixture.list)
        fixture.list.name = "Unsaved rename"
        assertRejected(draft, as: .unsavedChanges, in: fixture)
        fixture.context.rollback()

        var missingID = draft
        missingID.incomingListID = nil
        missingID.incomingListName = nil
        assertRejected(missingID, as: .listUnavailable, in: fixture)
        var missingList = draft
        missingList.incomingListID = UUID()
        assertRejected(missingList, as: .listUnavailable, in: fixture)

        let row = try XCTUnwrap(fixture.list.cards.first)
        row.quantity += 1
        try fixture.context.save()
        assertRejected(draft, as: .sourceChanged, in: fixture)
        row.quantity -= 1
        fixture.list.name = "Saved rename"
        try fixture.context.save()
        assertRejected(draft, as: .sourceChanged, in: fixture)
        XCTAssertTrue(fixture.store.inventory.isEmpty)
        XCTAssertTrue(fixture.store.activeShow?.entries.isEmpty == true)
    }

    func testCorruptOutcomeFailsClosedButExplicitNothingHappenedAllowsPurchase() throws {
        let fixture = try fixture(), draft = try purchase(fixture.list)
        fixture.list.transactionOutcomeData = Data("invalid synthetic outcome".utf8)
        try fixture.context.save()
        XCTAssertNil(fixture.list.outcomeRecord)
        assertRejected(draft, as: .alreadyRecorded, in: fixture)

        let outcome = try JSONEncoder().encode(ListOutcomeRecord(kind: .nothingHappened, recordedAt: fixture.disk.now))
        fixture.list.transactionOutcomeData = outcome
        try fixture.context.save()
        let receipt = try ShowTransactionListService.record(draft, showID: fixture.showID,
            context: fixture.context, store: fixture.store)
        XCTAssertEqual(receipt.paidCents, 14_000)
        XCTAssertEqual(fixture.store.inventory.map(\.quantity), [2])
        XCTAssertEqual(fixture.store.activeShow?.entries.count, 1)
        XCTAssertEqual(fixture.list.transactionOutcomeData, outcome)
        XCTAssertEqual(fixture.list.quantity, 2)
        XCTAssertFalse(fixture.context.hasChanges)
    }

    func testCommittedRetryAfterSourceDeletionReturnsReceiptWithoutSecondCashOrStock() throws {
        let fixture = try fixture(), draft = try purchase(fixture.list)
        let original = try ShowTransactionListService.record(draft, showID: fixture.showID,
            context: fixture.context, store: fixture.store)
        fixture.context.delete(fixture.list)
        try fixture.context.save()
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<CardList>()), 0)
        let committed = fixture.store.book, writes = fixture.disk.writes

        let retried = try ShowTransactionListService.record(draft, showID: fixture.showID,
            context: fixture.context, store: fixture.store)
        XCTAssertEqual(retried, original)
        XCTAssertEqual(fixture.store.book, committed)
        XCTAssertEqual(fixture.disk.writes, writes)
        XCTAssertEqual(fixture.store.activeShow?.entries.count, 1)
        XCTAssertEqual(budgetStore(fixture.disk).book, committed)
    }

    func testEditingListRefreshesCardsNameQuantitiesAndCalculatedOfferBeforeRecording() throws {
        let fixture = try fixture()
        let session = ScanSession(listName: fixture.list.name)
        session.listID = fixture.list.id; session.setRates(.init(cash: 70, trade: 80, maximum: 75))
        fixture.context.insert(session); try fixture.context.save()
        let before = try ShowTransactionListService.incomingSnapshot(for: fixture.list, kind: .trade, context: fixture.context)
        XCTAssertEqual(before.defaultValueCents, 16_000)
        fixture.list.name = "Edited list"
        let row = try XCTUnwrap(fixture.list.cards.first)
        row.quantity = 3
        var changed = row.snapshot
        changed.identity.condition = "Lightly Played"; changed.marketPrice = 50
        try row.update(changed)
        try fixture.context.save()
        let after = try ShowTransactionListService.incomingSnapshot(for: fixture.list, kind: .trade, context: fixture.context)
        XCTAssertEqual(after.name, "Edited list"); XCTAssertEqual(after.cards.first?.quantity, 3)
        XCTAssertEqual(after.cards.first?.card.identity.condition, "Lightly Played")
        XCTAssertEqual(after.defaultValueCents, 12_000)
        XCTAssertNotEqual(before, after)
        XCTAssertTrue(fixture.store.transactions.isEmpty)
        XCTAssertTrue(fixture.store.inventory.isEmpty)
        XCTAssertEqual(try XCTUnwrap(fixture.store.activeShow).totals().availableCents, 30_000)
    }

    func testConsumedIncomingListCannotBeRecordedAgainWithANewOperationID() throws {
        let fixture = try fixture(), draft = try purchase(fixture.list)
        _ = try ShowTransactionListService.record(draft, showID: fixture.showID,
            context: fixture.context, store: fixture.store)
        var second = draft
        second.id = UUID()
        assertRejected(second, as: .alreadyRecorded, in: fixture)
        XCTAssertEqual(fixture.store.transactions.count, 1)
        XCTAssertEqual(fixture.list.quantity, 2)
        XCTAssertNil(fixture.list.transactionOutcomeData)
        XCTAssertEqual(ShowTransactionListService.outcomeTitle(for: fixture.list, store: fixture.store), "Purchase")
    }

    func testBridgeFreshImportReplacesWorkingQuantitiesAndSourceDeletionKeepsCommittedHistory() throws {
        let fixture = try fixture()
        let first = CardShowInventorySnapshot(location: .init(id: 9, name: "Card Show"),
            rows: [.init(inventoryID: 10, card: card("source"), quantity: 2)], fetchedAt: fixture.disk.now)
        let imported = try CardShowInventoryService.apply(first, context: fixture.context)
        try fixture.context.save()
        try ShowInventoryBridge.seedFromImportedList(context: fixture.context, store: fixture.store)
        let sourceID = try XCTUnwrap(fixture.store.inventory.first?.id)
        let sale = ShowTransactionDraft(kind: .sale, outgoing: [.init(inventoryID: sourceID, quantity: 2)],
            outgoingValueCents: 20_000, saleReceivedCents: 20_000)
        _ = try ShowTransactionListService.record(sale, showID: fixture.showID,
            context: fixture.context, store: fixture.store)
        let purchase = try ShowTransactionListService.record(purchase(fixture.list), showID: fixture.showID,
            context: fixture.context, store: fixture.store)
        let purchasedID = try XCTUnwrap(purchase.incoming.first?.inventoryID)
        let receipts = fixture.store.transactions
        let cash = try XCTUnwrap(fixture.store.activeShow).totals()

        let refreshed = CardShowInventorySnapshot(location: first.location, rows: [
            .init(inventoryID: 10, card: card("source", price: 200), quantity: 8),
            .init(inventoryID: 20, card: card("new-remote"), quantity: 4)
        ], fetchedAt: fixture.disk.now.addingTimeInterval(60))
        try CardShowInventoryService.apply(refreshed, context: fixture.context, workingImportMode: .replace)
        try fixture.context.save()
        XCTAssertEqual(imported.quantity, 12)
        try ShowInventoryBridge.seedFromImportedList(context: fixture.context, store: fixture.store)
        XCTAssertEqual(fixture.store.inventory.reduce(0) { $0 + $1.quantity }, 12)
        XCTAssertEqual(fixture.store.inventory.first { $0.id == sourceID }?.quantity, 0)
        XCTAssertEqual(fixture.store.inventory.first { $0.id == purchasedID }?.quantity, 0)
        XCTAssertEqual(fixture.store.inventory.filter { $0.card.identity.productID == "source" }.reduce(0) { $0 + $1.quantity }, 8)
        XCTAssertEqual(fixture.store.inventory.filter { $0.card.identity.productID == "new-remote" }.reduce(0) { $0 + $1.quantity }, 4)
        XCTAssertEqual(fixture.store.transactions, receipts)
        XCTAssertEqual(try XCTUnwrap(fixture.store.activeShow).totals(), cash)
        XCTAssertEqual(imported.cardShowInventory?.pendingWorkingSync, false)
        let committed = fixture.store.book, writes = fixture.disk.writes

        fixture.context.delete(imported)
        try fixture.context.save()
        try ShowInventoryBridge.seedFromImportedList(context: fixture.context, store: fixture.store)
        XCTAssertEqual(fixture.store.book, committed)
        XCTAssertEqual(fixture.disk.writes, writes)
        XCTAssertEqual(fixture.store.inventorySourceLocationID, 9)
        XCTAssertEqual(budgetStore(fixture.disk).book, committed)
    }

    func testListCheckoutUsesFrozenMarketForWeightsAndNewReceiptWithoutEditingSource() throws {
        let fixture = try fixture()
        let first = try XCTUnwrap(fixture.list.cards.first)
        let other = try InventoryCard(card: card("other", price: 20), quantity: 3)
        other.cashOverrideText = "5"; other.tradeOverrideText = "7"
        fixture.context.insert(other); fixture.list.cards.append(other)
        let session = ScanSession(listName: fixture.list.name)
        session.listID = fixture.list.id; session.setRates(.init(cash: 50, trade: 80, maximum: 75))
        fixture.context.insert(session); try fixture.context.save()
        let saved = fixture.list.orderedCards.map(\.data)
        let market = ListMarketSnapshot(rows: [
            first.id: .init(original: first.snapshot, price: 12, metadata: nil),
            other.id: .init(original: other.snapshot, price: 10, metadata: nil)
        ])
        let review = try ShowTransactionListService.incomingSnapshot(for: fixture.list, kind: .purchase,
            context: fixture.context, listMarket: market)
        XCTAssertEqual(ShowSaleMath.incomingMarketTotal(review.cards), 54)
        XCTAssertEqual(review.defaultValueCents, 2_700)
        XCTAssertEqual(review.cards.compactMap(\.costWeightCents).sorted(), [1_200, 1_500])
        let trade = try ShowTransactionListService.incomingSnapshot(for: fixture.list, kind: .trade,
            context: fixture.context, listMarket: market)
        XCTAssertEqual(trade.defaultValueCents, 4_020)
        XCTAssertEqual(trade.cards.compactMap(\.costWeightCents).sorted(), [1_920, 2_100])

        let draft = ShowTransactionDraft(kind: .purchase, incomingListID: fixture.list.id,
            incomingListName: fixture.list.name, incoming: review.cards, incomingValueCents: 1_800)
        let receipt = try ShowTransactionListService.record(draft, showID: fixture.showID,
            context: fixture.context, store: fixture.store, reviewed: review)
        XCTAssertEqual(receipt.paidCents, 1_800)
        XCTAssertEqual(receipt.accounting?.incoming.compactMap(\.totalCostCents).sorted(), [800, 1_000])
        XCTAssertEqual(receipt.incoming.map(\.card), review.cards.map(\.card))
        XCTAssertEqual(fixture.list.orderedCards.map(\.data), saved)
        XCTAssertEqual(fixture.list.knownValue, 260)
        XCTAssertFalse(fixture.context.hasChanges)
        XCTAssertEqual(try ShowTransactionListService.record(draft, showID: fixture.showID,
            context: fixture.context, store: fixture.store), receipt)
        XCTAssertEqual(fixture.store.transactions.count, 1)
    }

    func testMarketCheckoutRejectsAlteredDraftAndChangesToTheOriginalSource() throws {
        let fixture = try fixture()
        let row = try XCTUnwrap(fixture.list.cards.first)
        let market = ListMarketSnapshot(rows: [row.id: .init(original: row.snapshot, price: 12, metadata: nil)])
        let review = try ShowTransactionListService.incomingSnapshot(for: fixture.list, kind: .purchase,
            context: fixture.context, listMarket: market)
        let draft = ShowTransactionDraft(kind: .purchase, incomingListID: fixture.list.id,
            incomingListName: fixture.list.name, incoming: review.cards, incomingValueCents: 1_400)
        assertRejected(draft, as: .sourceChanged, in: fixture)
        var altered = draft
        altered.incoming[0].card.marketPrice = 555
        assertRejected(altered, as: .sourceChanged, in: fixture, reviewed: review)
        altered = draft
        altered.incoming[0].card.identity.condition = "Damaged"
        assertRejected(altered, as: .sourceChanged, in: fixture, reviewed: review)
        altered = draft
        altered.incoming[0].costWeightCents = 5
        assertRejected(altered, as: .sourceChanged, in: fixture, reviewed: review)

        // Even an edit that makes the saved card equal to the projected
        // card invalidates the exact source that the seller reviewed.
        try row.update(review.cards[0].card); try fixture.context.save()
        assertRejected(draft, as: .sourceChanged, in: fixture, reviewed: review)
    }

    func testListMarketMissingPriceNeverSuggestsACompleteOfferOrRepricesAnotherCondition() throws {
        let fixture = try fixture()
        let row = try XCTUnwrap(fixture.list.cards.first)
        let market = ListMarketSnapshot(rows: [row.id: .init(original: row.snapshot, price: nil, metadata: nil)])
        let review = try ShowTransactionListService.incomingSnapshot(for: fixture.list, kind: .purchase,
            context: fixture.context, listMarket: market)
        XCTAssertNil(review.defaultValueCents)
        XCTAssertNil(review.cards.first?.costWeightCents)
        XCTAssertNil(ShowSaleMath.incomingMarketTotal(review.cards))
        var changed = row.snapshot
        changed.identity.condition = "Lightly Played"; changed.marketPrice = 8
        try row.update(changed); try fixture.context.save()
        let next = try ShowTransactionListService.incomingSnapshot(for: fixture.list, kind: .purchase,
            context: fixture.context, listMarket: market)
        XCTAssertEqual(next.cards.first?.card, changed)
        XCTAssertEqual(ShowSaleMath.incomingMarketTotal(next.cards), 16)
    }

    func testIncomingCostWeightsRespectOfferOverridesAndNegotiatedPaymentWithoutEditingSource() throws {
        let fixture = try fixture()
        let first = try XCTUnwrap(fixture.list.cards.first)
        first.cashOverrideText = "55"; first.tradeOverrideText = "85"
        let other = try InventoryCard(card: card("weighted", price: 20), quantity: 3)
        fixture.context.insert(other); fixture.list.cards.append(other)
        let session = ScanSession(listName: fixture.list.name)
        session.listID = fixture.list.id; session.setRates(.init(cash: 50, trade: 90, maximum: 75))
        fixture.context.insert(session); try fixture.context.save()
        let source = fixture.list.orderedCards.map(\.snapshot)
        let snapshot = try ShowTransactionListService.incomingSnapshot(for: fixture.list, kind: .purchase, context: fixture.context)
        let weights = Dictionary(uniqueKeysWithValues: snapshot.cards.map { ($0.id, $0.costWeightCents) })
        XCTAssertEqual(weights[first.id]!, 11_000)
        XCTAssertEqual(weights[other.id]!, 3_000)
        let draft = ShowTransactionDraft(kind: .purchase, incomingListID: fixture.list.id,
            incomingListName: fixture.list.name, incoming: snapshot.cards, incomingValueCents: 7_000)
        let receipt = try ShowTransactionListService.record(draft, showID: fixture.showID,
            context: fixture.context, store: fixture.store)
        XCTAssertEqual(receipt.accounting?.incoming.map(\.totalCostCents).compactMap { $0 }.sorted(), [1_500, 5_500])
        XCTAssertEqual(fixture.list.orderedCards.map(\.snapshot), source)
        XCTAssertEqual(try XCTUnwrap(fixture.store.activeShow).totals().availableCents, 23_000)
        XCTAssertEqual(fixture.store.inventory.compactMap(\.remainingCostCents).reduce(0, +), 7_000)
    }

    func testReviewedIncomingCostsMayDifferFromOfferWeightsButCannotReplaceSourceCards() throws {
        let fixture = try fixture()
        let other = try InventoryCard(card: card("second", price: 25), quantity: 1)
        fixture.context.insert(other); fixture.list.cards.append(other); try fixture.context.save()
        var rows = try ShowTransactionListService.incomingSnapshot(for: fixture.list,
            kind: .purchase, context: fixture.context).cards
        rows[0].allocatedCostCents = 1_000
        rows[1].allocatedCostCents = 6_000
        var draft = ShowTransactionDraft(kind: .purchase, incomingListID: fixture.list.id,
            incomingListName: fixture.list.name, incoming: rows, incomingValueCents: 7_000)
        draft.incoming[0].card.identity.condition = "Damaged"
        assertRejected(draft, as: .sourceChanged, in: fixture)
        draft.incoming = rows
        let receipt = try ShowTransactionListService.record(draft, showID: fixture.showID,
            context: fixture.context, store: fixture.store)
        XCTAssertEqual(receipt.accounting?.incoming.map(\.totalCostCents), [1_000, 6_000])
        XCTAssertEqual(fixture.list.orderedCards.count, 2)
        XCTAssertFalse(fixture.context.hasChanges)
    }

    func testOneUnpricedIncomingLotKeepsActualCostAndSupportsLaterOfflineSaleProfit() throws {
        let fixture = try fixture()
        let row = try XCTUnwrap(fixture.list.cards.first)
        try row.update(card(price: nil)); try fixture.context.save()
        let snapshot = try ShowTransactionListService.incomingSnapshot(for: fixture.list,
            kind: .purchase, context: fixture.context)
        XCTAssertNil(snapshot.defaultValueCents); XCTAssertNil(snapshot.cards.first?.costWeightCents)
        let purchase = try ShowTransactionListService.record(.init(kind: .purchase,
            incomingListID: fixture.list.id, incomingListName: fixture.list.name,
            incoming: snapshot.cards, incomingValueCents: 1_400), showID: fixture.showID,
            context: fixture.context, store: fixture.store)
        let acquired = try XCTUnwrap(purchase.incoming.first)
        XCTAssertEqual(fixture.store.inventory.first?.remainingCostCents, 1_400)
        let sale = try ShowTransactionListService.record(.init(kind: .sale,
            outgoing: [.init(inventoryID: acquired.inventoryID, quantity: 1)], saleReceivedCents: 1_000),
            showID: fixture.showID, context: fixture.context, store: fixture.store)
        XCTAssertEqual(sale.totalCostCents, 700); XCTAssertEqual(sale.profitCents, 300)
        XCTAssertNil(sale.outgoing.first?.card.marketPrice)
        XCTAssertEqual(fixture.store.inventory.first?.remainingCostCents, 700)
    }

}
