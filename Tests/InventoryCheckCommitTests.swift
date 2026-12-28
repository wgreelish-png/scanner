import XCTest
@testable import CardShowScanner

@MainActor final class InventoryCheckCommitTests: XCTestCase {
    private final class Disk {
        var data: Data?
        var writes = 0
        var fail = false
        var failAfterWrite = false
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private func open(_ disk: Disk) -> ShowBudgetStore {
        ShowBudgetStore(read: { _ in disk.data }, write: { data, _ in
            disk.writes += 1
            if disk.fail { throw CocoaError(.fileWriteOutOfSpace) }
            disk.data = data
            if disk.failAfterWrite { throw CocoaError(.fileWriteUnknown) }
        }, now: { disk.now })
    }

    private func stock(_ disk: Disk) throws -> ShowBudgetStore {
        let store = open(disk)
        let card = CardCandidate(identity: .init(game: "Pokémon", productID: "p:1", printing: "Holofoil",
            condition: "Lightly Played"), name: "Blastoise", set: "Base Set 2", number: "002/130",
            marketPrice: 12, confidence: 100, printings: ["Holofoil"])
        try store.addOwnedInventory(listID: UUID(), listName: "Show stock",
            rows: [.init(card: card, quantity: 6), .init(card: card.withCondition("Near Mint"), quantity: 1)])
        return store
    }

    private func change(_ store: ShowBudgetStore, _ action: InventoryCheckAction,
                        from location: ShowInventoryLocation = .topLoaders, copies: Int = 1) throws -> InventoryCheckChange {
        let lot = try XCTUnwrap(store.inventory.first)
        return .init(lotID: lot.id, location: location, expected: lot.quantity(in: location),
                     version: store.labelStockVersion(for: lot.id, location: location).index, quantity: copies, action: action)
    }

    func testEndedShowSaleRemovalAndMoveOfSplitLotCommitOnceAndPreserveOtherCondition() throws {
        let disk = Disk(), store = try stock(disk)
        let original = try XCTUnwrap(store.inventory.first)
        let other = try XCTUnwrap(store.inventory.last)
        let shelf = ShowInventoryLocation.website(72)
        let locations: [ShowInventoryLocation] = [.topLoaders, .binder, shelf]
        let show = try store.create(name: "Saturday", startingCents: 0, startDate: disk.now, endDate: disk.now)
        try store.setInventoryCost(itemID: original.id, totalCostCents: 1_200)
        try store.moveInventory(itemID: original.id, quantity: 2, from: .topLoaders, to: .binder)
        try store.moveInventory(itemID: original.id, quantity: 2, from: .topLoaders, to: shelf)
        disk.now = disk.now.addingTimeInterval(172_800)
        XCTAssertFalse(store.canRecord(showID: show))
        let draft = ShowTransactionDraft(kind: .sale, outgoing: [.init(inventoryID: original.id, quantity: 1)],
                                         saleReceivedCents: 1_234)
        XCTAssertThrowsError(try store.recordTransaction(draft, showID: show)) {
            XCTAssertEqual($0 as? ShowBudgetStoreFailure, .outsideShowDates)
        }
        let changes = try [change(store, .move(.binder), from: shelf, copies: 2),
                           change(store, .remove, from: .binder), change(store, .sold)]
        let writes = disk.writes, id = UUID()
        try store.applyInventoryCheck(changes, id: id, showID: show, saleCents: 1_234, locations: locations)
        XCTAssertEqual(disk.writes, writes + 1)
        let reopened = open(disk)
        XCTAssertTrue(reopened.hasAppliedInventoryCheck(id))
        XCTAssertEqual(reopened.transactions.count, 1)
        let receipt = try XCTUnwrap(reopened.transactions.first)
        XCTAssertEqual(receipt.id, id)
        XCTAssertEqual(receipt.recordedAt, disk.now)
        XCTAssertEqual(receipt.showID, show)
        XCTAssertEqual(receipt.receivedCents, 1_234)
        XCTAssertEqual(receipt.profitCents, 1_034)
        XCTAssertEqual(receipt.outgoing.first?.card.identity.condition, "Lightly Played")
        XCTAssertEqual(reopened.activeShow?.entries.first?.grossReceivedCents, 1_234)
        XCTAssertFalse(reopened.canRecord(showID: show))
        let after = try XCTUnwrap(reopened.inventory.first)
        XCTAssertEqual(after.id, original.id)
        XCTAssertEqual(after.card, original.card)
        XCTAssertEqual(after.acquiredByListAdditionID, original.acquiredByListAdditionID)
        XCTAssertEqual(after.quantity(in: .topLoaders), 1)
        XCTAssertEqual(after.quantity(in: .binder), 3)
        XCTAssertEqual(after.quantity(in: shelf), 0)
        XCTAssertEqual(after.remainingCostCents, 800)
        XCTAssertEqual(reopened.inventory.last, other)
        try reopened.undoTransaction(id)
        XCTAssertEqual(reopened.inventory.first?.quantity(in: .topLoaders), 2)
        XCTAssertEqual(reopened.inventory.first?.quantity(in: .binder), 3)
        XCTAssertTrue(reopened.hasAppliedInventoryCheck(id))
    }

