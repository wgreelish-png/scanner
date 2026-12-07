import XCTest
import SwiftData
@testable import CardShowScanner

@MainActor final class OwnedListInventoryTests: XCTestCase {
    private final class Disk {
        var data: Data?
        var writes = 0
        var fail = false
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private func store(_ disk: Disk) -> ShowBudgetStore {
        ShowBudgetStore(read: { _ in disk.data }, write: { bytes, _ in
            disk.writes += 1
            if disk.fail { throw CocoaError(.fileWriteOutOfSpace) }
            disk.data = bytes
        }, now: { disk.now })
    }

    private func card(_ product: String = "owned", price: Decimal? = 10,
                      condition: String = "Near Mint") -> CardCandidate {
        CardCandidate(identity: .init(game: "Pokémon", productID: product, skuID: "sku:" + product,
            printing: "Normal", condition: condition), name: "Owned " + product, set: "Owned fixtures",
            number: "1", marketPrice: price, confidence: 100, printings: ["Normal"])
    }

    private func total(_ ledger: ShowBudgetStore) -> Int {
        ledger.inventory.reduce(0) { $0 + $1.quantity }
    }

    private func json(_ data: Data?) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
    }

    func testMixedAdditionWriteFailureLeavesBothInventoriesAvailableForOneRetry() throws {
        let disk = Disk(), ledger = store(disk), listID = UUID(), operationID = UUID()
        try ledger.seedInventory([.init(sourceInventoryID: 1, card: card(), quantity: 1)], sourceLocationID: 3)
        let oldBook = ledger.book, oldBytes = disk.data
        var top = ShowIncomingCard(card: card(), quantity: 2, inventoryLocation: .topLoaders)
        var binder = ShowIncomingCard(card: card(), quantity: 3, inventoryLocation: .binder)
        disk.fail = true
        XCTAssertThrowsError(try ledger.addOwnedInventory(listID: listID, listName: "My list", rows: [top, binder],
            operationID: operationID))
        XCTAssertEqual(ledger.book, oldBook)
        XCTAssertEqual(disk.data, oldBytes)
        disk.fail = false
        let result = try ledger.addOwnedInventory(listID: listID, listName: "My list", rows: [top, binder],
            operationID: operationID)
        XCTAssertEqual(result.addedQuantitiesByLocation, [.topLoaders: 2, .binder: 3])
        let reopened = store(disk), writes = disk.writes
        XCTAssertEqual(reopened.book, ledger.book)
        XCTAssertTrue(reopened.hasOwnedInventoryOperation(operationID))
        XCTAssertEqual(reopened.inventoryListAdditions.count, 2)
        XCTAssertEqual(Set(reopened.inventoryListAdditions.map(\.listID)), [listID])
        XCTAssertEqual(reopened.availableInventorySources.filter { $0.id == .list(listID) }.count, 1)
        XCTAssertEqual(reopened.availableInventory(forSource: .list(listID), location: .topLoaders).map(\.quantity), [2])
        XCTAssertEqual(reopened.availableInventory(forSource: .list(listID), location: .binder).map(\.quantity), [3])
        XCTAssertEqual(reopened.book.transactions, oldBook.transactions)
        XCTAssertEqual(reopened.book.shows, oldBook.shows)
        binder.inventoryLocation = nil
        top.inventoryLocation = .binder
        let replay = try reopened.addOwnedInventory(listID: listID, listName: "My list", rows: [binder, top],
            operationID: operationID)
        XCTAssertTrue(replay.addedQuantitiesByLocation.isEmpty)
        XCTAssertEqual(replay.alreadyAddedQuantity, 5)
        XCTAssertEqual(reopened.book, ledger.book)
        XCTAssertEqual(disk.writes, writes)
    }