    func testStaleCountAndSaleThenUndoInvalidateOriginalPhysicalCheck() throws {
        let disk = Disk(), store = try stock(disk)
        let show = try store.create(name: "Current", startingCents: 0)
        let missing = try change(store, .sold)
        let receipt = try store.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: missing.lotID, quantity: 1)], saleReceivedCents: 400), showID: show)
        XCTAssertThrowsError(try store.applyInventoryCheck([missing], id: UUID(), showID: show,
                                                         saleCents: 400, locations: [.topLoaders]))
        try store.undoTransaction(receipt.id)
        XCTAssertEqual(store.inventory.first?.quantity, missing.expected)
        let saved = disk.data
        XCTAssertThrowsError(try store.applyInventoryCheck([missing], id: UUID(), showID: show,
                                                         saleCents: 400, locations: [.topLoaders]))
        XCTAssertEqual(disk.data, saved)
        XCTAssertEqual(store.transactions.count, 1)
    }

    func testFailedThenAmbiguousWriteCannotPartiallyChargeOrReplay() throws {
        let disk = Disk(), store = try stock(disk)
        let show = try store.create(name: "Current", startingCents: 0)
        let lot = try XCTUnwrap(store.inventory.first)
        try store.moveInventory(itemID: lot.id, quantity: 2, from: .topLoaders, to: .binder)
        let changes = try [change(store, .sold), change(store, .sold, from: .binder)]
        let saved = disk.data, original = store.book, id = UUID()
        disk.fail = true
        XCTAssertThrowsError(try store.applyInventoryCheck(changes, id: id, showID: show, saleCents: 500,
                                                         locations: [.topLoaders, .binder]))
        XCTAssertEqual(store.book, original)
        XCTAssertEqual(disk.data, saved)
        XCTAssertFalse(store.hasAppliedInventoryCheck(id))
        disk.fail = false
        disk.failAfterWrite = true
        try store.applyInventoryCheck(changes, id: id, showID: show, saleCents: 500, locations: [.topLoaders, .binder])
        XCTAssertTrue(store.hasAppliedInventoryCheck(id))
        disk.failAfterWrite = false
        let reopened = open(disk), writes = disk.writes
        XCTAssertEqual(reopened.transactions.count, 1)
        XCTAssertEqual(reopened.transactions.first?.outgoing.count, 2)
        XCTAssertEqual(reopened.activeShow?.entries.first?.grossReceivedCents, 500)
        XCTAssertEqual(reopened.inventory.first?.quantity, 4)
        let refreshed = try change(reopened, .sold)
        XCTAssertThrowsError(try reopened.applyInventoryCheck([refreshed], id: id, showID: show, saleCents: 500,
                                                             locations: [.topLoaders, .binder]))
        XCTAssertEqual(disk.writes, writes)
    }

    func testRemovalAndMoveWithoutShowDoNotRecordMoney() throws {
        let disk = Disk(), store = try stock(disk)
        let move = UUID(), removal = UUID()
        try store.applyInventoryCheck([change(store, .move(.binder))], id: move,
            showID: nil, saleCents: nil, locations: [.topLoaders, .binder])
        try store.applyInventoryCheck([change(store, .remove)], id: removal,
            showID: nil, saleCents: nil, locations: [.topLoaders])
        let reopened = open(disk)
        XCTAssertTrue(reopened.hasAppliedInventoryCheck(move))
        XCTAssertTrue(reopened.hasAppliedInventoryCheck(removal))
        XCTAssertEqual(reopened.inventory.first?.quantity(in: .topLoaders), 4)
        XCTAssertEqual(reopened.inventory.first?.quantity(in: .binder), 1)
        XCTAssertTrue(reopened.transactions.isEmpty)
        XCTAssertTrue(reopened.visibleShows.isEmpty)
    }

    func testDuplicateUnresolvedExcludedFutureOrIncompleteChoicesNeverCommit() throws {
        let disk = Disk(), store = try stock(disk)
        let tomorrow = disk.now.addingTimeInterval(172_800)
        let future = try store.create(name: "Next", startingCents: 0, startDate: tomorrow, endDate: tomorrow)
        let deleted = try store.create(name: "Deleted", startingCents: 0)
        try store.deleteShow(showID: deleted)
        let show = try store.create(name: "Current", startingCents: 0)
        let sold = try change(store, .sold), remove = try change(store, .remove)
        let writes = disk.writes
        let invalidRows = try [[remove, remove], [change(store, .review)], [change(store, .move(.binder))],
                               [change(store, .move(.topLoaders))], [change(store, .remove, copies: 7)], []]
        for rows in invalidRows {
            XCTAssertThrowsError(try store.applyInventoryCheck(rows, id: UUID(), showID: nil,
                                                             saleCents: nil, locations: [.topLoaders]))
        }
        for candidate in [future, deleted] {
            XCTAssertThrowsError(try store.applyInventoryCheck([sold], id: UUID(), showID: candidate,
                                                             saleCents: 500, locations: [.topLoaders]))
        }
        XCTAssertThrowsError(try store.applyInventoryCheck([sold], id: UUID(), showID: show,
                                                         saleCents: nil, locations: [.topLoaders]))
        XCTAssertThrowsError(try store.applyInventoryCheck([sold], id: UUID(), showID: show,
                                                         saleCents: 0, locations: [.topLoaders]))
        XCTAssertThrowsError(try store.applyInventoryCheck([remove], id: UUID(), showID: show,
                                                         saleCents: 500, locations: [.topLoaders]))
        XCTAssertEqual(disk.writes, writes)
        XCTAssertTrue(store.transactions.isEmpty)
    }
}