    func testOwnedListAddsDistinctUnknownCostLotsWithoutAWebsiteImportShowOrCashReceipt() throws {
        let disk = Disk(), ledger = store(disk), listID = UUID()
        let rows = [ShowIncomingCard(card: card(), quantity: 2), ShowIncomingCard(card: card(), quantity: 1),
                    ShowIncomingCard(card: card("unpriced", price: nil), quantity: 3)]
        let source = rows
        let result = try ledger.addOwnedInventory(listID: listID, listName: "My cards", rows: rows)

        XCTAssertEqual(result.addedQuantity, 6)
        XCTAssertEqual(result.addedLots, 3)
        XCTAssertEqual(result.alreadyAddedQuantity, 0)
        XCTAssertEqual(total(ledger), 6)
        XCTAssertEqual(ledger.inventory.map(\.card), rows.map(\.card))
        XCTAssertEqual(ledger.inventory.map(\.quantity), [2, 1, 3])
        XCTAssertEqual(Set(ledger.inventory.map(\.id)).count, 3, "Physical scan rows remain separate lots")
        XCTAssertTrue(ledger.inventory.allSatisfy {
            $0.isLocalAcquisition && $0.originTitle == "Acquired locally" && $0.remainingCostCents == nil &&
                $0.sourceInventoryID == nil && $0.sourceLocationID == nil && $0.acquiredByTransactionID == nil &&
                $0.acquiredByListAdditionID != nil
        })
        XCTAssertTrue(ledger.hasOwnedInventory(forListID: listID))
        XCTAssertFalse(ledger.hasOwnedInventory(forListID: UUID()))
        XCTAssertEqual(ledger.inventoryListAdditions.count, 1)
        XCTAssertTrue(ledger.inventoryListAdditions[0].rows.allSatisfy { $0.tagRead == nil })
        XCTAssertNil(ledger.inventoryListAdditions[0].source)
        XCTAssertFalse(store(disk).hasInventoryTagResults)
        XCTAssertTrue(ledger.visibleShows.isEmpty)
        XCTAssertTrue(ledger.transactions.isEmpty)
        XCTAssertNil(ledger.inventorySourceLocationID)
        XCTAssertTrue(ledger.book.costLedgerBaseline.isEmpty)
        let mutation = try XCTUnwrap(ledger.book.costMutations.first)
        XCTAssertEqual(mutation.changes.map(\.after.quantity), [2, 1, 3])
        XCTAssertTrue(mutation.changes.allSatisfy { $0.before == nil && $0.after.remainingCostCents == nil })
        XCTAssertEqual(rows, source)
        XCTAssertEqual(disk.writes, 1)
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testTaggedOwnedAddKeepsPriorRescanAndPersistsOnlyPhysicalReadsWithNewLots() throws {
        let disk = Disk(), ledger = store(disk), listID = UUID(), operationID = UUID()
        let existing = card("existing")
        try ledger.seedInventory([.init(sourceInventoryID: 1, card: existing, quantity: 1)], sourceLocationID: 9)
        _ = try ledger.create(name: "Show", startingCents: 7_000)
        let existingID = try XCTUnwrap(ledger.inventory.first?.id)
        let counted = ShowIncomingCard(card: existing)
        try ledger.replaceWithOwnedCount([counted], expectedInventory: ledger.inventory, expectedRescanID: nil,
            tagCheck: .init(readings: [counted.id: .detected(.individual(500))], approvedTags: [existingID: .individual(600)]))
        let priorReport = try XCTUnwrap(ledger.book.rescanTagReport)
        let priorShows = ledger.visibleShows
        let tagged = ShowIncomingCard(card: existing, quantity: 2)
        let unread = ShowIncomingCard(card: card("unread"))
        let rows = [tagged, unread]
        let check = ShowRescanTagCheck(readings: [tagged.id: .detected(.individual(300)), UUID(): .detected(.individual(900))],
            approvedTags: [existingID: .individual(600)])
        try ledger.addOwnedInventory(listID: listID, listName: "More cards", rows: rows, source: .showScan,
            tagCheck: check, operationID: operationID)

        let reopened = store(disk)
        let addition = try XCTUnwrap(reopened.inventoryListAdditions.first)
        XCTAssertEqual(addition.source, .showScan)
        XCTAssertEqual(addition.listID, listID)
        XCTAssertEqual(addition.listName, "More cards")
        XCTAssertTrue(reopened.hasOwnedInventoryOperation(operationID))
        XCTAssertEqual(addition.rows.map(\.tagRead), [.detected(.individual(300)), .uncertain])
        let additionTags = reopened.inventoryAdditionTagRows
        XCTAssertEqual(additionTags.map(\.inventoryID), addition.rows.map(\.inventoryID))
        XCTAssertEqual(additionTags.map(\.replace), [1, 0])
        XCTAssertEqual(additionTags.map(\.review), [1, 1])
        XCTAssertTrue(additionTags.allSatisfy { $0.approvedTag == nil })
        XCTAssertEqual(additionTags.first?.replacementStickers, [.init(tag: .individual(300), copies: 1)])
        XCTAssertEqual(additionTags.first?.replacementMarketPrice, 10)
        XCTAssertEqual(reopened.inventoryTagResults.map(\.operationID), [priorReport.rescanID, operationID, operationID])
        XCTAssertEqual(reopened.book.rescanTagReport, priorReport)
        XCTAssertEqual(reopened.lastInventoryRescanID, priorReport.rescanID)
        XCTAssertTrue(reopened.hasInventoryTagResults)
        XCTAssertEqual(total(reopened), 4)
        XCTAssertEqual(reopened.inventory.dropFirst().map(\.card), rows.map(\.card))
        XCTAssertEqual(reopened.visibleShows, priorShows)
        XCTAssertTrue(reopened.transactions.isEmpty)

        let writes = disk.writes
        let retry = try reopened.addOwnedInventory(listID: listID, listName: "More cards", rows: rows, source: .showScan,
            tagCheck: check, operationID: operationID)
        XCTAssertEqual(retry.alreadyAddedQuantity, 3)
        XCTAssertEqual(reopened.inventoryListAdditions, [addition])
        XCTAssertEqual(disk.writes, writes)

        let nextOperationID = UUID()
        let next = ShowIncomingCard(card: card("continued"))
        XCTAssertFalse(reopened.hasOwnedInventoryOperation(nextOperationID))
        try reopened.addOwnedInventory(listID: listID, listName: addition.listName, rows: [next], source: .showScan,
            operationID: nextOperationID)
        XCTAssertTrue(reopened.hasOwnedInventoryOperation(nextOperationID))
        XCTAssertEqual(reopened.inventoryListAdditions.map(\.listID), [listID, listID])
        XCTAssertEqual(reopened.inventoryListAdditions.map(\.listName), [addition.listName, addition.listName])
        XCTAssertEqual(reopened.inventoryAdditionTagRows.count, 2)
        XCTAssertEqual(total(reopened), 5)
    }

    func testTaggedAdditionsHaveResultsWithNoReplacementReport() throws {
        let disk = Disk(), ledger = store(disk)
        let first = ShowIncomingCard(card: card("first", price: Decimal(string: "1.50")))
        try ledger.addOwnedInventory(listID: UUID(), listName: "New show cards", rows: [first], source: .showScan,
            tagCheck: .init(readings: [first.id: .detected(.twoForOne)], approvedTags: [:]))
        XCTAssertNil(ledger.book.rescanTagReport)
        XCTAssertTrue(ledger.hasInventoryTagResults)
        XCTAssertEqual(ledger.inventoryAdditionTagRows.first?.matchingStickers, [.init(tag: .twoForOne, copies: 1)])

        var legacy = try json(disk.data)
        var legacyAdditions = try XCTUnwrap(legacy["inventoryListAdditions"] as? [[String: Any]])
        var legacyRows = try XCTUnwrap(legacyAdditions[0]["rows"] as? [[String: Any]])
        legacyRows[0].removeValue(forKey: "comparedTagsToMarket")
        legacyAdditions[0]["rows"] = legacyRows
        legacy["inventoryListAdditions"] = legacyAdditions
        // Older sticker reads had no saved finished-scan totals.
        var legacyMutations = try XCTUnwrap(legacy["costMutations"] as? [[String: Any]])
        let additionMutation = try XCTUnwrap(legacyMutations.firstIndex { $0["kind"] as? String == "listAddition" })
        XCTAssertNotNil(legacyMutations[additionMutation].removeValue(forKey: "finishedScan"))
        legacy["costMutations"] = legacyMutations
        let legacyDisk = Disk()
        legacyDisk.data = try JSONSerialization.data(withJSONObject: legacy)
        let oldLedger = store(legacyDisk)
        XCTAssertTrue(oldLedger.isLoaded)
        XCTAssertNil(oldLedger.inventoryAdditionTagRows.first?.marketReads)
        XCTAssertEqual(oldLedger.inventoryAdditionTagRows.first?.reviewStickers, [.init(tag: .twoForOne, copies: 1)])

        try ledger.replaceWithOwnedCount([first], expectedInventory: ledger.inventory, expectedRescanID: nil)
        XCTAssertFalse(ledger.hasInventoryTagResults)
        XCTAssertTrue(ledger.inventoryAdditionTagRows.isEmpty)
        XCTAssertEqual(ledger.inventoryListAdditions.first?.rows.first?.tagRead, .detected(.twoForOne))

        let next = ShowIncomingCard(card: card("next"))
        disk.fail = true
        XCTAssertThrowsError(try ledger.addOwnedInventory(listID: UUID(), listName: "Added after rescan", rows: [next], source: .showScan,
            tagCheck: .init(readings: [next.id: .detected(.individual(700))], approvedTags: [:])))
        XCTAssertFalse(store(disk).hasInventoryTagResults)
        XCTAssertEqual(total(store(disk)), 1)
        disk.fail = false
        try ledger.addOwnedInventory(listID: UUID(), listName: "Added after rescan", rows: [next], source: .showScan,
            tagCheck: .init(readings: [next.id: .detected(.individual(700))], approvedTags: [:]))
        let reopened = store(disk)
        XCTAssertNil(reopened.book.rescanTagReport)
        XCTAssertTrue(reopened.hasInventoryTagResults)
        XCTAssertEqual(reopened.inventoryAdditionTagRows.count, 1)
        XCTAssertEqual(reopened.inventoryAdditionTagRows.first?.detectedTags, [.init(tag: .individual(700), copies: 1)])
        XCTAssertEqual(total(reopened), 2)
    }

    func testRepeatedRowsAreIdempotentAndAppendingANewRowCannotInflatePriorStock() throws {
        let disk = Disk(), ledger = store(disk), listID = UUID()
        let original = ShowIncomingCard(card: card(), quantity: 3)
        try ledger.addOwnedInventory(listID: listID, listName: "Owned", rows: [original])
        let firstBook = ledger.book, writes = disk.writes
        let replay = try ledger.addOwnedInventory(listID: listID, listName: "Renamed source", rows: [original])
        XCTAssertEqual(replay.addedQuantity, 0)
        XCTAssertEqual(replay.addedLots, 0)
        XCTAssertEqual(replay.alreadyAddedQuantity, 3)
        XCTAssertEqual(ledger.book, firstBook)
        XCTAssertEqual(disk.writes, writes)

        let appended = ShowIncomingCard(card: card("new"), quantity: 2)
        let result = try ledger.addOwnedInventory(listID: listID, listName: "Renamed source", rows: [original, appended])
        XCTAssertEqual(result.addedQuantity, 2)
        XCTAssertEqual(result.addedLots, 1)
        XCTAssertEqual(result.alreadyAddedQuantity, 3)
        XCTAssertEqual(total(ledger), 5)
        XCTAssertEqual(ledger.inventory.count, 2)
        XCTAssertEqual(ledger.inventoryListAdditions.count, 2)
        let unchanged = ledger.book
        var changed = original
        changed.quantity = 4
        XCTAssertThrowsError(try ledger.addOwnedInventory(listID: listID, listName: "Owned", rows: [changed, appended]))
        changed = original; changed.card = card("different")
        XCTAssertThrowsError(try ledger.addOwnedInventory(listID: listID, listName: "Owned", rows: [changed]))
        XCTAssertEqual(ledger.book, unchanged)
        XCTAssertEqual(store(disk).book, unchanged)
    }

    func testAppendingToEditedSavedListAddsOnlyNewRowsWithoutRestoringSoldCopies() throws {
        let container = try ModelContainer(for: CardList.self, InventoryCard.self, ScanSession.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        context.autosaveEnabled = false
        let disk = Disk(), ledger = store(disk)
        let matching = card()
        let original = try InventoryCard(card: matching, quantity: 2)
        let list = CardList(name: "My owned cards")
        context.insert(list)
        context.insert(original)
        list.cards.append(original)
        try context.save()

        let first = try ShowOwnedInventoryListService.add(list, context: context, store: ledger)
        XCTAssertEqual(first, .init(addedQuantity: 2, addedLots: 1, alreadyAddedQuantity: 0))
        let originalAddition = try XCTUnwrap(ledger.inventoryListAdditions.first)
        let originalStock = try XCTUnwrap(ledger.inventory.first)
        let show = try ledger.create(name: "Show", startingCents: 20_000)
        let sale = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: originalStock.id, quantity: 2)], saleReceivedCents: 500), showID: show)
        let reopened = store(disk), afterSale = reopened.book, writes = disk.writes

        let edited = card(condition: "Lightly Played")
        try CardListService.edit(original, card: edited, quantity: 7,
            cashOverride: nil, tradeOverride: nil, maximumOverride: nil, context: context)
        let editedReplay = try ShowOwnedInventoryListService.add(list, context: context, store: reopened)
        XCTAssertEqual(editedReplay, .init(addedQuantity: 0, addedLots: 0, alreadyAddedQuantity: 2))
        XCTAssertEqual(reopened.book, afterSale)
        XCTAssertEqual(disk.writes, writes)

        let appended = try InventoryCard(card: matching, quantity: 3)
        context.insert(appended)
        list.cards.append(appended)
        try context.save()
        let result = try ShowOwnedInventoryListService.add(list, context: context, store: reopened)
        XCTAssertEqual(result, .init(addedQuantity: 3, addedLots: 1, alreadyAddedQuantity: 2))
        XCTAssertEqual(reopened.inventoryListAdditions.first, originalAddition)
        XCTAssertEqual(reopened.inventoryListAdditions.last?.rows.map(\.sourceRowID), [appended.id])
        XCTAssertEqual(reopened.inventory.first?.id, originalStock.id)
        XCTAssertEqual(reopened.inventory.first?.card, matching)
        XCTAssertEqual(reopened.inventory.map(\.quantity), [0, 3])
        XCTAssertEqual(reopened.availableInventory(forSource: .list(list.id)).map(\.quantity), [3])
        XCTAssertEqual(reopened.transactions, [sale])
        XCTAssertEqual(reopened.book.shows, afterSale.shows)
        XCTAssertEqual(original.snapshot, edited)
        XCTAssertEqual(list.quantity, 10)
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(disk.writes, writes + 1)

        let final = store(disk)
        let retry = try ShowOwnedInventoryListService.add(list, context: context, store: final)
        XCTAssertEqual(retry, .init(addedQuantity: 0, addedLots: 0, alreadyAddedQuantity: 5))
        XCTAssertEqual(final.book, reopened.book)
        XCTAssertEqual(disk.writes, writes + 1)
    }

    func testSavedListTransfersStampedCopiesTogetherAndAppliesFallbackOnlyToUnstampedRows() throws {
        let container = try ModelContainer(for: CardList.self, InventoryCard.self, ScanSession.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        context.autosaveEnabled = false
        let disk = Disk(), ledger = store(disk)
        let list = CardList(name: "Cards in both locations")
        let top = try InventoryCard(card: card("top"), quantity: 2, inventoryLocation: .topLoaders)
        let binder = try InventoryCard(card: card("binder"), quantity: 3, inventoryLocation: .binder)
        let unassigned = try InventoryCard(card: card("unstamped"), quantity: 4)
        context.insert(list)
        for row in [top, binder, unassigned] {
            context.insert(row)
            list.cards.append(row)
        }
        try context.save()
        let pending = ShowOwnedInventoryListService.pendingPlacements(for: list, store: ledger)
        XCTAssertEqual(pending.assigned, [.topLoaders: 2, .binder: 3])
        XCTAssertEqual(pending.unassigned, 4)
        XCTAssertEqual(pending.quantities(using: .binder), [.topLoaders: 2, .binder: 7])
        XCTAssertEqual(pending.quantities(using: .topLoaders), [.topLoaders: 6, .binder: 3])

        let result = try ShowOwnedInventoryListService.add(list, context: context, store: ledger, location: .binder)
        XCTAssertEqual(result.addedQuantity, 9)
        XCTAssertEqual(result.addedLots, 3)
        XCTAssertEqual(result.addedQuantitiesByLocation, [.topLoaders: 2, .binder: 7])
        XCTAssertEqual(disk.writes, 1, "A mixed list commits both destinations at once.")
        XCTAssertEqual(Set(ledger.inventoryListAdditions.map(\.listID)), [list.id])
        XCTAssertEqual(ledger.availableInventory(forSource: .list(list.id), location: .topLoaders).map(\.quantity), [2])
        XCTAssertEqual(ledger.availableInventory(forSource: .list(list.id), location: .binder).map(\.quantity).sorted(), [3, 4])
        XCTAssertNil(unassigned.inventoryLocation)
        XCTAssertFalse(context.hasChanges)

        let reopened = store(disk), initial = reopened.book
        top.quantity = 6
        top.inventoryLocation = .binder
        try context.save()
        XCTAssertEqual(ShowOwnedInventoryListService.pendingPlacements(for: list, store: reopened).quantity, 0)
        let retry = try ShowOwnedInventoryListService.add(list, context: context, store: reopened, location: .topLoaders)
        XCTAssertEqual(retry.addedQuantity, 0)
        XCTAssertEqual(retry.alreadyAddedQuantity, 9)
        XCTAssertTrue(retry.addedQuantitiesByLocation.isEmpty)
        XCTAssertEqual(reopened.book, initial)
        XCTAssertEqual(disk.writes, 1)

        let later = try InventoryCard(card: card("later"), quantity: 1, inventoryLocation: .topLoaders)
        context.insert(later)
        list.cards.append(later)
        try context.save()
        let remaining = ShowOwnedInventoryListService.pendingPlacements(for: list, store: reopened)
        XCTAssertEqual(remaining.quantities(using: .binder), [.topLoaders: 1])
        let second = try ShowOwnedInventoryListService.add(list, context: context, store: reopened, location: .binder)
        XCTAssertEqual(second.addedQuantitiesByLocation, [.topLoaders: 1])
        XCTAssertEqual(second.alreadyAddedQuantity, 9)
        XCTAssertEqual(reopened.availableInventory(forSource: .list(list.id), location: .topLoaders).map(\.quantity).sorted(), [1, 2])
        XCTAssertEqual(reopened.availableInventory(forSource: .list(list.id), location: .binder).map(\.quantity).sorted(), [3, 4])
    }

    func testRelaunchAndSoldOutStockCannotReplayAnOwnedRowOrRecordItAgainAsAPurchase() throws {
        let disk = Disk(), ledger = store(disk), listID = UUID()
        let row = ShowIncomingCard(card: card(), quantity: 2)
        try ledger.addOwnedInventory(listID: listID, listName: "Owned", rows: [row])
        let stockID = try XCTUnwrap(ledger.inventory.first?.id)
        let showID = try ledger.create(name: "Show", startingCents: 30_000)
        let receipt = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: stockID, quantity: 2)], saleReceivedCents: 2_000), showID: showID)
        XCTAssertNil(receipt.totalCostCents, "Unknown acquisition cost must not become free stock")
        let reopened = store(disk), before = reopened.book, writes = disk.writes
        let retry = try reopened.addOwnedInventory(listID: listID, listName: "Owned", rows: [row])
        XCTAssertEqual(retry.addedQuantity, 0)
        XCTAssertEqual(retry.alreadyAddedQuantity, 2)
        XCTAssertEqual(total(reopened), 0)
        XCTAssertEqual(reopened.book, before)
        XCTAssertEqual(disk.writes, writes)
        XCTAssertThrowsError(try reopened.recordTransaction(.init(kind: .purchase,
            incomingListID: listID, incomingListName: "Owned", incoming: [row], incomingValueCents: 1_000), showID: showID))
        XCTAssertEqual(reopened.transactions, [receipt])
        XCTAssertEqual(reopened.book, before)
    }

    func testMergeAdoptsMatchingOwnedCardsAndReplaceUsesWebsiteCountsWithoutErasingDeduplication() throws {
        let disk = Disk(), ledger = store(disk), listID = UUID()
        let matching = ShowIncomingCard(card: card("matching"), quantity: 2)
        let unmatched = ShowIncomingCard(card: card("unmatched"), quantity: 1)
        try ledger.addOwnedInventory(listID: listID, listName: "Owned", rows: [matching, unmatched])
        let originalIDs = ledger.inventory.map(\.id)
        try ledger.setInventoryCost(itemID: originalIDs[0], totalCostCents: 700)
        let merged = try ledger.reconcileInventory([.init(sourceInventoryID: 7, card: matching.card, quantity: 2)],
            sourceLocationID: 9, snapshotID: Data("first owned adoption".utf8), mode: .merge)
        XCTAssertEqual(merged.totalQuantity, 3)
        XCTAssertEqual(total(ledger), 3)
        XCTAssertEqual(ledger.inventory.first { $0.id == originalIDs[0] }?.quantity, 0)
        XCTAssertEqual(ledger.inventory.first { $0.id == originalIDs[1] }?.quantity, 1)
        let adopted = try XCTUnwrap(ledger.inventory.first { $0.adoptedFromInventoryID == originalIDs[0] })
        XCTAssertEqual(adopted.quantity, 2)
        XCTAssertEqual(adopted.sourceInventoryID, 7)
        XCTAssertEqual(adopted.remainingCostCents, 700)
        XCTAssertEqual(adopted.originTitle, "TCGTracking")

        let replaced = try ledger.reconcileInventory([.init(sourceInventoryID: 7, card: matching.card, quantity: 1)],
            sourceLocationID: 9, snapshotID: Data("replace owned inventory".utf8), mode: .replace)
        XCTAssertEqual(replaced.totalQuantity, 1)
        XCTAssertEqual(total(ledger), 1)
        XCTAssertEqual(ledger.inventory.first { $0.id == adopted.id }?.remainingCostCents, 350)
        XCTAssertTrue(originalIDs.allSatisfy { id in ledger.inventory.contains { $0.id == id } })
        let reopened = store(disk), before = reopened.book
        let retry = try reopened.addOwnedInventory(listID: listID, listName: "Owned", rows: [matching, unmatched])
        XCTAssertEqual(retry.addedQuantity, 0)
        XCTAssertEqual(retry.alreadyAddedQuantity, 3)
        XCTAssertEqual(reopened.book, before)
        XCTAssertEqual(total(reopened), 1)
        XCTAssertTrue(reopened.transactions.isEmpty)
        XCTAssertTrue(reopened.visibleShows.isEmpty)
    }

    func testVersionFiveMigratesInMemoryWithoutWritingAndVersionSixRequiresItsAcquisitionAudit() throws {
        let disk = Disk(), original = store(disk)
        try original.seedInventory([.init(sourceInventoryID: 1, card: card("website"), quantity: 2)], sourceLocationID: 9)
        var legacy = try json(disk.data)
        legacy["version"] = 5
        legacy.removeValue(forKey: "inventoryListAdditions")
        disk.data = try JSONSerialization.data(withJSONObject: legacy)
        let saved = disk.data, writes = disk.writes
        let migrated = store(disk)
        XCTAssertTrue(migrated.isLoaded)
        XCTAssertEqual(migrated.book.version, 6)
        XCTAssertTrue(migrated.inventoryListAdditions.isEmpty)
        XCTAssertEqual(migrated.inventory, original.inventory)
        XCTAssertEqual(disk.data, saved)
        XCTAssertEqual(disk.writes, writes)
        try migrated.addOwnedInventory(listID: UUID(), listName: "Owned", rows: [.init(card: card(), quantity: 1)])
        XCTAssertEqual(try json(disk.data)["version"] as? Int, 6)
        XCTAssertEqual(total(migrated), 3)

        var damaged = try json(disk.data)
        damaged.removeValue(forKey: "inventoryListAdditions")
        let broken = Disk(); broken.data = try JSONSerialization.data(withJSONObject: damaged)
        let bytes = broken.data, unavailable = store(broken)
        XCTAssertFalse(unavailable.isLoaded)
        XCTAssertThrowsError(try unavailable.addOwnedInventory(listID: UUID(), listName: "Replacement", rows: [.init(card: card())]))
        XCTAssertEqual(broken.data, bytes)
        XCTAssertEqual(broken.writes, 0)
    }

    func testPersistenceFailureLeavesBothStockAndRowMarkersAvailableForOneSafeRetry() throws {
        let disk = Disk(), ledger = store(disk), listID = UUID()
        let first = ShowIncomingCard(card: card(), quantity: 2)
        try ledger.addOwnedInventory(listID: listID, listName: "Owned", rows: [first])
        let before = ledger.book, bytes = disk.data
        let appended = ShowIncomingCard(card: card("later"), quantity: 3)
        disk.fail = true
        XCTAssertThrowsError(try ledger.addOwnedInventory(listID: listID, listName: "Owned", rows: [first, appended]))
        XCTAssertEqual(ledger.book, before)
        XCTAssertEqual(disk.data, bytes)
        disk.fail = false; ledger.reload()
        let retry = try ledger.addOwnedInventory(listID: listID, listName: "Owned", rows: [first, appended])
        XCTAssertEqual(retry.addedQuantity, 3)
        XCTAssertEqual(retry.alreadyAddedQuantity, 2)
        XCTAssertEqual(total(ledger), 5)
        XCTAssertEqual(ledger.inventoryListAdditions.count, 2)
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testInvalidOrOversizedInputsCannotPartiallyAddCardsOrPostAnyCash() throws {
        let disk = Disk(), ledger = store(disk), listID = UUID(), row = ShowIncomingCard(card: card(), quantity: 2)
        var invalidCard = card(); invalidCard.name = ""
        let oversized = (0...ShowBudgetBook.maximumTransactionCards).map { _ in ShowIncomingCard(card: card()) }
        let batches: [[ShowIncomingCard]] = [[], [row, row], [.init(card: card(), quantity: 0)],
            [.init(card: card(), quantity: -1)], [.init(card: card(), quantity: ShowBudgetBook.maximumQuantity + 1)],
            [row, .init(card: invalidCard)], oversized]
        for rows in batches {
            let before = ledger.book, bytes = disk.data, writes = disk.writes
            XCTAssertThrowsError(try ledger.addOwnedInventory(listID: listID, listName: "Owned", rows: rows))
            XCTAssertEqual(ledger.book, before)
            XCTAssertEqual(disk.data, bytes)
            XCTAssertEqual(disk.writes, writes)
            XCTAssertFalse(ledger.hasOwnedInventory(forListID: listID))
        }
        XCTAssertTrue(ledger.inventory.isEmpty)
        XCTAssertTrue(ledger.transactions.isEmpty)
        XCTAssertTrue(ledger.visibleShows.isEmpty)
    }
}
