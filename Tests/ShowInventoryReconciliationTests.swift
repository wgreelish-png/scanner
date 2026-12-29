import CryptoKit
import SwiftData
import XCTest
@testable import CardShowScanner

@MainActor final class ShowInventoryReconciliationTests: XCTestCase {
    private final class Disk {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var data: Data?
        var writes = 0
        var fail = false
        var failAfterPersist = false
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private func card(_ product: String = "stock", price: Decimal? = 10,
                      condition: String = "Near Mint", language: String = "English",
                      game: String = "Pokémon", sku: String? = "100") -> CardCandidate {
        CardCandidate(identity: .init(game: game, productID: product, skuID: sku,
            printing: "Normal", language: language, condition: condition),
            name: "Inventory " + product, set: "Reconciliation fixtures", number: "1",
            marketPrice: price, confidence: 100, printings: ["Normal"])
    }

    private func store(_ disk: Disk) -> ShowBudgetStore {
        ShowBudgetStore(url: disk.directory.appendingPathComponent("budget.json"), read: { _ in disk.data }, write: { bytes, _ in
            disk.writes += 1
            if disk.fail { throw CocoaError(.fileWriteOutOfSpace) }
            disk.data = bytes
            if disk.failAfterPersist { throw CocoaError(.fileWriteUnknown) }
        }, now: { disk.now })
    }

    private func seed(_ source: Int = 1, card value: CardCandidate? = nil,
                      quantity: Int = 1) -> ShowInventorySeed {
        .init(sourceInventoryID: source, card: value ?? card(), quantity: quantity)
    }

    private func snapshot(_ value: String) -> Data { Data(value.utf8) }

    private func item(_ id: UUID, in ledger: ShowBudgetStore) throws -> ShowInventoryItem {
        try XCTUnwrap(ledger.inventory.first { $0.id == id })
    }

    private func total(_ ledger: ShowBudgetStore) -> Int {
        ledger.inventory.reduce(0) { $0 + $1.quantity }
    }

    private func object(_ disk: Disk) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(disk.data)) as? [String: Any])
    }

    func testConfirmedDeletionRemovesExactCopiesAcrossSplitLotsAndReplaysOnce() throws {
        let disk = Disk(), ledger = store(disk), shelf = ShowInventoryLocation.website(72)
        let show = try ledger.create(name: "Inventory cleanup", startingCents: 10_000)
        let purchase = try ledger.recordTransaction(.init(kind: .purchase, incoming: [.init(card: card(), quantity: 8)],
            incomingValueCents: 803), showID: show)
        let purchased = try XCTUnwrap(purchase.incoming.first?.inventoryID)
        try ledger.moveInventory(itemID: purchased, quantity: 3, from: .topLoaders, to: .binder)
        try ledger.moveInventory(itemID: purchased, quantity: 2, from: .topLoaders, to: shelf)
        let listID = UUID()
        try ledger.addOwnedInventory(listID: listID, listName: "Extra cards", rows: [.init(card: card(), quantity: 2)], location: shelf)
        let owned = try XCTUnwrap(ledger.inventoryListAdditions.last?.rows.first?.inventoryID)
        try ledger.addOwnedInventory(listID: UUID(), listName: "Other source", rows: [.init(card: card(), quantity: 4)], location: shelf)
        let otherLot = try XCTUnwrap(ledger.inventoryListAdditions.last?.rows.first?.inventoryID)
        let binderKey = ShowInventorySelectionKey(lotID: purchased, location: .binder)
        let shelfKey = ShowInventorySelectionKey(lotID: purchased, location: shelf)
        let ownedKey = ShowInventorySelectionKey(lotID: owned, location: shelf)
        let counts = [binderKey: 1, shelfKey: 2, ownedKey: 1], available = [binderKey: 3, shelfKey: 2, ownedKey: 2]
        let id = UUID(), before = ledger.book, bytes = disk.data
        var stale = available
        stale[ownedKey] = 3
        XCTAssertThrowsError(try ledger.deleteInventory(counts, expectedAvailable: stale, operationID: id))
        XCTAssertThrowsError(try ledger.deleteInventory([binderKey: 4], expectedAvailable: [binderKey: 3], operationID: id))
        XCTAssertThrowsError(try ledger.deleteInventory(counts, expectedAvailable: [binderKey: 3], operationID: id))
        disk.fail = true
        XCTAssertThrowsError(try ledger.deleteInventory(counts, expectedAvailable: available, operationID: id))
        XCTAssertEqual(before, ledger.book)
        XCTAssertEqual(bytes, disk.data)
        disk.fail = false
        disk.failAfterPersist = true
        XCTAssertThrowsError(try ledger.deleteInventory(counts, expectedAvailable: available, operationID: id))
        XCTAssertEqual(before, ledger.book)
        disk.failAfterPersist = false
        ledger.reload()
        let writesAfterRecovery = disk.writes
        try ledger.deleteInventory(counts, expectedAvailable: available, operationID: id)
        XCTAssertEqual(disk.writes, writesAfterRecovery)
        let lowered = try item(purchased, in: ledger)
        XCTAssertEqual(lowered.quantity(in: shelf), 0)
        XCTAssertEqual(lowered.quantity(in: .topLoaders), 3)
        XCTAssertEqual(lowered.quantity(in: .binder), 2)
        XCTAssertEqual(lowered.remainingCostCents, 502)
        XCTAssertEqual(try item(owned, in: ledger).quantity, 1)
        XCTAssertNil(try item(owned, in: ledger).remainingCostCents)
        XCTAssertEqual(try item(otherLot, in: ledger).quantity(in: shelf), 4)
        XCTAssertEqual(ledger.availableInventory(forSource: .list(listID), in: [shelf]).map(\.quantity), [1])
        XCTAssertEqual(ledger.book.shows, before.shows)
        XCTAssertEqual(ledger.transactions, before.transactions)
        XCTAssertEqual(ledger.inventoryListAdditions, before.inventoryListAdditions)
        XCTAssertEqual(ledger.book.costMutations.count, before.costMutations.count + 1)
        XCTAssertEqual(ledger.book.costMutations.last?.changes.count, 2)
        let reopened = store(disk)
        XCTAssertEqual(reopened.book, ledger.book)
        let writes = disk.writes
        try reopened.deleteInventory(counts, expectedAvailable: available, operationID: id)
        XCTAssertThrowsError(try reopened.deleteInventory([binderKey: 2], expectedAvailable: [binderKey: 3], operationID: id))
        XCTAssertThrowsError(try reopened.deleteInventory(counts, expectedAvailable: available, operationID: UUID()))
        XCTAssertThrowsError(try reopened.undoTransaction(purchase.id))
        XCTAssertEqual(writes, disk.writes)
    }

    func testDeletionRequiresSchemaAndCheckedPhysicalCountsDuringReplay() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 3)], sourceLocationID: 5)
        let id = try XCTUnwrap(ledger.inventory.first?.id)
        let key = ShowInventorySelectionKey(lotID: id, location: .topLoaders)
        try ledger.deleteInventory([key: 1], expectedAvailable: [key: 3], operationID: UUID())
        let encoded = try object(disk)
        XCTAssertEqual(encoded["version"] as? Int, 11)
        XCTAssertEqual(encoded["locatedOperationsSchema"] as? Int, 1)
        var noMarker = encoded
        noMarker.removeValue(forKey: "locatedOperationsSchema")
        XCTAssertThrowsError(try JSONDecoder().decode(ShowBudgetBook.self, from: JSONSerialization.data(withJSONObject: noMarker)))
        noMarker["version"] = 10
        XCTAssertThrowsError(try JSONDecoder().decode(ShowBudgetBook.self, from: JSONSerialization.data(withJSONObject: noMarker)))
        let mutations = try XCTUnwrap(encoded["costMutations"] as? [[String: Any]])
        let index = try XCTUnwrap(mutations.firstIndex { $0["kind"] as? String == "deletion" })
        let selections = try XCTUnwrap(mutations[index]["deletions"] as? [[String: Any]])
        let badValues: [(String, Any)] = [("expectedAvailable", 2), ("quantity", 2), ("location", "binder")]
        for (field, invalid) in badValues {
            var tampered = encoded, journal = mutations, rows = selections
            rows[0][field] = invalid
            journal[index]["deletions"] = rows
            tampered["costMutations"] = journal
            XCTAssertThrowsError(try JSONDecoder().decode(ShowBudgetBook.self, from: JSONSerialization.data(withJSONObject: tampered)))
        }
    }

    func testDeletionUpdatesCheckedSourceLabelsAndOnlyAffectedWebsiteRevisions() throws {
        let disk = Disk(), ledger = store(disk), shelf = ShowInventoryLocation.website(72)
        let original = card(price: 5), list = UUID(), recount = UUID()
        try ledger.addOwnedInventory(listID: list, listName: "Existing cards", rows: [.init(card: original, quantity: 4)])
        let lot = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.moveInventory(itemID: lot, quantity: 1, from: .topLoaders, to: shelf)
        let counted = (0..<3).map { _ in ShowIncomingCard(card: original) }
        let tags = ShowRescanTagCheck(readings: [counted[0].id: .detected(.individual(500)),
            counted[1].id: .detected(.individual(200)), counted[2].id: .detected(.individual(200))], approvedTags: [:])
        try ledger.replaceWithOwnedCount(counted, expectedInventory: ledger.inventory(in: .topLoaders), expectedRescanID: nil,
            tagCheck: tags, sourceListID: recount, sourceListName: "Checked tags")
        let global = ShowInventorySyncRevision(store: ledger)
        let top = ShowInventorySyncRevision(store: ledger, websiteLocation: .topLoaders)
        let separate = ShowInventorySyncRevision(store: ledger, websiteLocation: shelf)
        let proof = ledger.labelStockVersion(for: lot, location: .topLoaders).index
        let separateProof = ledger.labelStockVersion(for: lot, location: shelf).index
        let tagReads = ledger.inventoryTagResults(in: .topLoaders)
        let summary = ledger.finishedInventoryScans(in: .topLoaders)
        let key = ShowInventorySelectionKey(lotID: lot, location: .topLoaders)
        try ledger.deleteInventory([key: 1], expectedAvailable: [key: 3], operationID: UUID())
        let reopened = store(disk)
        XCTAssertEqual(ShowInventorySyncRevision(store: reopened).mutations, global.mutations + 1)
        XCTAssertEqual(ShowInventorySyncRevision(store: reopened, websiteLocation: .topLoaders).mutations, top.mutations + 1)
        XCTAssertEqual(ShowInventorySyncRevision(store: reopened, websiteLocation: shelf), separate)
        XCTAssertGreaterThan(reopened.labelStockVersion(for: lot, location: .topLoaders).index, proof)
        XCTAssertEqual(reopened.labelStockVersion(for: lot, location: shelf).index, separateProof)
        XCTAssertEqual(reopened.finishedInventoryScans(in: .topLoaders), summary)
        XCTAssertEqual(reopened.inventoryTagResults(in: .topLoaders), tagReads)
        XCTAssertEqual(reopened.availableInventoryQuantity(forLotID: lot, source: .list(recount), location: .topLoaders), 2)
        XCTAssertEqual(reopened.availableInventoryQuantity(forLotID: lot, source: .list(recount), location: shelf), 0)
        XCTAssertEqual(reopened.availableInventoryQuantity(forLotID: lot, source: .list(list)), 3)
        let approvals = TagApprovalStore(read: { _ in nil }, write: { _, _ in })
        let plans = InventoryLabelBatch.scannedLabels(inventory: reopened.inventory(in: .topLoaders), results: tagReads,
            approvals: approvals, queueEntries: [], restockedLots: reopened.restockedLotsAfterTagCheck(in: .topLoaders))
        let plan = try XCTUnwrap(plans[lot])
        XCTAssertEqual(plan.pendingCopies, 0)
        XCTAssertEqual(plan.reviewCopies, 2)
        XCTAssertTrue(ShowInventorySyncRevision(mutations: ShowBudgetBook.maximumCostMutations, lots: 0).isValid)
        XCTAssertFalse(ShowInventorySyncRevision(mutations: ShowBudgetBook.maximumCostMutations + 1, lots: 0).isValid)
    }

    func testDeletionFromLegacyWebsiteSourceCannotSubstituteARestoredCopy() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([], sourceLocationID: 9)
        let show = try ledger.create(name: "Old show", startingCents: 5_000)
        let purchase = try ledger.recordTransaction(.init(kind: .purchase, incoming: [.init(card: card(), quantity: 3)],
            incomingValueCents: 600), showID: show)
        let lot = try XCTUnwrap(purchase.incoming.first?.inventoryID)
        let sale = try ledger.recordTransaction(.init(kind: .sale, outgoing: [.init(inventoryID: lot, quantity: 1)],
            saleReceivedCents: 300), showID: show)
        // The old checkpoint counted the two copies that were still owned. The sold copy was absent.
        var history = ledger.book
        let checkpoint = ShowInventoryReconciliation(id: UUID(), sourceLocationID: 9, snapshotID: snapshot("legacy checkpoint"),
            recordedAt: disk.now, sourceRows: [seed(quantity: 2)], createdInventoryIDs: [])
        history.inventoryReconciliations.append(checkpoint)
        history.costMutations.append(.init(kind: .reconciliation, operationID: checkpoint.id, recordedAt: disk.now, changes: []))
        disk.data = try JSONEncoder().encode(history)
        ledger.reload()
        try ledger.undoTransaction(sale.id)
        XCTAssertEqual(ledger.availableInventoryQuantity(forLotID: lot, source: .website(9)), 2)
        XCTAssertEqual(ledger.availableInventoryQuantity(forLotID: lot, source: .transaction(purchase.id)), 3)
        let key = ShowInventorySelectionKey(lotID: lot, location: .topLoaders)
        try ledger.deleteInventory([key: 1], expectedAvailable: [key: 3], operationID: UUID())
        let reopened = store(disk)
        XCTAssertEqual(reopened.availableInventoryQuantity(forLotID: lot, source: .website(9)), 1)
        XCTAssertEqual(reopened.availableInventoryQuantity(forLotID: lot, source: .transaction(purchase.id)), 2)
        XCTAssertEqual(reopened.book.legacyLocalOverlapForNextImport()[lot], 1)
    }

    func testDynamicLocationsMoveSellClearAndUndoInFourInventoriesOnOneLot() throws {
        let disk = Disk(), ledger = store(disk)
        let shelf = ShowInventoryLocation.website(31), caseStock = ShowInventoryLocation.website(32)
        let show = try ledger.create(name: "Four locations", startingCents: 10_000)
        let purchase = try ledger.recordTransaction(.init(kind: .purchase, incoming: [.init(card: card(), quantity: 11)],
            incomingValueCents: 1_105), showID: show)
        let id = try XCTUnwrap(purchase.incoming.first?.inventoryID)
        for (bin, count) in [(ShowInventoryLocation.binder, 3), (shelf, 2), (caseStock, 4)] {
            try ledger.moveInventory(itemID: id, quantity: count, from: .topLoaders, to: bin)
        }
        let before = try item(id, in: ledger)
        XCTAssertEqual(before.allocatedLocations, [.topLoaders, .binder, shelf, caseStock])
        XCTAssertEqual(before.allocatedLocations.compactMap { before.projected(in: $0)?.remainingCostCents }.reduce(0, +), 1_105)
        let sale = try ledger.recordTransaction(.init(kind: .sale, outgoing: [.init(inventoryID: id, quantity: 1)],
            saleReceivedCents: 300, location: caseStock), showID: show)
        let afterSale = try item(id, in: ledger)
        let shows = ledger.book.shows, receipts = ledger.transactions
        let proof = ledger.labelStockVersion(for: id, location: caseStock).index
        disk.fail = true
        XCTAssertThrowsError(try ledger.clearInventory(in: shelf))
        XCTAssertEqual(try item(id, in: ledger), afterSale)
        disk.fail = false
        try ledger.clearInventory(in: shelf)
        let cleared = try item(id, in: ledger)
        for bin in [ShowInventoryLocation.topLoaders, .binder, caseStock] {
            XCTAssertEqual(cleared.projected(in: bin), afterSale.projected(in: bin))
        }
        XCTAssertEqual(cleared.quantity(in: shelf), 0)
        XCTAssertEqual(ledger.labelStockVersion(for: id, location: caseStock).index, proof)
        XCTAssertEqual(ledger.book.shows, shows)
        XCTAssertEqual(ledger.transactions, receipts)
        let writes = disk.writes
        try ledger.clearInventory(in: shelf)
        XCTAssertEqual(disk.writes, writes)
        let reopened = store(disk)
        XCTAssertEqual(reopened.book, ledger.book)
        XCTAssertTrue(reopened.book.stockLocations.contains(shelf))
        try reopened.undoTransaction(sale.id)
        XCTAssertEqual(try item(id, in: reopened).quantity(in: caseStock), 4)
        XCTAssertEqual(try item(id, in: reopened).quantity(in: shelf), 0)
        XCTAssertEqual(store(disk).book, reopened.book)
    }

    func testDynamicLocationsScopeBaselinesListDestinationAndCheckedRescanIndependently() throws {
        let disk = Disk(), ledger = store(disk)
        let locations: [ShowInventoryLocation] = [.website(41), .website(42), .website(43), .website(44)]
        let rows = locations.enumerated().map { index, location in
            ShowIncomingCard(card: card(), quantity: index + 1, inventoryLocation: location)
        }
        let listID = UUID()
        let added = try ledger.addOwnedInventory(listID: listID, listName: "Show crates", rows: rows, location: locations[2])
        XCTAssertEqual(added.addedQuantity, 10)
        XCTAssertEqual(added.addedQuantitiesByLocation[locations[3]], 4)
        let again = try ledger.addOwnedInventory(listID: listID, listName: "Show crates", rows: rows, location: locations[0])
        XCTAssertEqual(again.addedQuantity, 0)
        for (index, bin) in locations.enumerated() {
            let id = try XCTUnwrap(bin.websiteID)
            try ledger.reconcileInventory([seed(quantity: index + 1)], sourceLocationID: id,
                snapshotID: snapshot("same marker"), scope: bin)
            XCTAssertEqual(ledger.book.boundInventoryLocation(forWebsiteID: id), bin)
        }
        let bytes = disk.data
        XCTAssertThrowsError(try ledger.reconcileInventory([], sourceLocationID: 42,
            snapshotID: snapshot("wrong destination"), scope: locations[0]))
        XCTAssertEqual(bytes, disk.data)
        let counted = ShowIncomingCard(card: card(), quantity: 2)
        let target = locations[2], retained = locations[1]
        for bin in [target, retained] {
            try ledger.replaceWithOwnedCount([counted], expectedInventory: ledger.inventory(in: bin), expectedRescanID: nil,
                tagCheck: .init(readings: [counted.id: .detected(.individual(200))], approvedTags: [:]), location: bin)
        }
        let keptReport = try XCTUnwrap(ledger.book.rescanTagReport(in: retained))
        let show = try ledger.create(name: "Clear checked cards", startingCents: 0)
        let lot = try XCTUnwrap(ledger.inventory(in: target).first)
        let sale = try ledger.recordTransaction(.init(kind: .sale, outgoing: [.init(inventoryID: lot.id, quantity: 1)],
            saleReceivedCents: 100, location: target), showID: show)
        try ledger.clearInventory(in: target)
        XCTAssertThrowsError(try ledger.undoTransaction(sale.id)) { XCTAssertEqual($0 as? ShowTransactionFailure, .inventoryRescanned) }
        let reopened = store(disk)
        XCTAssertEqual(reopened.book, ledger.book)
        XCTAssertNil(reopened.book.rescanTagReport(in: target))
        XCTAssertEqual(reopened.book.rescanTagReport(in: retained), keptReport)
        for (index, bin) in locations.enumerated() {
            XCTAssertEqual(reopened.inventory(in: bin).reduce(0) { $0 + $1.quantity }, bin == target ? 0 : index + 1)
            XCTAssertEqual(reopened.book.websiteSourceRows(in: bin), [seed(quantity: index + 1)])
        }
    }

    func testDynamicLocationsPreserveV9LegacyScopeAndBlockDuplicateOwnershipOfItsWebsiteID() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 5)], sourceLocationID: 71, scope: .binder)
        XCTAssertEqual(ledger.book.version, 9)
        let old = ledger.book, bytes = disk.data
        let reopened = store(disk)
        XCTAssertEqual(reopened.book, old)
        XCTAssertEqual(bytes, disk.data)
        XCTAssertEqual(reopened.book.boundInventoryLocation(forWebsiteID: 71), .binder)
        XCTAssertThrowsError(try reopened.addOwnedInventory(listID: UUID(), listName: "Wrong scope",
            rows: [.init(card: card())], location: .website(71)))
        XCTAssertEqual(bytes, disk.data)
        try reopened.addOwnedInventory(listID: UUID(), listName: "Other scope",
            rows: [.init(card: card())], location: .website(72))
        XCTAssertEqual(reopened.book.version, 10)
        XCTAssertEqual(Array(reopened.book.costMutations.prefix(old.costMutations.count)), old.costMutations)
        XCTAssertEqual(reopened.book.boundInventoryLocation(forWebsiteID: 72), .website(72))
        XCTAssertNil(reopened.book.websiteSourceRows(in: .website(72)))
        XCTAssertEqual(reopened.inventory(in: .binder), ledger.inventory(in: .binder))
        XCTAssertEqual(store(disk).book, reopened.book)
    }

    func testDynamicLocationsRejectOverallocatedAndTamperedLedgerWithoutWriting() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 3)], sourceLocationID: 61, scope: .website(61))
        var root = try object(disk)
        var stock = try XCTUnwrap(root["inventory"] as? [[String: Any]])
        stock[0]["websiteQuantities"] = ["website:61": 2, "website:62": Int.max]
        root["inventory"] = stock
        try assertRejected(root)
        var journal = try object(disk)
        var mutations = try XCTUnwrap(journal["costMutations"] as? [[String: Any]])
        var changes = try XCTUnwrap(mutations[0]["changes"] as? [[String: Any]])
        var state = try XCTUnwrap(changes[0]["after"] as? [String: Any])
        state["websiteQuantities"] = ["website:62": 3]
        changes[0]["after"] = state; mutations[0]["changes"] = changes; journal["costMutations"] = mutations
        try assertRejected(journal)
    }

    func testScopedWebsiteMergeAdoptsOnlyTheNamedShareOfLegacyStockAndPreservesBasisAfterReopen() throws {
        let disk = Disk(), ledger = store(disk)
        let oldCard = card("731", sku: "00900")
        let webCard = card("p:731", sku: "900")
        try ledger.seedInventory([seed(card: oldCard, quantity: 5)], sourceLocationID: 9)
        let origin = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.setInventoryCost(itemID: origin, totalCostCents: 2_500)
        try ledger.moveInventory(itemID: origin, quantity: 2, from: .topLoaders, to: .binder)
        let untouchedHistory = ledger.book.costMutations
        let marker = snapshot("website refresh")
        let topRows = [seed(card: webCard, quantity: 2)]
        let binderRows = [seed(card: webCard, quantity: 2)]

        // The legacy location was renamed, so its old ID is now the named Top Loaders ID.
        let top = try ledger.reconcileInventory(topRows, sourceLocationID: 9, snapshotID: marker, scope: .topLoaders)
        XCTAssertEqual(top.addedQuantity, 0)
        XCTAssertEqual(top.removedQuantity, 0)
        XCTAssertEqual(top.totalQuantity, 3)
        XCTAssertEqual(try item(origin, in: ledger).quantity(in: .binder), 2)
        XCTAssertEqual(try item(origin, in: ledger).quantity(in: .topLoaders), 1)
        XCTAssertEqual(try item(origin, in: ledger).remainingCostCents, 1_500)
        XCTAssertNil(ledger.book.websiteSourceRows(in: .binder))
        let bytes = disk.data
        XCTAssertThrowsError(try ledger.reconcileInventory(binderRows, sourceLocationID: 9, snapshotID: marker, scope: .binder))
        XCTAssertEqual(bytes, disk.data)

        let binder = try ledger.reconcileInventory(binderRows, sourceLocationID: 10, snapshotID: marker, scope: .binder)
        XCTAssertEqual(binder.addedQuantity, 0)
        XCTAssertEqual(binder.totalQuantity, 2)
        let reopened = store(disk)
        XCTAssertEqual(ledger.book, reopened.book)
        XCTAssertEqual(reopened.inventorySourceLocationID(in: .topLoaders), 9)
        XCTAssertEqual(reopened.inventorySourceLocationID(in: .binder), 10)
        XCTAssertEqual(reopened.book.websiteSourceRows(in: .topLoaders), topRows)
        XCTAssertEqual(reopened.book.websiteSourceRows(in: .binder), binderRows)
        XCTAssertEqual(Array(reopened.book.costMutations.prefix(untouchedHistory.count)), untouchedHistory)
        XCTAssertEqual(reopened.inventory.compactMap(\.remainingCostCents).reduce(0, +), 2_500)
        XCTAssertEqual(reopened.inventory.filter { $0.adoptedFromInventoryID == origin }.count, 2)
        XCTAssertEqual(try item(origin, in: reopened).quantity, 1)
        XCTAssertEqual(try reopened.reconcileInventory(binderRows, sourceLocationID: 10,
            snapshotID: marker, scope: .binder).unchangedSnapshot, true)
    }

    func testScopedWebsiteReplaceLeavesOtherCopiesOfSameLotAvailableForSaleUndo() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 5)], sourceLocationID: 15, scope: .topLoaders)
        let origin = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.setInventoryCost(itemID: origin, totalCostCents: 1_000)
        try ledger.moveInventory(itemID: origin, quantity: 2, from: .topLoaders, to: .binder)
        let showID = try ledger.create(name: "Scoped sale", startingCents: 10_000)
        let sale = try ledger.recordTransaction(.init(kind: .sale, outgoing: [.init(inventoryID: origin, quantity: 1)],
            saleReceivedCents: 500), showID: showID)
        let cash = ledger.book.shows
        let beforeFailure = disk.data
        disk.fail = true
        XCTAssertThrowsError(try ledger.reconcileInventory([], sourceLocationID: 16,
            snapshotID: snapshot("empty binder"), mode: .replace, scope: .binder))
        XCTAssertEqual(disk.data, beforeFailure)
        XCTAssertNil(ledger.lastInventorySnapshotID(in: .binder))
        disk.fail = false
        let result = try ledger.reconcileInventory([], sourceLocationID: 16,
            snapshotID: snapshot("empty binder"), mode: .replace, scope: .binder)
        XCTAssertEqual(result.totalQuantity, 0)
        XCTAssertEqual(result.removedQuantity, 2)
        XCTAssertEqual(try item(origin, in: ledger).quantity(in: .topLoaders), 2)
        XCTAssertEqual(try item(origin, in: ledger).remainingCostCents, 400)
        XCTAssertEqual(ledger.book.shows, cash)
        try ledger.undoTransaction(sale.id)
        let reopened = store(disk)
        XCTAssertEqual(reopened.book, ledger.book)
        XCTAssertEqual(reopened.book.websiteSourceRows(in: .binder), [])
        XCTAssertEqual(reopened.book.websiteSourceRows(in: .topLoaders), [seed(quantity: 5)])
        XCTAssertEqual(try item(origin, in: reopened).quantity(in: .topLoaders), 3)
        XCTAssertEqual(try item(origin, in: reopened).remainingCostCents, 600)
    }

    func testScopedWebsiteRefreshOfSameSKUUnderCanonicalProductIDBlocksUndoOfEarlierSale() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(card: card("731", sku: "00900"))], sourceLocationID: 15, scope: .topLoaders)
        let origin = try XCTUnwrap(ledger.inventory.first?.id)
        let showID = try ledger.create(name: "Scoped Undo", startingCents: 1_000)
        let sale = try ledger.recordTransaction(.init(kind: .sale, outgoing: [.init(inventoryID: origin, quantity: 1)],
            saleReceivedCents: 500), showID: showID)
        try ledger.addOwnedInventory(listID: UUID(), listName: "Independent copies",
            rows: [.init(card: card("731", sku: "00900"))])
        let local = try XCTUnwrap(ledger.inventory.first { $0.acquiredByListAdditionID != nil })
        let refresh = try ledger.reconcileInventory([seed(card: card("p:731", sku: "900"))], sourceLocationID: 15,
            snapshotID: snapshot("fresh canonical row"), scope: .topLoaders)
        XCTAssertEqual(refresh.addedQuantity, 1)
        XCTAssertEqual(try item(local.id, in: ledger), local, "A representation change is not website growth eligible for adoption.")
        let reopened = store(disk)
        XCTAssertEqual(reopened.book, ledger.book)
        XCTAssertThrowsError(try reopened.undoTransaction(sale.id)) {
            XCTAssertEqual($0 as? ShowTransactionFailure, .inventoryReconciled)
        }
    }

    func testScopedWebsiteIndependentBaselinesProtectLocalAdditionsAndRejectDamagedScope() throws {
        let disk = Disk(), ledger = store(disk)
        let top = [seed(quantity: 1)], binder = [seed(quantity: 3)]
        try ledger.seedInventory(top, sourceLocationID: 15, scope: .topLoaders)
        try ledger.seedInventory(binder, sourceLocationID: 16, scope: .binder)
        let basis = ledger.inventory
        try ledger.seedInventory([seed(quantity: 10)], sourceLocationID: 15, scope: .topLoaders)
        XCTAssertEqual(ledger.inventory, basis)
        XCTAssertThrowsError(try ledger.seedInventory([], sourceLocationID: 15, scope: .binder))
        XCTAssertThrowsError(try ledger.reconcileInventory([], sourceLocationID: 15,
            snapshotID: snapshot("stale combined marker")))
        let listID = UUID()
        try ledger.addOwnedInventory(listID: listID, listName: "New cards", rows: [.init(card: card(), quantity: 4)], location: .binder)
        let owned = try XCTUnwrap(ledger.inventory.first { $0.acquiredByListAdditionID != nil })
        let added = try ledger.reconcileInventory([seed(quantity: 4)], sourceLocationID: 16,
            snapshotID: snapshot("one uploaded"), scope: .binder)
        XCTAssertEqual(added.addedQuantity, 0)
        XCTAssertEqual(added.totalQuantity, 7)
        XCTAssertEqual(try item(owned.id, in: ledger).quantity, 3)
        XCTAssertEqual(ledger.book.websiteSourceRows(in: .topLoaders), top)
        let reopened = store(disk)
        XCTAssertEqual(reopened.book, ledger.book)
        var json = try object(disk)
        var events = try XCTUnwrap(json["inventoryReconciliations"] as? [[String: Any]])
        events[0].removeValue(forKey: "scope")
        json["inventoryReconciliations"] = events
        try assertRejected(json)
    }

    private func writeHistoricalCountWithoutSnapshot(_ operation: UUID, to disk: Disk, version: Int) throws {
        var json = try object(disk)
        var mutations = try XCTUnwrap(json["costMutations"] as? [[String: Any]])
        let index = try XCTUnwrap(mutations.firstIndex { ($0["operationID"] as? String)?.lowercased() == operation.uuidString.lowercased() })
        mutations[index].removeValue(forKey: "scanSource")
        if version == 6 { mutations[index].removeValue(forKey: "physicalLocation") }
        json["costMutations"] = mutations
        json["version"] = version
        json.removeValue(forKey: "websiteLocationSchema")
        json.removeValue(forKey: "firstScopedWebsiteReconciliation")
        json.removeValue(forKey: "firstSKURecountPosition")
        json.removeValue(forKey: "rescanMatchingSchema")
        if version == 6 { json.removeValue(forKey: "inventoryLocationSchema") }
        disk.data = try JSONSerialization.data(withJSONObject: json)
    }

    private func assertRejected(_ value: [String: Any], file: StaticString = #filePath,
                                line: UInt = #line) throws {
        let disk = Disk()
        disk.data = try JSONSerialization.data(withJSONObject: value)
        let original = disk.data, ledger = store(disk)
        XCTAssertFalse(ledger.isLoaded, file: file, line: line)
        XCTAssertThrowsError(try ledger.reconcileInventory([seed()], sourceLocationID: 9,
            snapshotID: snapshot("replacement")), file: file, line: line)
        XCTAssertEqual(disk.data, original, file: file, line: line)
        XCTAssertEqual(disk.writes, 0, file: file, line: line)
    }

    private func legacyReplaceRetainingKnownLocalPurchase(_ disk: Disk) throws
        -> (ledger: ShowBudgetStore, showID: UUID, purchase: ShowTransactionReceipt, localID: UUID) {
        let ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 2)], sourceLocationID: 9)
        let sourceID = try XCTUnwrap(ledger.inventory.first?.id)
        let showID = try ledger.create(name: "Legacy overlapping local stock", startingCents: 30_000)
        let purchase = try ledger.recordTransaction(.init(kind: .purchase,
            incoming: [.init(card: card(), quantity: 2)], incomingValueCents: 1_400), showID: showID)
        let localID = try XCTUnwrap(purchase.incoming.first?.inventoryID)
        var historical = ledger.book
        let event = ShowInventoryReconciliation(id: UUID(), sourceLocationID: 9,
            snapshotID: snapshot("historical website retains known matching purchase"), recordedAt: disk.now,
            sourceRows: [seed(quantity: 2)], createdInventoryIDs: [])
        let before = historical.inventory
        let plan = try ShowInventoryReconciliationMath.plan(event, inventory: before)
        historical.inventory = plan.inventory
        historical.inventoryReconciliations.append(event)
        historical.costMutations.append(try .capturing(kind: .reconciliation, operationID: event.id,
            recordedAt: event.recordedAt, itemIDs: plan.changedIDs, before: before, after: plan.inventory))
        try historical.validate()
        disk.data = try JSONEncoder().encode(historical)
        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertNil(reopened.inventoryReconciliations.last?.mode)
        XCTAssertEqual(try item(sourceID, in: reopened).quantity, 0)
        XCTAssertEqual(try item(localID, in: reopened).quantity, 2)
        XCTAssertEqual(try item(localID, in: reopened).remainingCostCents, 1_400)
        return (reopened, showID, purchase, localID)
    }

    func testRescanPreservesKnownAcquisitionAndReplacesPhysicalCountsAcrossVariants() throws {
        let disk = Disk(), ledger = store(disk)
        let showID = try ledger.create(name: "Show", startingCents: 30_000)
        let purchase = try ledger.recordTransaction(.init(kind: .purchase,
            incoming: [.init(card: card(), quantity: 3)], incomingValueCents: 2_101), showID: showID)
        let lotID = try XCTUnwrap(purchase.incoming.first?.inventoryID)
        try ledger.seedInventory([seed(1, card: card("removed", sku: "200"), quantity: 2),
                                  seed(2, card: card("retained", sku: "300"), quantity: 1)], sourceLocationID: 9)
        let sources = ledger.book.shows
        let original = ledger.inventory
        var foil = card(sku: nil)
        foil.identity.printing = "Foil"
        try ledger.replaceWithOwnedCount([
            .init(card: card(sku: nil)), .init(card: card(sku: nil)),
            .init(card: foil), .init(card: card(condition: "Lightly Played", sku: nil)),
            .init(card: card(language: "Japanese", sku: nil)),
            .init(card: card("retained", sku: nil))
        ], expectedInventory: original, expectedRescanID: nil)

        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertNotNil(reopened.lastInventoryRescanID)
        XCTAssertEqual(reopened.transactions, [purchase])
        XCTAssertEqual(reopened.book.shows, sources)
        XCTAssertEqual(reopened.inventorySourceLocationID, 9)
        XCTAssertTrue(reopened.inventoryListAdditions.isEmpty)
        XCTAssertEqual(total(reopened), 6)
        XCTAssertEqual(try item(lotID, in: reopened).quantity, 2)
        XCTAssertEqual(try item(lotID, in: reopened).remainingCostCents, 1_400)
        XCTAssertEqual(try item(lotID, in: reopened).acquiredByTransactionID, purchase.id)
        XCTAssertEqual(reopened.inventory.first { $0.sourceInventoryID == 1 }?.quantity, 0)
        XCTAssertEqual(reopened.inventory.first { $0.sourceInventoryID == 2 }?.quantity, 1)
        let newStock = reopened.inventory.filter { $0.acquiredByRescanID != nil }
        XCTAssertEqual(Set(newStock.map { $0.card.identity }), Set([
            foil.identity, card(condition: "Lightly Played", sku: nil).identity,
            card(language: "Japanese", sku: nil).identity
        ]))
        XCTAssertTrue(newStock.allSatisfy { $0.quantity == 1 && $0.isLocalAcquisition && $0.remainingCostCents == nil })
        XCTAssertThrowsError(try reopened.undoTransaction(purchase.id)) {
            XCTAssertEqual($0 as? ShowTransactionFailure, .inventoryRescanned)
        }
        let newLot = try XCTUnwrap(newStock.first)
        let sale = try reopened.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: newLot.id, quantity: 1)], saleReceivedCents: 100), showID: showID)
        try reopened.undoTransaction(sale.id)
        XCTAssertEqual(total(store(disk)), 6)
    }

    func testReplacementSourceKeepsItsRowsAfterSaleAndAddsOnlyNewScans() throws {
        let disk = Disk(), ledger = store(disk)
        let showID = try ledger.create(name: "Show", startingCents: 10_000)
        try ledger.seedInventory([seed(quantity: 2)], sourceLocationID: 9)
        let lot = try XCTUnwrap(ledger.inventory.first)
        let first = ShowIncomingCard(card: card(sku: nil))
        let second = ShowIncomingCard(card: card(sku: nil))
        let sourceID = UUID(), operation = UUID()
        let check = ShowRescanTagCheck(readings: [first.id: .detected(.individual(200))], approvedTags: [:])
        try ledger.replaceWithOwnedCount([first, second], expectedInventory: ledger.inventory, expectedRescanID: nil,
            tagCheck: check, operationID: operation, sourceListID: sourceID, sourceListName: "Saturday scan", sourceGame: "Pokémon")
        let sale = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: lot.id, quantity: 2)], saleReceivedCents: 200), showID: showID)
        let new = ShowIncomingCard(card: card("new"))
        let added = try ledger.addOwnedInventory(listID: sourceID, listName: "Saturday scan", rows: [first, second, new],
            source: .showScan, tagCheck: .init(readings: [new.id: .detected(.individual(500))], approvedTags: [:]))

        XCTAssertEqual(added.addedQuantity, 1)
        XCTAssertEqual(added.alreadyAddedQuantity, 2)
        let reopened = store(disk)
        XCTAssertEqual(total(reopened), 1)
        XCTAssertEqual(reopened.transactions, [sale])
        XCTAssertEqual(reopened.scanSources.map(\.id), [sourceID])
        let source = try XCTUnwrap(reopened.scanSources.first)
        XCTAssertEqual(source.name, "Saturday scan")
        XCTAssertEqual(source.quantity, 3)
        XCTAssertFalse(source.isRecoveredCount)
        XCTAssertEqual(reopened.scanSourceRows(for: sourceID), [first, second, new])
        XCTAssertEqual(reopened.scanSourcePrices(for: sourceID), [first.id: .individual(200), new.id: .individual(500)])
        XCTAssertNil(reopened.scanSourceName(for: lot))
        let addedLot = try XCTUnwrap(reopened.inventory.first { $0.card.identity == new.card.identity })
        XCTAssertEqual(reopened.scanSourceName(for: addedLot), "Saturday scan")
    }

    func testLegacyRescanSourceRecoversHistoricalStockWithoutPersonalListOrLaterImports() throws {
        let disk = Disk(), ledger = store(disk)
        let operation = UUID()
        try ledger.replaceWithOwnedCount([.init(card: card("old"), quantity: 21)], expectedInventory: [],
            expectedRescanID: nil, operationID: operation)
        try writeHistoricalCountWithoutSnapshot(operation, to: disk, version: 6)
        ledger.reload()
        XCTAssertTrue(ledger.isLoaded)
        disk.now.addTimeInterval(10)
        try ledger.seedInventory([seed(1, card: card("later website"), quantity: 5)], sourceLocationID: 9)
        try ledger.addOwnedInventory(listID: UUID(), listName: "Ordinary saved list", rows: [.init(card: card("personal scan"))])
        let recovered = try XCTUnwrap(ledger.scanSources.first)
        XCTAssertEqual(ledger.scanSources.count, 1)
        XCTAssertEqual(recovered.id, operation)
        XCTAssertTrue(recovered.isRecoveredCount)
        XCTAssertEqual(recovered.quantity, 21)
        let original = try XCTUnwrap(ledger.scanSourceRows(for: operation).first)
        XCTAssertEqual(original.quantity, 21)
        XCTAssertEqual(original.card.identity.productID, "old")
        let extra = ShowIncomingCard(card: card("later scan"))
        try ledger.addOwnedInventory(listID: operation, listName: recovered.name, rows: [extra], source: .showScan)
        let reopened = store(disk)
        XCTAssertEqual(reopened.scanSourceRows(for: operation), [original, extra])
        XCTAssertEqual(reopened.scanSources.first?.quantity, 22)
        XCTAssertEqual(total(reopened), 28)
    }

    func testCheckedSourceSurvivesFirstWebsiteSeedAfterCountAtSameClockTime() throws {
        let disk = Disk(), ledger = store(disk)
        let row = ShowIncomingCard(card: card("scanned")), sourceID = UUID(), operationID = UUID()
        try ledger.replaceWithOwnedCount([row], expectedInventory: [], expectedRescanID: nil,
            tagCheck: .init(readings: [row.id: .detected(.individual(200))], approvedTags: [:]),
            operationID: operationID, sourceListID: sourceID, sourceListName: "Show scan", sourceGame: "Pokémon")
        try ledger.seedInventory([seed(3, card: card("website"), quantity: 4)], sourceLocationID: 9)
        XCTAssertEqual(total(store(disk)), 5)
        XCTAssertEqual(store(disk).scanSourceRows(for: sourceID), [row])

        var root = try object(disk)
        var mutations = try XCTUnwrap(root["costMutations"] as? [[String: Any]])
        var storedSource = try XCTUnwrap(mutations[0]["scanSource"] as? [String: Any])
        var rows = try XCTUnwrap(storedSource["rows"] as? [[String: Any]])
        rows[0]["quantity"] = 2
        storedSource["rows"] = rows
        mutations[0]["scanSource"] = storedSource
        root["costMutations"] = mutations
        try assertRejected(root)

        mutations[0].removeValue(forKey: "finishedScan")
        mutations[0].removeValue(forKey: "baselineCountAtRescan")
        root["costMutations"] = mutations
        disk.data = try JSONSerialization.data(withJSONObject: root)
        try writeHistoricalCountWithoutSnapshot(operationID, to: disk, version: 6)
        let legacy = store(disk)
        XCTAssertTrue(legacy.isLoaded)
        let recovered = try XCTUnwrap(legacy.scanSourceRows(for: operationID).first)
        XCTAssertEqual(legacy.scanSources.first?.quantity, 1)
        XCTAssertEqual(recovered.card, row.card)
        XCTAssertEqual(legacy.scanSourcePrices(for: operationID)[recovered.id], .individual(200))
    }

    func testOptionalTagCheckRoutesCopiesAndCommitsWithStock() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 4)], sourceLocationID: 9)
        let lot = try XCTUnwrap(ledger.inventory.first)
        let keep = ShowIncomingCard(card: card(price: Decimal(string: "2.99"), sku: nil))
        let replace = ShowIncomingCard(card: card(price: Decimal(string: "6.01"), sku: nil))
        let extraCopies = ShowIncomingCard(card: card(sku: nil), quantity: 2)
        let new = ShowIncomingCard(card: card("unpriced", price: nil, sku: "200"))
        let rows = [keep, replace, extraCopies, new]
        let check = ShowRescanTagCheck(readings: [
            keep.id: .detected(.individual(200)),
            replace.id: .detected(.individual(500)),
            extraCopies.id: .uncertain,
            new.id: .detected(.individual(200))
        ], approvedTags: [lot.id: .individual(200)])

        try ledger.replaceWithOwnedCount(rows, expectedInventory: ledger.inventory, expectedRescanID: nil, tagCheck: check)
        let saved = store(disk)
        let report = try XCTUnwrap(saved.book.rescanTagReport)
        XCTAssertEqual(report.rescanID, saved.lastInventoryRescanID)
        let mixed = try XCTUnwrap(report.rows.first { $0.inventoryID == lot.id })
        XCTAssertEqual([mixed.keep, mixed.replace, mixed.review], [1, 1, 2])
        XCTAssertEqual(mixed.approvedTag, .individual(200))
        XCTAssertEqual(mixed.matchingStickers, [.init(tag: .individual(200), copies: 1)])
        XCTAssertEqual(mixed.replacementStickers, [.init(tag: .individual(500), copies: 1)])
        XCTAssertEqual(mixed.replacementMarketPrice, Decimal(string: "6.01"))
        let newLot = try XCTUnwrap(saved.inventory.first { $0.card.identity.productID == "unpriced" })
        let unpriced = try XCTUnwrap(report.rows.first { $0.inventoryID == newLot.id })
        XCTAssertEqual([unpriced.keep, unpriced.replace, unpriced.review], [0, 0, 1])
        XCTAssertEqual(unpriced.reviewStickers, [.init(tag: .individual(200), copies: 1)])

        let legacyDisk = Disk()
        var legacy = try object(disk)
        var legacyReport = try XCTUnwrap(legacy["rescanTagReport"] as? [String: Any])
        let savedRows = try XCTUnwrap(legacyReport["rows"] as? [[String: Any]])
        legacyReport["rows"] = savedRows.map { row in
            var row = row
            row.removeValue(forKey: "detectedTags")
            row.removeValue(forKey: "marketReads")
            return row
        }
        legacy["rescanTagReport"] = legacyReport
        legacyDisk.data = try JSONSerialization.data(withJSONObject: legacy)
        let legacyStore = store(legacyDisk)
        XCTAssertTrue(legacyStore.isLoaded)
        let legacyRows = try XCTUnwrap(legacyStore.book.rescanTagReport?.rows)
        XCTAssertEqual(legacyRows.map(\.review), report.rows.map(\.review))
        XCTAssertTrue(legacyRows.allSatisfy { $0.detectedTags == nil })

        disk.fail = true
        XCTAssertThrowsError(try saved.replaceWithOwnedCount(rows, expectedInventory: saved.inventory,
            expectedRescanID: report.rescanID))
        XCTAssertEqual(store(disk).book.rescanTagReport, report)
        disk.fail = false
        try saved.replaceWithOwnedCount(rows, expectedInventory: saved.inventory, expectedRescanID: report.rescanID)
        XCTAssertNil(store(disk).book.rescanTagReport)
    }

    func testTagCheckUsesOneReadingPerPhysicalCopyEvenWhenPriorApprovalsDiffer() throws {
        let first = ShowInventoryItem(card: card(), quantity: 1)
        let second = ShowInventoryItem(card: card(), quantity: 2)
        let row = ShowIncomingCard(card: card(price: Decimal(string: "1.50")), quantity: 3)
        let id = UUID()
        let readings: [UUID: ScannerPriceTagReading] = [row.id: .detected(.twoForOne)]
        let check = ShowRescanTagCheck(readings: readings, approvedTags: [first.id: .twoForOne, second.id: .twoForOne])
        let same = check.report(rescanID: id, scanned: [row], inventory: [first, second])
        XCTAssertEqual(same.rows.map(\.keep), [1, 0])
        XCTAssertEqual(same.rows.map(\.review), [0, 2])
        XCTAssertEqual(same.rows.first?.matchingStickers, [.init(tag: .twoForOne, copies: 1)])

        let conflict = ShowRescanTagCheck(readings: readings,
            approvedTags: [first.id: .twoForOne, second.id: .individual(200)])
        let differingApprovals = conflict.report(rescanID: id, scanned: [row], inventory: [first, second])
        XCTAssertEqual(differingApprovals.rows.map(\.keep), [1, 0])
        XCTAssertEqual(differingApprovals.rows.map(\.review), [0, 2])
    }

    func testCheckedRecountRoutesExactSKUReadsAndDoesNotRepeatAReadForExtraCopies() throws {
        let disk = Disk(), ledger = store(disk)
        let firstCard = card("p:42", price: 5, sku: "100")
        let secondCard = card("p:42", price: 8, sku: "200")
        try ledger.seedInventory([seed(1, card: firstCard), seed(2, card: secondCard)], sourceLocationID: 9)
        let firstLot = try XCTUnwrap(ledger.inventory.first { $0.card.identity.skuID == "100" })
        let secondLot = try XCTUnwrap(ledger.inventory.first { $0.card.identity.skuID == "200" })
        try ledger.setInventoryCost(itemID: firstLot.id, totalCostCents: 375)
        let second = ShowIncomingCard(card: secondCard, quantity: 2)
        let first = ShowIncomingCard(card: firstCard)
        let check = ShowRescanTagCheck(readings: [
            second.id: .detected(.individual(400)), first.id: .detected(.individual(500))
        ], approvedTags: [:])
        let source = UUID()
        try ledger.replaceWithOwnedCount([second, first], expectedInventory: ledger.inventory,
            expectedRescanID: nil, tagCheck: check, sourceListID: source, sourceListName: "SKU count")

        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertEqual(reopened.scanSourceRows(for: source), [second, first])
        XCTAssertEqual(try item(firstLot.id, in: reopened).remainingCostCents, 375)
        let added = try XCTUnwrap(reopened.inventory.first { $0.acquiredByRescanID != nil })
        XCTAssertEqual(added.card.identity.skuID, "200")
        XCTAssertEqual(added.quantity, 1)
        let report = try XCTUnwrap(reopened.book.rescanTagReport)
        let firstResult = try XCTUnwrap(report.rows.first { $0.id == firstLot.id })
        let secondResult = try XCTUnwrap(report.rows.first { $0.id == secondLot.id })
        let addedResult = try XCTUnwrap(report.rows.first { $0.id == added.id })
        XCTAssertEqual(firstResult.matchingStickers, [.init(tag: .individual(500), copies: 1)])
        XCTAssertEqual(secondResult.replacementStickers, [.init(tag: .individual(400), copies: 1)])
        XCTAssertEqual([addedResult.keep, addedResult.replace, addedResult.review], [0, 0, 1])
        XCTAssertNil(addedResult.detectedTags)
    }

    func testCheckedRecountRoutesMissingSKUOnlyToUnambiguousVariantStock() throws {
        let disk = Disk(), ledger = store(disk)
        let firstCard = card("p:42", price: 5, sku: "100")
        try ledger.seedInventory([
            seed(1, card: firstCard, quantity: 2),
            seed(2, card: card("p:42", sku: "200")),
            seed(3, card: card("p:43", sku: "300"))
        ], sourceLocationID: 9)
        let firstLot = try XCTUnwrap(ledger.inventory.first { $0.sourceInventoryID == 1 })
        let secondLot = try XCTUnwrap(ledger.inventory.first { $0.sourceInventoryID == 2 })
        let uniqueLot = try XCTUnwrap(ledger.inventory.first { $0.sourceInventoryID == 3 })
        let binderCard = card("p:43", sku: "400")
        try ledger.addOwnedInventory(listID: UUID(), listName: "Binder cards", rows: [.init(card: binderCard)],
            location: .binder)
        let ambiguous = ShowIncomingCard(card: card("p:42", price: 6, sku: nil))
        let exact = ShowIncomingCard(card: firstCard)
        let unique = ShowIncomingCard(card: card("p:43", price: 7, sku: nil))
        let source = UUID()
        try ledger.replaceWithOwnedCount([ambiguous, exact, unique], expectedInventory: ledger.inventory(in: .topLoaders),
            expectedRescanID: nil, tagCheck: .init(readings: [
                ambiguous.id: .detected(.individual(200)), exact.id: .detected(.individual(500)),
                unique.id: .detected(.individual(700))
            ], approvedTags: [:]), sourceListID: source, sourceListName: "Mixed SKU count")

        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertEqual(reopened.scanSourceRows(for: source), [ambiguous, exact, unique])
        XCTAssertEqual(try item(firstLot.id, in: reopened).quantity, 1)
        XCTAssertEqual(try item(secondLot.id, in: reopened).quantity, 0)
        XCTAssertEqual(try item(uniqueLot.id, in: reopened).quantity, 1)
        XCTAssertEqual(reopened.inventory(in: .binder).map(\.card), [binderCard])
        let unresolved = try XCTUnwrap(reopened.inventory.first { $0.acquiredByRescanID != nil })
        XCTAssertEqual(unresolved.card.identity.productID, "p:42")
        XCTAssertNil(unresolved.card.identity.skuID)
        XCTAssertEqual(unresolved.quantity, 1)
        let report = try XCTUnwrap(reopened.book.rescanTagReport)
        XCTAssertEqual(report.rows.first { $0.id == firstLot.id }?.matchingStickers,
            [.init(tag: .individual(500), copies: 1)])
        XCTAssertEqual(report.rows.first { $0.id == uniqueLot.id }?.matchingStickers,
            [.init(tag: .individual(700), copies: 1)])
        XCTAssertEqual(report.rows.first { $0.id == unresolved.id }?.replacementStickers,
            [.init(tag: .individual(200), copies: 1)])
        XCTAssertFalse(report.rows.contains { $0.id == secondLot.id })
    }

    func testCheckedRecountGivesConfirmedCopyTheExistingLotAheadOfAnEarlierMissingSKU() throws {
        let disk = Disk(), ledger = store(disk)
        let known = card("p:42", price: 5, sku: "100")
        try ledger.seedInventory([seed(card: known)], sourceLocationID: 9)
        let existing = try XCTUnwrap(ledger.inventory.first)
        let missing = ShowIncomingCard(card: card("p:42", price: 5, sku: nil))
        let exact = ShowIncomingCard(card: known)
        try ledger.replaceWithOwnedCount([missing, exact], expectedInventory: ledger.inventory,
            expectedRescanID: nil, tagCheck: .init(readings: [
                missing.id: .detected(.individual(100)), exact.id: .detected(.individual(500))
            ], approvedTags: [:]), sourceListID: UUID(), sourceListName: "Exact copy first")

        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        let added = try XCTUnwrap(reopened.inventory.first { $0.acquiredByRescanID != nil })
        XCTAssertNil(added.card.identity.skuID)
        let report = try XCTUnwrap(reopened.book.rescanTagReport)
        XCTAssertEqual(report.rows.first { $0.id == existing.id }?.matchingStickers,
            [.init(tag: .individual(500), copies: 1)])
        XCTAssertEqual(report.rows.first { $0.id == added.id }?.replacementStickers,
            [.init(tag: .individual(100), copies: 1)])
    }

    func testCheckedRecountsKeepStickerRoutingAfterAnOlderLotGainsAConfirmedSKU() throws {
        let disk = Disk(), ledger = store(disk)
        let original = card("p:42", sku: nil)
        try ledger.seedInventory([seed(card: original)], sourceLocationID: 9)
        let lot = try XCTUnwrap(ledger.inventory.first)
        try ledger.setInventoryCost(itemID: lot.id, totalCostCents: 375)
        let firstCard = card("p:42", price: 5, sku: "100")
        let first = ShowIncomingCard(card: firstCard)
        try ledger.replaceWithOwnedCount([first], expectedInventory: ledger.inventory,
            expectedRescanID: nil, tagCheck: .init(readings: [first.id: .detected(.individual(500))], approvedTags: [:]),
            sourceListID: UUID(), sourceListName: "Confirmed historical copy")

        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        let confirmed = try item(lot.id, in: reopened)
        XCTAssertEqual(confirmed.card, original)
        XCTAssertEqual(confirmed.recountCard.identity.skuID, "100")
        XCTAssertEqual(confirmed.remainingCostCents, 375)
        XCTAssertEqual(reopened.book.rescanTagReport?.rows.first?.matchingStickers,
            [.init(tag: .individual(500), copies: 1)])

        let other = ShowIncomingCard(card: card("p:42", price: 8, sku: "200"))
        let matched = ShowIncomingCard(card: firstCard)
        try reopened.replaceWithOwnedCount([other, matched], expectedInventory: reopened.inventory,
            expectedRescanID: reopened.lastInventoryRescanID, tagCheck: .init(readings: [
                other.id: .detected(.individual(800)), matched.id: .detected(.individual(200))
            ], approvedTags: [:]), sourceListID: UUID(), sourceListName: "Two confirmed SKUs")

        let restored = store(disk)
        XCTAssertTrue(restored.isLoaded)
        XCTAssertEqual(try item(lot.id, in: restored).remainingCostCents, 375)
        let added = try XCTUnwrap(restored.inventory.first { $0.card.identity.skuID == "200" })
        let report = try XCTUnwrap(restored.book.rescanTagReport)
        XCTAssertEqual(report.rows.first { $0.id == lot.id }?.replacementStickers,
            [.init(tag: .individual(200), copies: 1)])
        XCTAssertEqual(report.rows.first { $0.id == added.id }?.matchingStickers,
            [.init(tag: .individual(800), copies: 1)])
    }

    func testOlderCheckedSnapshotRetainsHistoricalVariantOnlyMatching() throws {
        let disk = Disk(), ledger = store(disk)
        let counted = card("p:42", price: 5, sku: "200")
        try ledger.seedInventory([seed(card: counted)], sourceLocationID: 9)
        let kept = try XCTUnwrap(ledger.inventory.first)
        let row = ShowIncomingCard(card: counted)
        let source = UUID()
        try ledger.replaceWithOwnedCount([row], expectedInventory: ledger.inventory,
            expectedRescanID: nil, tagCheck: .init(readings: [row.id: .detected(.individual(500))], approvedTags: [:]),
            sourceListID: source, sourceListName: "Older count")

        var json = try object(disk)
        var mutations = try XCTUnwrap(json["costMutations"] as? [[String: Any]])
        let index = try XCTUnwrap(mutations.indices.last)
        var storedSource = try XCTUnwrap(mutations[index]["scanSource"] as? [String: Any])
        XCTAssertNotNil(storedSource["matchingPolicy"])
        var rows = try XCTUnwrap(storedSource["rows"] as? [[String: Any]])
        var storedCard = try XCTUnwrap(rows[0]["card"] as? [String: Any])
        var identity = try XCTUnwrap(storedCard["identity"] as? [String: Any])
        identity["skuID"] = "100"
        storedCard["identity"] = identity
        rows[0]["card"] = storedCard
        storedSource["rows"] = rows
        mutations[index]["scanSource"] = storedSource
        json["costMutations"] = mutations
        try assertRejected(json)

        // Historical counters could retain a lot with a different SKU when the
        // rest of the variant matched. Their stored report remains readable.
        storedSource.removeValue(forKey: "matchingPolicy")
        mutations[index]["scanSource"] = storedSource
        json["costMutations"] = mutations
        try assertRejected(json)
        json["version"] = 6
        for key in ["firstSKURecountPosition", "rescanMatchingSchema", "inventoryLocationSchema"] {
            json.removeValue(forKey: key)
        }
        disk.data = try JSONSerialization.data(withJSONObject: json)
        let historical = store(disk)
        XCTAssertTrue(historical.isLoaded)
        XCTAssertEqual(try item(kept.id, in: historical).card.identity.skuID, "200")
        XCTAssertEqual(historical.scanSourceRows(for: source).first?.card.identity.skuID, "100")
        XCTAssertEqual(historical.book.rescanTagReport?.rows.first?.matchingStickers,
            [.init(tag: .individual(500), copies: 1)])
    }

    func testTagCheckGroupsObservedAmountsWithoutApprovingUnpricedStock() throws {
        let lot = ShowInventoryItem(card: card(), quantity: 5)
        let one = ShowIncomingCard(card: card(price: nil), quantity: 2)
        let two = ShowIncomingCard(card: card(price: nil))
        let bulk = ShowIncomingCard(card: card(price: nil))
        let manual = ShowIncomingCard(card: card())
        let check = ShowRescanTagCheck(readings: [
            one.id: .detected(.individual(200)), two.id: .detected(.individual(200)), bulk.id: .detected(.twoForOne)
        ], approvedTags: [:])
        let report = check.report(rescanID: UUID(), scanned: [one, two, bulk, manual], inventory: [lot])
        let result = try XCTUnwrap(report.rows.first)
        XCTAssertNil(result.approvedTag)
        XCTAssertEqual(result.review, 5)
        XCTAssertEqual(result.reviewStickers,
            [.init(tag: .twoForOne, copies: 1), .init(tag: .individual(200), copies: 2)])
        try report.validate(stock: [lot.id: ShowCostStockState(lot)])
        var excessive = try XCTUnwrap(report.rows.first)
        excessive.detectedTags = [.init(tag: .twoForOne, copies: 3), .init(tag: .individual(200), copies: 3)]
        XCTAssertThrowsError(try ShowRescanTagReport(rescanID: report.rescanID, rows: [excessive])
            .validate(stock: [lot.id: ShowCostStockState(lot)]))
    }

    func testMarketStickerToleranceUsesRoundedCentsAndDistinguishesZeroFromUnknown() throws {
        let cases: [(StickerPrice, String?, Int64?, ShowMarketStickerRead.Disposition)] = [
            (.individual(1_100), "9.995", 1_000, .keep),
            (.individual(1_100), "9.994", 999, .replace),
            (.individual(900), "10.00", 1_000, .keep),
            (.individual(900), "10.01", 1_001, .replace),
            (.twoForOne, "1.50", 150, .keep),
            (.twoForOne, "1.51", 151, .replace),
            (.individual(100), "0", 0, .keep),
            (.individual(200), "0", 0, .replace),
            (.individual(100), nil, nil, .review),
            (.individual(100), "-1", nil, .review)
        ]
        for (sticker, market, cents, expected) in cases {
            let read = try XCTUnwrap(ShowMarketStickerRead(reading: .detected(sticker),
                marketPrice: market.flatMap { Decimal(string: $0) }))
            XCTAssertEqual(read.marketCents, cents)
            XCTAssertEqual(read.disposition, expected)
        }
        XCTAssertNil(ShowMarketStickerRead(reading: .uncertain, marketPrice: 10))
    }

    func testMarketComparisonRetainsActualStickerBelowToleranceAndReplacesStaleApprovedPrice() throws {
        let lot = ShowInventoryItem(card: card(price: 20), quantity: 4)
        let keep = ShowIncomingCard(card: card(price: 5))
        let replace = ShowIncomingCard(card: card(price: 5), quantity: 2)
        let unknown = ShowIncomingCard(card: card(price: nil))
        let check = ShowRescanTagCheck(readings: [
            keep.id: .detected(.individual(400)), replace.id: .detected(.individual(700)),
            unknown.id: .detected(.individual(400))
        ], approvedTags: [lot.id: .individual(700)])
        let report = check.report(rescanID: UUID(), scanned: [keep, replace, unknown], inventory: [lot])
        let row = try XCTUnwrap(report.rows.first)
        XCTAssertEqual([row.keep, row.replace, row.review], [1, 1, 2])
        XCTAssertEqual(row.matchingStickers, [.init(tag: .individual(400), copies: 1)])
        XCTAssertEqual(row.replacementStickers, [.init(tag: .individual(700), copies: 1)])
        XCTAssertEqual(row.reviewStickers, [.init(tag: .individual(400), copies: 1)])
        XCTAssertEqual(row.approvedTag, .individual(700))
        XCTAssertEqual(row.replacementMarketPrice, 5)
        try report.validate(stock: [lot.id: ShowCostStockState(lot)])
    }

    func testFinishedScanSummariesRetainOriginalCountsAndSeparateContinuationsOnReload() throws {
        let disk = Disk(), ledger = store(disk)
        let countID = UUID(), listID = UUID(), appendID = UUID(), laterID = UUID()
        let keep = ShowIncomingCard(card: card("keep", price: 5))
        let replace = ShowIncomingCard(card: card("replace", price: 5))
        let check = ShowIncomingCard(card: card("review", price: nil))
        let skipped = ShowIncomingCard(card: card("skip"), quantity: 2)
        let rows = [keep, replace, check, skipped]
        let tags = ShowRescanTagCheck(readings: [
            keep.id: .detected(.individual(400)), replace.id: .detected(.individual(200)),
            check.id: .detected(.individual(300))
        ], approvedTags: [:], uncheckedRowIDs: [skipped.id])
        try ledger.replaceWithOwnedCount(rows, expectedInventory: [], expectedRescanID: nil,
            tagCheck: tags, operationID: countID, sourceListID: listID, sourceListName: "Saturday scan")
        let initial = try XCTUnwrap(ledger.finishedInventoryScan(operationID: countID))
        XCTAssertEqual(initial.mode, .replace)
        XCTAssertEqual(initial.sourceID, listID)
        XCTAssertEqual(initial.totalCopies, 5)
        XCTAssertEqual(initial.rowCount, 4)
        XCTAssertEqual(initial.tags, .init(keep: 1, replace: 1, review: 1, unchecked: 2))

        let extra = ShowIncomingCard(card: card("added", price: 8), quantity: 2)
        try ledger.addOwnedInventory(listID: listID, listName: initial.name, rows: rows + [extra], source: .showScan,
            tagCheck: .init(readings: [extra.id: .detected(.individual(200))], approvedTags: [:]), operationID: appendID)
        let addition = try XCTUnwrap(ledger.finishedInventoryScan(operationID: appendID))
        XCTAssertEqual(addition.mode, .add)
        XCTAssertEqual(addition.sourceID, initial.sourceID)
        XCTAssertEqual(addition.totalCopies, 2)
        XCTAssertEqual(addition.rowCount, 1)
        XCTAssertEqual(addition.tags, .init(replace: 1, review: 1))

        try ledger.addOwnedInventory(listID: UUID(), listName: "Ordinary saved list",
            rows: [.init(card: card("ordinary saved list"))])
        try ledger.replaceWithOwnedCount(rows, expectedInventory: ledger.inventory, expectedRescanID: countID,
            operationID: laterID)
        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertNil(reopened.book.rescanTagReport)
        XCTAssertEqual(reopened.finishedInventoryScans.map(\.id), [laterID, appendID, countID])
        XCTAssertEqual(reopened.finishedInventoryScan(operationID: countID), initial)
        XCTAssertEqual(reopened.finishedInventoryScan(operationID: appendID), addition)
        XCTAssertEqual(reopened.finishedInventoryScan(operationID: laterID)?.tags, .init(unchecked: 5))
        XCTAssertFalse(reopened.inventoryTagResults.contains { $0.operationID == appendID })
    }

    func testFinishedScanMetadataRejectsInvalidTotalsAndReadsOlderReports() throws {
        let disk = Disk(), ledger = store(disk)
        let row = ShowIncomingCard(card: card(price: 5))
        let operation = UUID()
        try ledger.replaceWithOwnedCount([row], expectedInventory: [], expectedRescanID: nil,
            tagCheck: .init(readings: [row.id: .detected(.individual(200))], approvedTags: [:]), operationID: operation)
        var legacyDocument = try object(disk)
        var mutations = try XCTUnwrap(legacyDocument["costMutations"] as? [[String: Any]])
        var completion = try XCTUnwrap(mutations[0]["finishedScan"] as? [String: Any])
        mutations[0].removeValue(forKey: "finishedScan")
        legacyDocument["costMutations"] = mutations
        let legacyDisk = Disk()
        legacyDisk.data = try JSONSerialization.data(withJSONObject: legacyDocument)
        XCTAssertEqual(store(legacyDisk).finishedInventoryScan(operationID: operation)?.rowCount, 1)
        try writeHistoricalCountWithoutSnapshot(operation, to: legacyDisk, version: 6)
        let older = store(legacyDisk)
        XCTAssertTrue(older.isLoaded)
        XCTAssertEqual(older.finishedInventoryScan(operationID: operation)?.tags, .init(replace: 1))
        XCTAssertNil(older.finishedInventoryScan(operationID: operation)?.rowCount)

        completion["tags"] = ["keep": 10, "replace": 0, "review": 0, "unchecked": 0]
        mutations[0]["finishedScan"] = completion
        var damaged = legacyDocument
        damaged["costMutations"] = mutations
        try assertRejected(damaged)
    }

    func testFinishedScanReplacementEligibilityUsesLiveOperationAndConfirmedLabels() throws {
        let disk = Disk(), ledger = store(disk), firstID = UUID(), secondID = UUID(), sourceID = UUID()
        let first = ShowIncomingCard(card: card("invoice one", price: 5))
        let second = ShowIncomingCard(card: card("invoice two", price: 5))
        try ledger.addOwnedInventory(listID: sourceID, listName: "Scanned cards", rows: [first], source: .showScan,
            tagCheck: .init(readings: [first.id: .detected(.individual(200))], approvedTags: [:]), operationID: firstID)
        try ledger.addOwnedInventory(listID: sourceID, listName: "Scanned cards", rows: [second], source: .showScan,
            tagCheck: .init(readings: [second.id: .detected(.individual(200))], approvedTags: [:]), operationID: secondID)
        let inventory = ledger.inventory
        let operations = ledger.inventoryTagResults
        let firstLot = try XCTUnwrap(operations.first { $0.operationID == firstID }).row.inventoryID
        let secondLot = try XCTUnwrap(operations.first { $0.operationID == secondID }).row.inventoryID
        let approvals = TagApprovalStore(read: { _ in nil }, write: { _, _ in }, now: { disk.now })
        let scoped = operations.filter { $0.operationID == firstID }
        let plan = InventoryLabelBatch.scannedLabels(inventory: inventory, results: scoped, approvals: approvals, queueEntries: [])
        XCTAssertEqual(Set(plan.keys), Set([firstLot]))
        XCTAssertEqual(plan[firstLot]?.pendingCopies, 1)
        try approvals.prepareForPrinting([.init(id: firstLot, approvedTag: .individual(500), currentMarket: 5,
            scanOperationID: firstID)])
        let inventoryItem = try XCTUnwrap(inventory.first { $0.id == firstLot })
        let approval = try XCTUnwrap(approvals.record(for: firstLot))
        let draft = InventoryLabelDraft(item: inventoryItem, approval: approval)
        let raster = LabelRaster(width: draft.paperSize.headDots, height: draft.paperSize.feedDots,
            data: Data(repeating: 0x80, count: 12 * draft.paperSize.feedDots))
        var entry = try LabelQueueEntry(draft: draft, raster: raster, copyNumber: 1, pricingRevisionID: approval.priceRevisionID,
            showScanOperationID: firstID, showScanStockQuantity: 1)
        entry.state = .completed
        try approvals.observeCompletedQueue([entry])
        let current = InventoryLabelBatch.scannedLabels(inventory: inventory, results: operations, approvals: approvals, queueEntries: [])
        XCTAssertEqual(current[firstLot]?.pendingCopies, 0)
        XCTAssertEqual(current[secondLot]?.pendingCopies, 1)
        XCTAssertEqual(store(disk).finishedInventoryScan(operationID: firstID)?.tags, .init(replace: 1))
        XCTAssertEqual(store(disk).finishedInventoryScan(operationID: secondID)?.tags, .init(replace: 1))
    }

    func testCombinedAvailableInventoryProjectsEachVisibleLotOnceAndMatchesScopedCostAndSourceTotals() throws {
        let disk = Disk(), ledger = store(disk)
        let shelf = ShowInventoryLocation.website(901), crate = ShowInventoryLocation.website(902), hidden = ShowInventoryLocation.website(903)
        let first = UUID(), second = UUID(), excluded = UUID(), counted = UUID()
        let shared = card("p:201", sku: "10001")
        try ledger.addOwnedInventory(listID: first, listName: "First list", rows: [.init(card: shared, quantity: 9)], location: shelf)
        let lot = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.setInventoryCost(itemID: lot, totalCostCents: 907)
        try ledger.moveInventory(itemID: lot, quantity: 3, from: shelf, to: crate)
        try ledger.moveInventory(itemID: lot, quantity: 2, from: shelf, to: hidden)
        try ledger.addOwnedInventory(listID: second, listName: "Second list", rows: [.init(card: shared, quantity: 2)], location: shelf)
        try ledger.addOwnedInventory(listID: excluded, listName: "Hidden only", rows: [.init(card: shared)], location: hidden)
        try ledger.replaceWithOwnedCount([.init(card: shared, quantity: 3)], expectedInventory: ledger.inventory(in: crate),
            expectedRescanID: nil, sourceListID: counted, sourceListName: "Recount", location: crate)
        try ledger.moveInventory(itemID: lot, quantity: 1, from: crate, to: shelf)

        let visible = [shelf, crate, shelf, .website(999)]
        let bytes = disk.data, writes = disk.writes
        let items = ledger.availableInventory(forSource: nil, in: visible)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(Set(items.map(\.id)).count, 2)
        XCTAssertEqual(items.reduce(0) { $0 + $1.quantity }, 9)
        let projected = try XCTUnwrap(items.first { $0.id == lot })
        XCTAssertEqual(projected.allocatedLocations, [shelf, crate])
        XCTAssertEqual(projected.quantity(in: shelf), 5)
        XCTAssertEqual(projected.quantity(in: crate), 2)
        XCTAssertEqual(projected.remainingCostCents, 707)
        let actualSources = ledger.availableInventorySources(in: visible)
        let counts = Dictionary(uniqueKeysWithValues: actualSources.map { ($0.id, $0.quantity) })
        XCTAssertEqual(counts, [.list(first): 7, .list(second): 2, .list(counted): 3])
        let countedLots = ledger.availableInventory(forSource: .list(counted), in: visible)
        XCTAssertEqual(countedLots.count, 1)
        let partial = try XCTUnwrap(countedLots.first)
        XCTAssertEqual(partial.id, lot)
        XCTAssertEqual(partial.quantity(in: crate), 2)
        XCTAssertEqual(partial.quantity(in: shelf), 1)
        let scopedCosts = [crate, shelf].compactMap { location in
            ledger.availableInventory(forSource: .list(counted), location: location).first?.remainingCostCents
        }
        XCTAssertEqual(partial.remainingCostCents, scopedCosts.reduce(0, +))
        XCTAssertTrue(ledger.availableInventory(forSource: .list(excluded), in: visible).isEmpty)
        XCTAssertTrue(ledger.availableInventory(forSource: nil, in: []).isEmpty)
        XCTAssertTrue(ledger.availableInventorySources(in: []).isEmpty)
        XCTAssertEqual(disk.data, bytes)
        XCTAssertEqual(disk.writes, writes)
        XCTAssertEqual(try item(lot, in: ledger).quantity, 9)
    }

    func testCombinedAvailableInventoryFollowsWebsiteAdoptionAndInvalidatesAfterClearAndSale() throws {
        let disk = Disk(), ledger = store(disk)
        let first = ShowInventoryLocation.website(101), second = ShowInventoryLocation.website(102)
        let untouched = ShowInventoryLocation.website(103), visible = [first, second]
        let listID = UUID(), original = card("p:81", sku: "801")
        try ledger.addOwnedInventory(listID: listID, listName: "Show stack",
            rows: [.init(card: original, quantity: 5)], location: first)
        try ledger.reconcileInventory([seed(10, card: original, quantity: 5)], sourceLocationID: 101,
            snapshotID: snapshot("first site"), scope: first)
        let source = ShowInventorySource.ID.namedWebsite(first, 101)
        let lot = try XCTUnwrap(ledger.availableInventory(forSource: source, in: visible).first?.id)
        try ledger.moveInventory(itemID: lot, quantity: 2, from: first, to: second)
        try ledger.moveInventory(itemID: lot, quantity: 1, from: first, to: untouched)
        XCTAssertEqual(ledger.availableInventory(forSource: source, in: visible).map(\.quantity), [4])
        XCTAssertEqual(ledger.availableInventorySources(in: visible).map(\.quantity), [4, 4])
        let show = try ledger.create(name: "Visible sale", startingCents: 0)
        let receipt = try ledger.recordTransaction(.init(kind: .sale, outgoing: [.init(inventoryID: lot, quantity: 1)],
            saleReceivedCents: 120, location: second), showID: show)
        XCTAssertEqual(ledger.availableInventory(forSource: nil, in: visible).map(\.quantity), [3])
        XCTAssertEqual(ledger.availableInventorySources(in: visible).map(\.quantity), [3, 3])
        try ledger.clearInventory(in: first)
        try ledger.undoTransaction(receipt.id)
        let reopened = store(disk)
        let result = reopened.availableInventory(forSource: .list(listID), in: visible)
        XCTAssertEqual(result.map(\.quantity), [2])
        XCTAssertEqual(result.first?.allocatedLocations, [second])
        XCTAssertEqual(reopened.availableInventory(forSource: source, in: visible), result)
        XCTAssertEqual(try item(lot, in: reopened).quantity(in: untouched), 1)
    }

    func testAvailableLabelSourcesTrackContinuedListsAndExcludeSoldOrWithdrawnCopies() throws {
        let disk = Disk(), ledger = store(disk)
        let sourceA = UUID(), sourceB = UUID(), recount = UUID(), missing = UUID()
        let shared = card("p:42", sku: "1050")
        let first = ShowIncomingCard(card: shared, quantity: 2)
        let soldOut = ShowIncomingCard(card: card("p:43", sku: "1051"))
        let second = ShowIncomingCard(card: shared, quantity: 4)
        let withdrawn = ShowIncomingCard(card: card("p:44", sku: "1052"))
        let continued = ShowIncomingCard(card: shared, quantity: 3)

        try ledger.addOwnedInventory(listID: sourceA, listName: "Saturday", rows: [first, soldOut], source: .showScan)
        disk.now = disk.now.addingTimeInterval(1)
        try ledger.addOwnedInventory(listID: sourceB, listName: "Sunday", rows: [second, withdrawn], source: .showScan)
        disk.now = disk.now.addingTimeInterval(1)
        try ledger.addOwnedInventory(listID: sourceA, listName: "Saturday", rows: [first, soldOut, continued], source: .showScan)
        let additions = ledger.inventoryListAdditions.flatMap(\.rows)
        func lot(_ row: ShowIncomingCard) throws -> UUID {
            try XCTUnwrap(additions.first { $0.sourceRowID == row.id }?.inventoryID)
        }
        let firstLot = try lot(first), secondLot = try lot(second), continuedLot = try lot(continued)
        let soldOutLot = try lot(soldOut), withdrawnLot = try lot(withdrawn)
        @MainActor func available(_ store: ShowBudgetStore, _ sourceID: UUID?) -> [UUID: Int] {
            Dictionary(uniqueKeysWithValues: store.availableInventory(forSource: sourceID.map(ShowInventorySource.ID.list))
                .map { ($0.id, $0.quantity) })
        }

        XCTAssertEqual(available(ledger, sourceA), [firstLot: 2, soldOutLot: 1, continuedLot: 3])
        XCTAssertEqual(available(ledger, sourceB), [secondLot: 4, withdrawnLot: 1])
        XCTAssertTrue(available(ledger, missing).isEmpty)

        let show = try ledger.create(name: "Weekend show", startingCents: 30_000)
        _ = try ledger.recordTransaction(.init(kind: .sale, outgoing: [
            .init(inventoryID: firstLot, quantity: 1), .init(inventoryID: soldOutLot, quantity: 1)
        ], saleReceivedCents: 1_000), showID: show)
        disk.now = disk.now.addingTimeInterval(1)
        try ledger.replaceWithOwnedCount([.init(card: shared, quantity: 8)], expectedInventory: ledger.inventory,
            expectedRescanID: nil, sourceListID: recount, sourceListName: "Physical count")
        disk.now = disk.now.addingTimeInterval(1)
        let late = ShowIncomingCard(card: shared, quantity: 2)
        try ledger.addOwnedInventory(listID: sourceB, listName: "Sunday", rows: [late], source: .showScan)
        let lateLot = try XCTUnwrap(ledger.inventoryListAdditions.last?.rows.first?.inventoryID)

        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertEqual(available(reopened, sourceA), [firstLot: 1, continuedLot: 3])
        XCTAssertEqual(available(reopened, sourceB), [secondLot: 4, lateLot: 2])
        XCTAssertEqual(available(reopened, recount), [firstLot: 1, continuedLot: 3, secondLot: 4])
        XCTAssertEqual(available(reopened, nil), [firstLot: 1, continuedLot: 3, secondLot: 4, lateLot: 2])
        XCTAssertEqual(try item(soldOutLot, in: reopened).quantity, 0)
        XCTAssertEqual(try item(withdrawnLot, in: reopened).quantity, 0)
        let totals = Dictionary(uniqueKeysWithValues: reopened.availableInventorySources.map { ($0.id, $0.quantity) })
        XCTAssertEqual(totals[.list(sourceA)], 4)
        XCTAssertEqual(totals[.list(sourceB)], 6)
        XCTAssertEqual(totals[.list(recount)], 8)
        XCTAssertNil(totals[.list(missing)])
        XCTAssertEqual(reopened.inventorySource(forLotID: firstLot)?.id, .list(sourceA))
        XCTAssertEqual(reopened.inventorySource(forLotID: secondLot)?.id, .list(sourceB))
    }

    func testWebsiteSourceFilterFollowsMovedCopiesAndPreservesTheOriginalScanList() throws {
        let disk = Disk(), ledger = store(disk)
        let listID = UUID()
        let shared = card("p:81", sku: "801")
        try ledger.addOwnedInventory(listID: listID, listName: "Scanned cards",
            rows: [.init(card: shared, quantity: 2)], source: .showScan)
        try ledger.reconcileInventory([seed(10, card: shared, quantity: 2)], sourceLocationID: 101,
            snapshotID: snapshot("toploaders"), scope: .topLoaders)
        let top = try XCTUnwrap(ledger.availableInventory(forSource: .namedWebsite(.topLoaders, 101)).first)
        try ledger.moveInventory(itemID: top.id, quantity: 1, from: .topLoaders, to: .binder)
        try ledger.reconcileInventory([seed(20, card: shared, quantity: 1)], sourceLocationID: 202,
            snapshotID: snapshot("binder"), scope: .binder)

        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        let catalog = ShowInventorySourceCatalog(book: reopened.book)
        XCTAssertTrue(try XCTUnwrap(catalog.source(id: .namedWebsite(.topLoaders, 101))).name.contains("#101"))
        XCTAssertTrue(try XCTUnwrap(catalog.source(id: .namedWebsite(.binder, 202))).name.contains("#202"))
        XCTAssertEqual(catalog.inventory(for: .namedWebsite(.topLoaders, 101), location: .topLoaders).map(\.quantity), [1])
        XCTAssertEqual(catalog.inventory(for: .namedWebsite(.binder, 202), location: .binder).map(\.quantity), [1])
        XCTAssertTrue(catalog.inventory(for: .namedWebsite(.topLoaders, 101), location: .binder).isEmpty)
        XCTAssertTrue(catalog.inventory(for: .namedWebsite(.binder, 202), location: .topLoaders).isEmpty)
        XCTAssertEqual(catalog.source(id: .list(listID))?.quantity, 2)
        XCTAssertEqual(catalog.inventory(for: .list(listID), location: .binder).map(\.quantity), [1])
    }

    func testRenamedWebsiteLocationKeepsLegacyAndNamedSourceSelectionsDistinct() throws {
        let disk = Disk(), ledger = store(disk)
        let retained = card("p:81", sku: "801"), archived = card("p:82", sku: "802")
        try ledger.seedInventory([seed(1, card: retained), seed(2, card: archived)], sourceLocationID: 101)
        try ledger.reconcileInventory([seed(1, card: retained)], sourceLocationID: 101,
            snapshotID: snapshot("renamed"), scope: .topLoaders)

        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        let catalog = ShowInventorySourceCatalog(book: reopened.book)
        XCTAssertEqual(catalog.inventory(for: .website(101)).map(\.card), [archived])
        XCTAssertEqual(catalog.inventory(for: .namedWebsite(.topLoaders, 101)).map(\.card), [retained])
        XCTAssertEqual(catalog.sources(in: .topLoaders).filter { $0.id.websiteLocationID == 101 }.count, 2)
    }

    func testRecoveredBinderRecountOnlyReopensCopiesFromThatInventory() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 3)], sourceLocationID: 9)
        let lot = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.moveInventory(itemID: lot, quantity: 1, from: .topLoaders, to: .binder)
        let operation = UUID()
        try ledger.replaceWithOwnedCount([ShowIncomingCard(card: card())],
            expectedInventory: ledger.inventory(in: .binder), expectedRescanID: nil,
            operationID: operation, location: .binder)
        try writeHistoricalCountWithoutSnapshot(operation, to: disk, version: 7)
        var historical = try object(disk)
        var journal = try XCTUnwrap(historical["costMutations"] as? [[String: Any]])
        let index = try XCTUnwrap(journal.firstIndex { ($0["operationID"] as? String)?.lowercased() == operation.uuidString.lowercased() })
        journal[index].removeValue(forKey: "finishedScan")
        historical["costMutations"] = journal
        disk.data = try JSONSerialization.data(withJSONObject: historical)
        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertEqual(reopened.scanSources.first?.quantity, 1)
        XCTAssertEqual(reopened.scanSources.first?.location, .binder)
        XCTAssertEqual(reopened.scanSourceRows(for: operation).map(\.quantity), [1])
    }

    func testBinderCountMembershipFollowsAMovedCopyThroughSaleAndUndo() throws {
        let disk = Disk(), ledger = store(disk)
        let scanned = card("physical-binder-count")
        try ledger.seedInventory([seed(card: scanned, quantity: 3)], sourceLocationID: 9)
        let lot = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.moveInventory(itemID: lot, quantity: 1, from: .topLoaders, to: .binder)
        let listID = UUID(), source = ShowInventorySource.ID.list(listID)
        try ledger.replaceWithOwnedCount([.init(card: scanned)], expectedInventory: ledger.inventory(in: .binder),
            expectedRescanID: nil, sourceListID: listID, sourceListName: "Binder count", location: .binder)
        XCTAssertEqual(ledger.availableInventory(forSource: source, location: .binder).map(\.quantity), [1])
        XCTAssertTrue(ledger.availableInventory(forSource: source, location: .topLoaders).isEmpty)

        try ledger.moveInventory(itemID: lot, quantity: 1, from: .binder, to: .topLoaders)
        let moved = store(disk)
        XCTAssertTrue(moved.isLoaded)
        XCTAssertTrue(moved.availableInventory(forSource: source, location: .binder).isEmpty)
        XCTAssertEqual(moved.availableInventoryQuantity(forLotID: lot, source: source, location: .topLoaders), 1)
        XCTAssertEqual(moved.availableInventorySources(in: .topLoaders).first { $0.id == source }?.quantity, 1)
        XCTAssertEqual(moved.inventory(in: .topLoaders).map(\.quantity), [3])

        let show = try moved.create(name: "Binder source sale", startingCents: 30_000)
        let sale = try moved.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: lot, quantity: 1)], saleReceivedCents: 1_000), showID: show)
        let sold = store(disk)
        XCTAssertTrue(sold.isLoaded)
        XCTAssertTrue(sold.availableInventory(forSource: source).isEmpty)
        XCTAssertNil(sold.availableInventorySources.first { $0.id == source })
        XCTAssertEqual(sold.inventory(in: .topLoaders).map(\.quantity), [2])

        try sold.undoTransaction(sale.id)
        let restored = store(disk)
        XCTAssertTrue(restored.isLoaded)
        XCTAssertEqual(restored.availableInventory(forSource: source, location: .topLoaders).map(\.quantity), [1])
        XCTAssertEqual(restored.availableInventorySources(in: .topLoaders).first { $0.id == source }?.quantity, 1)
        XCTAssertTrue(restored.availableInventory(forSource: source, location: .binder).isEmpty)
        XCTAssertEqual(restored.inventory(in: .topLoaders).map(\.quantity), [3])
    }

    func testScopedRecountCopiesFollowSplitLotAcrossThreeWebsiteLocationsAndUndo() throws {
        let disk = Disk(), ledger = store(disk)
        let first = ShowInventoryLocation.website(101), second = ShowInventoryLocation.website(202), third = ShowInventoryLocation.website(303)
        let scanned = card("p:97", sku: "977")
        try ledger.addOwnedInventory(listID: UUID(), listName: "Acquisition", rows: [.init(card: scanned, quantity: 5)], location: first)
        let lot = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.moveInventory(itemID: lot, quantity: 3, from: first, to: second)
        let sourceID = UUID(), source = ShowInventorySource.ID.list(sourceID)
        try ledger.replaceWithOwnedCount([.init(card: scanned, quantity: 3)], expectedInventory: ledger.inventory(in: second),
            expectedRescanID: nil, sourceListID: sourceID, sourceListName: "Weekend count", location: second)
        try ledger.moveInventory(itemID: lot, quantity: 2, from: second, to: third)
        let show = try ledger.create(name: "Weekend", startingCents: 10_000)
        var sale = ShowTransactionDraft(kind: .sale, outgoing: [.init(inventoryID: lot, quantity: 1)], saleReceivedCents: 300)
        sale.location = third
        let receipt = try ledger.recordTransaction(sale, showID: show)
        let reopened = store(disk)
        for (scope, count) in [(first, 0), (second, 1), (third, 1)] {
            XCTAssertEqual(reopened.availableInventoryQuantity(forLotID: lot, source: source, location: scope), count)
            XCTAssertEqual(reopened.availableInventorySources(in: scope).first { $0.id == source }?.quantity ?? 0, count)
        }
        try reopened.undoTransaction(receipt.id)
        let revived = try XCTUnwrap(reopened.availableInventory(forSource: source).first)
        XCTAssertEqual(revived.quantity, 3)
        XCTAssertEqual(revived.allocatedLocations, [second, third])
        XCTAssertEqual(revived.quantity(in: third), 2)
        XCTAssertEqual(reopened.availableInventory(forSource: source, location: third).first?.quantity, 2)
    }

    func testUncheckedRecountPreservesMarketStickerEvidenceForUnchangedLotsAcrossReload() throws {
        let disk = Disk(), ledger = store(disk)
        let original = card("original", price: 5)
        try ledger.seedInventory([seed(card: original, quantity: 2)], sourceLocationID: 9)
        let lotID = try XCTUnwrap(ledger.inventory.first?.id)
        let matching = ShowIncomingCard(card: original)
        let mismatched = ShowIncomingCard(card: original)
        try ledger.replaceWithOwnedCount([matching, mismatched], expectedInventory: ledger.inventory,
            expectedRescanID: nil, tagCheck: .init(readings: [
                matching.id: .detected(.individual(400)), mismatched.id: .detected(.individual(200))
            ], approvedTags: [:]))
        let extra = ShowIncomingCard(card: card("added after check", price: 7))
        try ledger.addOwnedInventory(listID: UUID(), listName: "More cards", rows: [extra], source: .showScan,
            tagCheck: .init(readings: [extra.id: .detected(.individual(600))], approvedTags: [:]))
        let priorEvidence = ledger.inventoryTagResults
        XCTAssertEqual(priorEvidence.map(\.row.keep), [1, 1])
        XCTAssertEqual(priorEvidence.map(\.row.replace), [1, 0])
        try ledger.setInventoryCost(itemID: lotID, totalCostCents: 123)

        let recount = [ShowIncomingCard(card: original, quantity: 2), ShowIncomingCard(card: extra.card)]
        try ledger.replaceWithOwnedCount(recount, expectedInventory: ledger.inventory, expectedRescanID: ledger.lastInventoryRescanID)
        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertFalse(reopened.hasInventoryTagResults)
        XCTAssertTrue(reopened.latestInventoryTagResults.isEmpty)
        XCTAssertEqual(reopened.inventoryTagResults, priorEvidence)
        XCTAssertEqual(reopened.inventory.first?.remainingCostCents, 123)
        try reopened.replaceWithOwnedCount(recount, expectedInventory: reopened.inventory, expectedRescanID: reopened.lastInventoryRescanID)
        let reloaded = store(disk)
        XCTAssertEqual(reloaded.inventoryTagResults, priorEvidence)

        let partial = ShowRescanTagCheck(readings: [recount[1].id: .detected(.individual(300))],
            approvedTags: [:], reviewUnobservedRows: false)
        try reloaded.replaceWithOwnedCount(recount, expectedInventory: reloaded.inventory,
            expectedRescanID: reloaded.lastInventoryRescanID, tagCheck: partial)
        let partiallyChecked = store(disk)
        XCTAssertEqual(partiallyChecked.latestInventoryTagResults.count, 1)
        XCTAssertEqual(partiallyChecked.latestInventoryTagResults.first?.row.replacementStickers,
            [.init(tag: .individual(300), copies: 1)])
        XCTAssertEqual(partiallyChecked.inventoryTagResults.first { $0.row.id == lotID }, priorEvidence.first)

        try partiallyChecked.replaceWithOwnedCount(recount, expectedInventory: partiallyChecked.inventory,
            expectedRescanID: partiallyChecked.lastInventoryRescanID, tagCheck: .init(readings: [:], approvedTags: [:]))
        let rechecked = store(disk)
        XCTAssertNil(rechecked.book.retainedInventoryTagResults)
        XCTAssertEqual(rechecked.inventoryTagResults, rechecked.latestInventoryTagResults)
        XCTAssertEqual(rechecked.inventoryTagResults.map(\.row.review).sorted(), [1, 2])
        XCTAssertTrue(rechecked.inventoryTagResults.allSatisfy { $0.row.matchingStickers.isEmpty })
    }

    func testUncheckedRecountDoesNotReviveEvidenceAfterAnInterveningQuantityChange() throws {
        let disk = Disk(), ledger = store(disk)
        let original = card("stock", price: 5)
        try ledger.seedInventory([seed(card: original, quantity: 2)], sourceLocationID: 9)
        let id = try XCTUnwrap(ledger.inventory.first?.id)
        let showID = try ledger.create(name: "Show", startingCents: 10_000)
        let first = ShowIncomingCard(card: original)
        let second = ShowIncomingCard(card: original)
        try ledger.replaceWithOwnedCount([first, second], expectedInventory: ledger.inventory, expectedRescanID: nil,
            tagCheck: .init(readings: [first.id: .detected(.individual(500)), second.id: .detected(.individual(500))],
                approvedTags: [:]))
        let sale = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: id, quantity: 1)], saleReceivedCents: 500), showID: showID)
        try ledger.undoTransaction(sale.id)
        XCTAssertEqual(ledger.inventory.first?.quantity, 2)
        try ledger.replaceWithOwnedCount([first, second], expectedInventory: ledger.inventory,
            expectedRescanID: ledger.lastInventoryRescanID)
        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertTrue(reopened.inventoryTagResults.isEmpty)
    }

    func testCountDecisionsPreserveSplitLotCostsCashAndOnlyScannedTagEvidenceAcrossReload() throws {
        let disk = Disk(), ledger = store(disk), location = ShowInventoryLocation.binder
        let show = try ledger.create(name: "Weekend", startingCents: 10_000)
        let original = card("p:421", price: 10, condition: "Lightly Played", sku: "4211")
        let receipt = try ledger.recordTransaction(.init(kind: .purchase,
            incoming: [.init(card: original, quantity: 6)], incomingValueCents: 600), showID: show)
        let lot = try XCTUnwrap(receipt.incoming.first?.inventoryID)
        try ledger.moveInventory(itemID: lot, quantity: 4, from: .topLoaders, to: location)
        let cash = try XCTUnwrap(ledger.activeShow).totals()
        let profit = try ledger.profitSummary()
        let operation = UUID(), source = UUID()
        let scan = ShowIncomingCard(card: original, inventoryLocation: location)
        let rows = [scan], expected = ledger.inventory(in: location)
        var review = ShowRescanReview(id: operation, location: location, scannedRows: rows,
            plan: try ledger.rescanPlan(for: rows, in: location).plan)
        XCTAssertEqual(review.missing, 3)
        review.decisions = [lot: ShowCountDecision(stillOwned: 1, sold: 1, misplaced: 1)]
        let check = ShowRescanTagCheck(readings: [scan.id: .detected(.individual(400))], approvedTags: [:])
        try ledger.replaceWithOwnedCount(rows, expectedInventory: expected, expectedRescanID: nil,
            tagCheck: check, operationID: operation, sourceListID: source, location: location, reviewed: review)

        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertEqual(reopened.book, ledger.book)
        XCTAssertEqual(reopened.book.costMutations.last?.scanSource?.decisions, review.decisions)
        let retained = try item(lot, in: reopened)
        XCTAssertEqual(retained.card, original)
        XCTAssertEqual(retained.quantity(in: .topLoaders), 2)
        XCTAssertEqual(retained.quantity(in: location), 2)
        XCTAssertEqual(retained.remainingCostCents, 400)
        XCTAssertEqual(reopened.inventory(in: location).first?.remainingCostCents, 200)
        XCTAssertEqual(reopened.transactions, [receipt])
        XCTAssertEqual(try XCTUnwrap(reopened.activeShow).totals(), cash)
        XCTAssertEqual(try reopened.profitSummary(), profit)

        let result = try XCTUnwrap(reopened.book.rescanTagReport(in: location)?.rows.first)
        XCTAssertEqual(result.id, lot)
        XCTAssertEqual(result.stockQuantity, 2)
        XCTAssertEqual(result.uncheckedCopies, 1)
        XCTAssertEqual(result.replacementStickers, [.init(tag: .individual(400), copies: 1)])
        XCTAssertEqual(reopened.finishedInventoryScan(operationID: operation)?.tags, .init(replace: 1))
        XCTAssertEqual(reopened.scanSourceRows(for: source), rows)
        XCTAssertEqual(reopened.scanSources.first { $0.id == source }?.quantity, 1)
        let scoped = reopened.availableInventory(forSource: .list(source), location: location)
        XCTAssertEqual(scoped.map(\.quantity), [1])
        XCTAssertEqual(scoped.first?.remainingCostCents, 100)
        XCTAssertTrue(reopened.availableInventory(forSource: .list(source), location: .topLoaders).isEmpty)
        let approvals = TagApprovalStore(read: { _ in nil }, write: { _, _ in }, now: { disk.now })
        let labels = InventoryLabelBatch.requirements(mode: .priceChanged, inventory: scoped, inventoryStore: reopened,
            sourceID: .list(source), inventoryLocation: location, approvals: approvals, queueEntries: [])
        XCTAssertEqual(labels.scannedLabels[lot]?.pendingCopies, 1)
        XCTAssertEqual(labels.unprintedCopies[lot], 0)
    }

    func testCountDecisionRetainsUnseenCopyWithoutConfirmingItsSKUOrClaimingItsPocket() throws {
        let disk = Disk(), ledger = store(disk), location = ShowInventoryLocation.topLoaders
        let unidentified = card("p:731", sku: nil), identified = card("p:731", sku: "9001")
        try ledger.seedInventory([seed(card: unidentified, quantity: 2)], sourceLocationID: 9)
        let lot = try XCTUnwrap(ledger.inventory.first?.id)
        let operation = UUID(), source = UUID()
        let rows = [ShowIncomingCard(card: identified, binderPosition: .init(pageID: UUID(), slot: 3))]
        var review = ShowRescanReview(id: operation, location: location, scannedRows: rows,
            plan: try ledger.rescanPlan(for: rows, in: location).plan)
        review.decisions = [lot: ShowCountDecision(stillOwned: 1)]
        try ledger.replaceWithOwnedCount(rows, expectedInventory: ledger.inventory, expectedRescanID: nil,
            operationID: operation, sourceListID: source, location: location, reviewed: review)
        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        let retained = try item(lot, in: reopened)
        XCTAssertEqual(retained.quantity, 2)
        XCTAssertNil(retained.recountedSKU)
        XCTAssertEqual(retained.observedRescanSKU, "9001")
        XCTAssertEqual(reopened.scanSourceRows(for: source), rows)
        XCTAssertEqual(reopened.finishedInventoryScan(operationID: operation)?.tags, .init(unchecked: 1))
        XCTAssertEqual(reopened.availableInventory(forSource: .list(source)).map(\.quantity), [1])
        var forged = reopened.book
        let index = try XCTUnwrap(forged.costMutations.firstIndex { $0.operationID == operation })
        forged.costMutations[index].confirmedRescanSKUs = [lot: "9001"]
        XCTAssertThrowsError(try forged.validate())

        let full = UUID()
        try reopened.replaceWithOwnedCount([.init(card: identified, quantity: 2)], expectedInventory: reopened.inventory,
            expectedRescanID: operation, sourceListID: full, location: location)
        let countedAgain = store(disk)
        XCTAssertTrue(countedAgain.isLoaded)
        XCTAssertEqual(try item(lot, in: countedAgain).recountedSKU, "9001")
        XCTAssertEqual(countedAgain.availableInventory(forSource: .list(source)).map(\.quantity), [1])
        XCTAssertEqual(countedAgain.availableInventory(forSource: .list(full)).map(\.quantity), [2])
        XCTAssertEqual(countedAgain.scanSourceRows(for: source), rows)
    }

    func testCountDecisionsRejectUnknownLotsOvercountsAndDamagedHistoryWithoutPartialWrites() throws {
        let disk = Disk(), ledger = store(disk), location = ShowInventoryLocation.topLoaders
        try ledger.seedInventory([seed(quantity: 3)], sourceLocationID: 9)
        let lot = try XCTUnwrap(ledger.inventory.first?.id)
        let operation = UUID(), rows = [ShowIncomingCard(card: card())]
        var review = ShowRescanReview(id: operation, location: location, scannedRows: rows,
            plan: try ledger.rescanPlan(for: rows, in: location).plan)
        let before = ledger.book, bytes = disk.data, writes = disk.writes
        let invalid: [[UUID: ShowCountDecision]] = [
            [UUID(): .init(sold: 1)], [lot: .init(stillOwned: -1)], [lot: .init(misplaced: Int.max)],
            [lot: .init(stillOwned: 1, sold: 1, misplaced: 1)], [lot: .init()]
        ]
        for decisions in invalid {
            review.decisions = decisions
            XCTAssertThrowsError(try ledger.replaceWithOwnedCount(rows, expectedInventory: ledger.inventory,
                expectedRescanID: nil, operationID: operation, location: location, reviewed: review))
        }
        XCTAssertEqual(disk.writes, writes)
        review.decisions = [lot: .init(sold: 1)]
        disk.fail = true
        XCTAssertThrowsError(try ledger.replaceWithOwnedCount(rows, expectedInventory: ledger.inventory,
            expectedRescanID: nil, operationID: operation, location: location, reviewed: review))
        XCTAssertEqual(ledger.book, before)
        XCTAssertEqual(disk.data, bytes)
        disk.fail = false
        try ledger.replaceWithOwnedCount(rows, expectedInventory: ledger.inventory,
            expectedRescanID: nil, operationID: operation, location: location, reviewed: review)
        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertEqual(try item(lot, in: reopened).quantity, 1)
        XCTAssertTrue(reopened.transactions.isEmpty)
        let index = try XCTUnwrap(reopened.book.costMutations.firstIndex { $0.operationID == operation })
        for decisions in invalid + [[lot: ShowCountDecision(stillOwned: 1)]] {
            var damaged = reopened.book
            damaged.costMutations[index].scanSource?.decisions = decisions
            XCTAssertThrowsError(try damaged.validate())
        }
        var document = try object(disk)
        XCTAssertEqual(document["version"] as? Int, 12)
        XCTAssertEqual(document.removeValue(forKey: "countDecisionSchema") as? Int, 1)
        try assertRejected(document)
        document["version"] = 11
        try assertRejected(document)
    }

    func testRescanReviewCountsCopiesInOneLocationAndMatchesTheResumedCommit() throws {
        let disk = Disk(), ledger = store(disk), location = ShowInventoryLocation.binder
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let mint = card("p:410", sku: "4101")
        let played = card("p:410", condition: "Lightly Played", sku: "4102")
        let magic = card("p:411", game: "Magic: The Gathering", sku: "4111")
        let other = card("p:412", game: "MTG", sku: "4121")
        try ledger.addOwnedInventory(listID: UUID(), listName: "Show",
            rows: [.init(card: mint, quantity: 5), .init(card: magic, quantity: 2), .init(card: other)],
            location: location)
        let lot = try XCTUnwrap(ledger.inventory.first { $0.card == mint })
        try ledger.moveInventory(itemID: lot.id, quantity: 2, from: location, to: .topLoaders)
        let bytes = disk.data, writes = disk.writes
        let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, location: location)
        let context = draft.container.mainContext
        let scan = card("p:410", sku: nil)
        try SessionService.commitDraft(draft.batch, card: scan, context: context, inventoryLocation: location)
        let row = try XCTUnwrap(draft.batch.list.cards.first)
        try CardListService.edit(row, card: scan, quantity: 2, cashOverride: nil, tradeOverride: nil,
                                 maximumOverride: nil, context: context)
        try SessionService.commitDraft(draft.batch, card: played, context: context, inventoryLocation: location)
        let review = try draft.review(in: ledger)
        XCTAssertEqual(review.location, location)
        XCTAssertEqual(review.expected, 6)
        XCTAssertEqual(review.scanned, 3)
        XCTAssertEqual(review.kept, 2)
        XCTAssertEqual(review.missing, 4)
        XCTAssertEqual(review.added, 1)
        XCTAssertEqual(review.addedRows.map(\.card), [played])
        XCTAssertEqual(review.missingRows.first { $0.id == lot.id }?.quantity, 1)
        XCTAssertEqual(review.missingGames.map(\.name), ["Magic: The Gathering"])
        XCTAssertEqual(review.missingGames.map(\.quantity), [3])
        try draft.pause()
        XCTAssertThrowsError(try draft.review(in: ledger))
        let reopened = store(disk)
        let resumed = try XCTUnwrap(ShowInventoryScanDraft.restore(store: reopened, location: location))
        XCTAssertEqual(try resumed.review(in: reopened), review)
        XCTAssertEqual(disk.data, bytes)
        XCTAssertEqual(disk.writes, writes)
        try resumed.finish(in: reopened, reviewed: review)
        XCTAssertEqual(reopened.inventory(in: location).reduce(0) { $0 + $1.quantity }, review.scanned)
        XCTAssertEqual(try item(lot.id, in: reopened).quantity(in: location), review.kept)
        XCTAssertEqual(try item(lot.id, in: reopened).quantity(in: .topLoaders), 2)
        XCTAssertEqual(reopened.inventory.filter { $0.acquiredByRescanID == review.id }.map(\.card), [played])
        XCTAssertThrowsError(try resumed.review(in: reopened))
    }

    func testReviewPersistsDecisionsAndPagePositionsThenRechecksChangedShortages() throws {
        let disk = Disk(), ledger = store(disk), location = ShowInventoryLocation.binder
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let partial = card("p:10", price: 10, sku: "1001")
        let absent = card("p:11", sku: "1002"), same = card("p:12", sku: "1003")
        let new = card("p:13", sku: "1004")
        try ledger.addOwnedInventory(listID: UUID(), listName: "Setup",
            rows: [.init(card: partial, quantity: 4), .init(card: absent), .init(card: same)], location: location)
        let first = try XCTUnwrap(ledger.inventory.first { $0.card == partial }?.id)
        let second = try XCTUnwrap(ledger.inventory.first { $0.card == absent }?.id)
        let original = disk.data
        let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, checkPriceTags: true, location: location)
        let context = draft.container.mainContext
        try SessionService.commitDraft(draft.batch, card: partial, context: context, inventoryLocation: location)
        let single = try XCTUnwrap(draft.batch.list.cards.first)
        try draft.recordTagReading(.detected(.individual(800)), for: single.id)
        try SessionService.commitDraft(draft.batch, card: same, context: context, inventoryLocation: location)
        let match = try XCTUnwrap(draft.batch.list.orderedCards.last)
        try draft.recordTagReading(.detected(.individual(1100)), for: match.id)
        let position = BinderPosition(pageID: UUID(), slot: 5, columns: 3)
        let placement = BinderPlacement(position: position, date: match.addedAt.addingTimeInterval(1))
        try SessionService.commitDraft(draft.batch, card: new, context: context, inventoryLocation: location,
                                      saveCard: SessionService.scannerSave(at: nil, placement: placement))
        let pageRow = try XCTUnwrap(draft.batch.list.orderedCards.last)
        // Simulate the interval between the row save and the scanner's
        // separate skipBinderPageTag callback.
        XCTAssertEqual(pageRow.binderPosition, position)

        var review = try draft.review(in: ledger)
        XCTAssertEqual(Set(review.differences.map(\.kind)), [.changed, .missing, .new, .matched])
        let changed = try XCTUnwrap(review.differences.first { $0.kind == .changed })
        XCTAssertEqual(changed.before, 4)
        XCTAssertEqual(changed.counted, 1)
        XCTAssertEqual(changed.shortages.map(\.quantity), [3])
        XCTAssertEqual(review.stickers.map(\.replace), [1, 0, 0])
        XCTAssertEqual(review.stickers.map(\.keep), [0, 1, 0])
        XCTAssertEqual(review.stickers.map(\.unchecked), [0, 0, 1])
        XCTAssertEqual(review.totalAfterAdding, 9)
        let unanswered = review
        review.decisions = [first: .init(stillOwned: 1, sold: 1, misplaced: 1), second: .init(stillOwned: 1)]
        try draft.saveDecisions(review)
        XCTAssertEqual(review.unclassified, 0)
        XCTAssertEqual(review.totalAfterReplacing, 5)
        for value in ["Sold", "Misplaced", "Still owned", "Matched", "Added"] {
            XCTAssertTrue(review.csv().contains("\"\(value)\""))
        }
        XCTAssertThrowsError(try draft.finish(in: ledger, reviewed: unanswered))
        XCTAssertEqual(disk.data, original)
        try draft.pause()
        let reopened = store(disk)
        let preview = try XCTUnwrap(ShowInventoryScanDraft.savedPreview(store: reopened, location: location))
        XCTAssertTrue(preview.csv().contains("\"1\",\"5\""))
        let resumed = try XCTUnwrap(ShowInventoryScanDraft.restore(store: reopened, location: location))
        XCTAssertTrue(resumed.isTagUnchecked(for: pageRow.id))
        XCTAssertEqual(try resumed.review(in: reopened), review)
        try SessionService.commitDraft(resumed.batch, card: partial, context: resumed.container.mainContext,
                                       inventoryLocation: location)
        XCTAssertThrowsError(try resumed.saveDecisions(review))
        let current = try resumed.review(in: reopened)
        XCTAssertNil(current.decisions[first])
        XCTAssertEqual(current.decisions[second]?.stillOwned, 1)
        XCTAssertEqual(current.unclassified, 2)
        XCTAssertEqual(current.stickers.last?.inspect, 1)
        let source = resumed.batch.list.id
        try resumed.finish(in: reopened, reviewed: current, action: .replace)
        let final = store(disk)
        XCTAssertEqual(total(final), current.totalAfterReplacing)
        XCTAssertTrue(final.transactions.isEmpty)
        XCTAssertEqual(final.scanSourceRows(for: source).compactMap(\.binderPosition), [position])
        XCTAssertEqual(final.book.costMutations.last?.scanSource?.decisions, current.decisions)
    }

    func testAddDoesNotApplyMissingCopyDecisionsOrInventSales() throws {
        let disk = Disk(), ledger = store(disk)
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        try ledger.seedInventory([seed(quantity: 3)], sourceLocationID: 9)
        let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger)
        let position = BinderPosition(pageID: UUID(), slot: 2)
        try SessionService.commitDraft(draft.batch, card: card(), context: draft.container.mainContext,
            saveCard: SessionService.scannerSave(at: nil, placement: .init(position: position, date: .now)))
        var review = try draft.review(in: ledger)
        let lot = try XCTUnwrap(review.missingRows.first?.id)
        review.decisions[lot] = .init(sold: 1, misplaced: 1)
        try draft.saveDecisions(review)
        let source = draft.batch.list.id
        try draft.finish(in: ledger, reviewed: review, action: .add)
        let reopened = store(disk)
        XCTAssertEqual(total(reopened), 4)
        XCTAssertEqual(try item(lot, in: reopened).quantity, 3)
        XCTAssertEqual(reopened.scanSourceRows(for: source).first?.binderPosition, position)
        XCTAssertTrue(reopened.transactions.isEmpty)
        XCTAssertNil(reopened.lastInventoryRescanID)
    }

    func testRescanReviewExportsAmbiguousSKUDifferencesWithoutReportingAnAbsentGame() throws {
        let disk = Disk(), ledger = store(disk)
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let first = card("p:101", game: "Pokemon", sku: "1001")
        let second = card("p:101", game: "Pokemon", sku: "1002")
        try ledger.seedInventory([seed(1, card: first, quantity: 2), seed(2, card: second)], sourceLocationID: 9)
        let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger)
        var scan = card("p:101", sku: nil)
        scan.name = " \u{200B}=TEST(\"a,b\")"
        try SessionService.commitDraft(draft.batch, card: scan, context: draft.container.mainContext)
        let review = try draft.review(in: ledger)
        XCTAssertEqual(review.kept, 0)
        XCTAssertEqual(review.missing, 3)
        XCTAssertEqual(review.added, 1)
        XCTAssertTrue(review.missingGames.isEmpty)
        let csv = review.csv()
        XCTAssertTrue(csv.contains("\"Missing\",\"2\",\"Pokemon\""))
        XCTAssertTrue(csv.contains("\"1001\",\"p:101\"\r\n"))
        XCTAssertTrue(csv.contains("\"Added\",\"1\",\"Pokémon\",\"' \u{200B}=TEST(\"\"a,b\"\")\""))
        XCTAssertEqual(csv.components(separatedBy: "\r\n").count, 5)
    }

    func testScanAdditionsAcceptInventorySizedBatchesWithoutRaisingTransactionLimits() throws {
        let count = ShowBudgetBook.maximumTransactionCards + 1
        XCTAssertLessThanOrEqual(count, ShowBudgetBook.maximumInventoryItems)
        let value = card()
        let rows = (0..<count).map { _ in
            ShowOwnedInventoryAddition.Row(sourceRowID: UUID(), inventoryID: UUID(), card: value, quantity: 1)
        }
        var receipt = ShowOwnedInventoryAddition(id: UUID(), listID: UUID(), listName: "Count",
            recordedAt: .now, rows: rows, source: .showScan)
        try receipt.validate()
        receipt.source = nil
        XCTAssertThrowsError(try receipt.validate())
    }

    func testAddingAResumedPostShowCountKeepsEarlierLotsAndAddsEveryScannedCopy() throws {
        let disk = Disk(), ledger = store(disk), location = ShowInventoryLocation.binder
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let matched = card("p:410", condition: "Lightly Played", sku: "4102")
        let unscanned = card("p:411", game: "Magic: The Gathering", sku: "4111")
        let newCard = card("p:412", sku: "4121")
        let priorID = UUID(), priorListID = UUID()
        try ledger.replaceWithOwnedCount([.init(card: matched, quantity: 5), .init(card: unscanned, quantity: 2)],
            expectedInventory: [], expectedRescanID: nil, operationID: priorID, sourceListID: priorListID,
            sourceListName: "First count", location: location)
        let lot = try XCTUnwrap(ledger.inventory.first { $0.card == matched })
        try ledger.setInventoryCost(itemID: lot.id, totalCostCents: 1_235)
        try ledger.moveInventory(itemID: lot.id, quantity: 2, from: location, to: .topLoaders)
        let original = ledger.inventory
        let priorSummary = try XCTUnwrap(ledger.finishedInventoryScan(operationID: priorID))

        let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, checkPriceTags: true,
                                                     mode: .replace, location: location)
        let listID = draft.batch.list.id, context = draft.container.mainContext
        try SessionService.commitDraft(draft.batch, card: matched, context: context, inventoryLocation: location)
        let row = try XCTUnwrap(draft.batch.list.cards.first)
        try CardListService.edit(row, card: matched, quantity: 2, cashOverride: nil, tradeOverride: nil,
                                 maximumOverride: nil, context: context)
        try draft.recordTagReading(.detected(.individual(900)), for: row.id)
        try SessionService.commitDraft(draft.batch, card: newCard, context: context, inventoryLocation: location)
        let last = try XCTUnwrap(draft.batch.list.orderedCards.last)
        try draft.recordTagReading(.detected(.individual(400)), for: last.id)
        let staged = try draft.rows()
        let review = try draft.review(in: ledger)
        XCTAssertEqual([review.expected, review.scanned, review.kept, review.missing, review.added], [5, 3, 2, 3, 1])
        XCTAssertEqual(review.totalAfterAdding, 8)
        try draft.pause()
        let reopened = store(disk)
        let resumed = try XCTUnwrap(ShowInventoryScanDraft.restore(store: reopened, location: location))
        XCTAssertEqual(resumed.mode, .replace)
        XCTAssertEqual(try resumed.review(in: reopened), review)
        XCTAssertThrowsError(try resumed.finish(in: reopened, action: .add))
        XCTAssertEqual(reopened.inventory, original)
        try resumed.finish(in: reopened, reviewed: review, action: .add)

        let saved = store(disk)
        XCTAssertTrue(saved.isLoaded)
        XCTAssertEqual(saved.lastInventoryRescanID(in: location), priorID)
        XCTAssertEqual(saved.finishedInventoryScan(operationID: priorID), priorSummary)
        for old in original { XCTAssertEqual(try item(old.id, in: saved), old) }
        XCTAssertEqual(saved.inventory(in: .topLoaders).map(\.quantity), [2])
        XCTAssertEqual(saved.inventory(in: location).reduce(0) { $0 + $1.quantity }, 8)
        XCTAssertEqual(saved.availableInventory(forSource: .list(listID), in: [location]).map(\.quantity), [2, 1])
        XCTAssertEqual(Set(saved.scanSources.map(\.id)), [priorListID, listID])
        let completion = try XCTUnwrap(saved.finishedInventoryScan(operationID: review.id))
        XCTAssertEqual(completion.mode, .add)
        XCTAssertEqual(completion.sourceID, listID)
        XCTAssertEqual(completion.location, location)
        XCTAssertEqual(completion.rowCount, 2)
        XCTAssertEqual(completion.totalCopies, 3)
        XCTAssertEqual(completion.tags, .init(keep: 1, replace: 1, review: 1))
        let addition = try XCTUnwrap(saved.inventoryListAdditions.first { $0.id == review.id })
        XCTAssertEqual(addition.rows.map(\.sourceRowID), staged.map(\.id))
        XCTAssertEqual(addition.rows.map(\.card), [matched, newCard])
        XCTAssertEqual(addition.rows.first?.tagRead, .detected(.individual(900)))
        XCTAssertEqual(addition.rows.last?.tagRead, .detected(.individual(400)))
        XCTAssertFalse(ShowInventoryScanDraft.hasSavedDraft(store: saved, location: location))
    }

    func testInterruptedPostShowAdditionIsAcknowledgedExactlyOnceOnRetryOrRelaunch() throws {
        for retry in [true, false] {
            let disk = Disk(), ledger = store(disk)
            defer { try? FileManager.default.removeItem(at: disk.directory) }
            try ledger.seedInventory([seed(quantity: 3)], sourceLocationID: 9)
            let id: UUID, writes: Int
            do {
                let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger)
                id = draft.id
                try SessionService.commitDraft(draft.batch, card: card(), context: draft.container.mainContext)
                let review = try draft.review(in: ledger)
                disk.failAfterPersist = true
                XCTAssertThrowsError(try draft.finish(in: ledger, reviewed: review, action: .add))
                disk.failAfterPersist = false
                writes = disk.writes
                XCTAssertEqual(total(ledger), 3)
                if retry {
                    try draft.finish(in: ledger, reviewed: review, action: .add)
                    XCTAssertEqual(total(ledger), 4)
                    try draft.finish(in: ledger, reviewed: review, action: .replace)
                }
            }
            let reopened = store(disk)
            XCTAssertNil(try ShowInventoryScanDraft.savedPreview(store: reopened))
            XCTAssertNil(try ShowInventoryScanDraft.restore(store: reopened))
            XCTAssertFalse(ShowInventoryScanDraft.hasSavedDraft(store: reopened))
            XCTAssertEqual(disk.writes, writes)
            XCTAssertEqual(total(reopened), 4)
            XCTAssertEqual(reopened.inventoryListAdditions.map(\.id), [id])
            XCTAssertEqual(reopened.finishedInventoryScan(operationID: id)?.mode, .add)
            XCTAssertNil(reopened.lastInventoryRescanID)
        }
    }

    func testChangingAMatchedCardAfterReviewBlocksAdditionEvenWithUnchangedTotals() throws {
        let disk = Disk(), ledger = store(disk)
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        try ledger.seedInventory([seed()], sourceLocationID: 9)
        let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger)
        let context = draft.container.mainContext
        try SessionService.commitDraft(draft.batch, card: card(), context: context)
        let before = try draft.review(in: ledger)
        let row = try XCTUnwrap(draft.batch.list.cards.first)
        let corrected = card(price: 15)
        try CardListService.edit(row, card: corrected, quantity: 1, cashOverride: nil, tradeOverride: nil,
                                 maximumOverride: nil, context: context)
        let current = try draft.review(in: ledger)
        XCTAssertEqual(before.kept, 1)
        XCTAssertEqual(current.kept, before.kept)
        XCTAssertEqual(current.missingRows, before.missingRows)
        XCTAssertEqual(current.addedRows, before.addedRows)
        let writes = disk.writes
        XCTAssertThrowsError(try draft.finish(in: ledger, reviewed: before, action: .add)) {
            XCTAssertEqual($0 as? ShowInventoryRescanFailure, .stockChanged)
        }
        XCTAssertEqual(disk.writes, writes)
        try draft.finish(in: ledger, reviewed: current, action: .add)
        XCTAssertEqual(ledger.inventory.map(\.card), [card(), corrected])
    }

    func testChangingCopiesAfterReviewRequiresAnotherReviewBeforeApplying() throws {
        let disk = Disk(), ledger = store(disk)
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        try ledger.seedInventory([seed(quantity: 2)], sourceLocationID: 9)
        let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger)
        let context = draft.container.mainContext
        try SessionService.commitDraft(draft.batch, card: card(), context: context)
        let before = try draft.review(in: ledger)
        let row = try XCTUnwrap(draft.batch.list.cards.first)
        try CardListService.edit(row, card: card(), quantity: 2, cashOverride: nil, tradeOverride: nil,
                                 maximumOverride: nil, context: context)
        let writes = disk.writes
        XCTAssertThrowsError(try draft.finish(in: ledger, reviewed: before, action: .add)) {
            XCTAssertEqual($0 as? ShowInventoryRescanFailure, .stockChanged)
        }
        XCTAssertThrowsError(try draft.finish(in: ledger, reviewed: before)) {
            XCTAssertEqual($0 as? ShowInventoryRescanFailure, .stockChanged)
        }
        XCTAssertEqual(disk.writes, writes)
        let current = try draft.review(in: ledger)
        XCTAssertEqual(current.scanned, 2)
        try draft.finish(in: ledger, reviewed: current)
        XCTAssertEqual(total(ledger), 2)
    }

    func testRescanReviewRejectsAdditiveForeignAndStaleDrafts() throws {
        let disk = Disk(), ledger = store(disk)
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let additive = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, mode: .add)
        XCTAssertThrowsError(try additive.review(in: ledger)) {
            XCTAssertEqual($0 as? ShowInventoryRescanFailure, .draftUnavailable)
        }
        XCTAssertThrowsError(try additive.finish(in: ledger, action: .replace)) {
            XCTAssertEqual($0 as? ShowInventoryRescanFailure, .draftUnavailable)
        }
        try additive.pause()
        try ledger.seedInventory([seed(quantity: 2)], sourceLocationID: 9)
        let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger)
        try SessionService.commitDraft(draft.batch, card: card(), context: draft.container.mainContext)
        XCTAssertThrowsError(try draft.review(in: store(Disk()))) {
            XCTAssertEqual($0 as? ShowInventoryRescanFailure, .draftUnavailable)
        }
        let other = store(disk)
        try other.addOwnedInventory(listID: UUID(), listName: "Other", rows: [.init(card: card())], location: .binder)
        let before = try draft.review(in: ledger)
        XCTAssertEqual(before.expected, 2)
        try other.addOwnedInventory(listID: UUID(), listName: "New", rows: [.init(card: card())], location: .topLoaders)
        let writes = disk.writes
        XCTAssertThrowsError(try draft.review(in: ledger)) {
            XCTAssertEqual($0 as? ShowInventoryRescanFailure, .stockChanged)
        }
        XCTAssertThrowsError(try draft.finish(in: ledger, reviewed: before, action: .add)) {
            XCTAssertEqual($0 as? ShowInventoryRescanFailure, .stockChanged)
        }
        XCTAssertEqual(disk.writes, writes)
        XCTAssertTrue(ShowInventoryScanDraft.hasSavedDraft(store: ledger))
    }

    func testEmptyRescanCanCloseOrRecoverWithoutLeavingSavedDraftOrChangingStock() throws {
        let disk = Disk(), ledger = store(disk)
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        try ledger.seedInventory([seed(quantity: 2)], sourceLocationID: 9)
        let original = ledger.book, originalBytes = disk.data
        do {
            let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger)
            XCTAssertTrue(try draft.rows().isEmpty)
            let review = try draft.review(in: ledger)
            XCTAssertEqual(review.scanned, 0)
            XCTAssertEqual(review.missing, 2)
            XCTAssertEqual(review.missingGames.map(\.quantity), [2])
            XCTAssertThrowsError(try draft.finish(in: ledger, reviewed: review, action: .add))
            XCTAssertThrowsError(try draft.finish(in: ledger, reviewed: review, action: .replace))
            XCTAssertThrowsError(try draft.finish(in: ledger))
            XCTAssertThrowsError(try ShowInventoryScanDraft.restore(store: ledger)) {
                XCTAssertEqual($0 as? ShowInventoryRescanFailure, .draftInUse)
            }
            XCTAssertThrowsError(try ShowInventoryScanDraft.discardSavedDraft(store: ledger))
            try draft.pause()
        }
        XCTAssertFalse(ShowInventoryScanDraft.hasSavedDraft(store: ledger))
        do {
            let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger)
            XCTAssertTrue(try draft.rows().isEmpty)
        }
        XCTAssertNil(try ShowInventoryScanDraft.savedPreview(store: ledger))
        XCTAssertTrue(ShowInventoryScanDraft.hasSavedDraft(store: ledger))
        XCTAssertNil(try ShowInventoryScanDraft.restore(store: ledger))
        XCTAssertFalse(ShowInventoryScanDraft.hasSavedDraft(store: ledger))
        XCTAssertEqual(ledger.inventory, original.inventory)
        XCTAssertEqual(disk.data, originalBytes)
        XCTAssertNil(ledger.lastInventoryRescanID)
    }

    func testResumedRescanDeductsEditedCountsAndNeverInfersForAdditions() throws {
        let disk = Disk(), ledger = store(disk)
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let location = ShowInventoryLocation.local(UUID())
        let mint = card("p:410", sku: "4101")
        let played = card("p:410", condition: "Lightly Played", sku: "4102")
        try ledger.addOwnedInventory(listID: UUID(), listName: "Stock",
            rows: [.init(card: mint, quantity: 2), .init(card: played)], location: location)
        let originalIDs = ledger.inventory.map(\.id)
        let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, location: location)
        XCTAssertEqual(draft.rescanConditions?.options(for: mint).map(\.quantity), [2, 1])
        let context = draft.container.mainContext
        try SessionService.commitDraft(draft.batch, card: mint, context: context, inventoryLocation: location)
        let row = try XCTUnwrap(draft.batch.list.cards.first)
        try CardListService.edit(row, card: mint, quantity: 2, cashOverride: nil, tradeOverride: nil,
                                 maximumOverride: nil, context: context)
        try draft.pause()
        let reopened = store(disk)
        let resumed = try XCTUnwrap(ShowInventoryScanDraft.restore(store: reopened, location: location))
        let matches = try XCTUnwrap(resumed.rescanConditions)
        matches.refresh(from: resumed.batch.list)
        let scan = card("p:410", sku: nil)
        let option = try XCTUnwrap(matches.options(for: scan).first)
        XCTAssertEqual(matches.options(for: scan), [.init(condition: "Lightly Played", quantity: 1)])
        try SessionService.commitDraft(resumed.batch, card: scan.withCondition(option.condition),
            context: resumed.container.mainContext, inventoryLocation: location)
        try resumed.finish(in: reopened)
        XCTAssertEqual(reopened.inventory(in: location).map(\.id), originalIDs)
        XCTAssertEqual(reopened.inventory(in: location).map(\.quantity), [2, 1])
        let additive = try ShowInventoryScanDraft.start(game: "Pokémon", store: reopened, mode: .add, location: location)
        XCTAssertNil(additive.rescanConditions)
        try additive.pause()
    }

    func testRescanRestoresStagedCopyIdentifiersCardEditsAndTagReadsAfterReopen() throws {
        let disk = Disk(), ledger = store(disk)
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        try ledger.seedInventory([seed(quantity: 10)], sourceLocationID: 9)
        let originalBytes = disk.data
        let rowID: UUID, operationID: UUID
        let corrected = card("staged", price: 12, condition: "Lightly Played", language: "Japanese", sku: "890")
        do {
            let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, checkPriceTags: true)
            let context = draft.container.mainContext
            try SessionService.commitDraft(draft.batch, card: card("staged"), context: context)
            let row = try XCTUnwrap(draft.batch.list.orderedCards.first)
            operationID = draft.id
            rowID = row.id
            try CardListService.edit(row, card: corrected, quantity: 3,
                cashOverride: nil, tradeOverride: nil, maximumOverride: nil, context: context)
            try draft.recordTagReading(.detected(.individual(500)), for: rowID)
            XCTAssertEqual(total(ledger), 10)
            XCTAssertEqual(disk.data, originalBytes)
        }
        let reopened = store(disk)
        let restored = try XCTUnwrap(ShowInventoryScanDraft.restore(store: reopened))
        XCTAssertEqual(restored.id, operationID)
        XCTAssertTrue(restored.checkPriceTags)
        XCTAssertEqual(try restored.rows(), [ShowIncomingCard(id: rowID, card: corrected, quantity: 3)])
        XCTAssertEqual(restored.tagReading(for: rowID), .detected(.individual(500)))
        try restored.finish(in: reopened)
        XCTAssertFalse(ShowInventoryScanDraft.hasSavedDraft(store: reopened))
        XCTAssertEqual(reopened.lastInventoryRescanID, operationID)
        XCTAssertEqual(total(reopened), 3)
        XCTAssertEqual(reopened.book.rescanTagReport?.rows.first?.detectedTags,
            [.init(tag: .individual(500), copies: 1)])
    }

    func testV4StagedScanCanPreviewOrChangeTagPreferenceBeforeAnyWritableRestore() throws {
        struct LegacyDraft: Encodable {
            struct Read: Encodable { let tag: StickerPrice }
            let version = 2
            let id = UUID()
            let mode = "add"
            let listID: UUID
            let sessionID: UUID
            let checkPriceTags = true
            let reads: [UUID: Read]
        }

        // Give each read path its own V4 store so the other cannot migrate it first.
        for previewFirst in [true, false] {
            let disk = Disk(), ledger = store(disk)
            defer { try? FileManager.default.removeItem(at: disk.directory) }
            let originalLedger = ledger.book
            let directory = ledger.rescanDraftDirectory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let stagedCard = card("legacy pending card", price: 5)
            let tag = StickerPrice.individual(200)
            let rowID: UUID, document: LegacyDraft
            do {
                let schema = Schema(versionedSchema: ScannerSchemaV4.self)
                let config = ModelConfiguration("default", schema: schema, url: directory.appendingPathComponent("scan.store"),
                    cloudKitDatabase: .none)
                let container = try ModelContainer(for: schema, configurations: [config]), context = container.mainContext
                let list = ScannerSchemaV4.CardList(name: "Legacy pending scan")
                let session = ScannerSchemaV4.ScanSession(listName: list.name)
                session.statusRaw = "active"; session.listID = list.id; session.game = "Pokémon"
                session.addedQuantity = 1; session.knownValueText = "5"
                let row = ScannerSchemaV4.InventoryCard(data: try JSONEncoder().encode(stagedCard))
                context.insert(list); context.insert(session); context.insert(row)
                list.cards.append(row)
                try context.save()
                rowID = row.id
                document = LegacyDraft(listID: list.id, sessionID: session.id, reads: [rowID: .init(tag: tag)])
            }
            let url = directory.appendingPathComponent("draft.json")
            let originalDocument = try JSONEncoder().encode(document)
            try originalDocument.write(to: url)
            let expected = ShowIncomingCard(id: rowID, card: stagedCard, quantity: 1)
            if previewFirst {
                let preview = try XCTUnwrap(ShowInventoryScanDraft.savedPreview(store: ledger))
                XCTAssertEqual(preview.draftID, document.id)
                XCTAssertEqual(preview.rows, [expected])
                XCTAssertEqual(preview.printedTags, [rowID: tag])
                XCTAssertEqual(try Data(contentsOf: url), originalDocument)
            }
            try ShowInventoryScanDraft.setSavedPriceTagPreference(false, store: ledger)
            XCTAssertEqual(ShowInventoryScanDraft.savedPriceTagPreference(store: ledger), false)
            let preview = try XCTUnwrap(ShowInventoryScanDraft.savedPreview(store: ledger))
            XCTAssertEqual(preview.rows, [expected])
            XCTAssertEqual(preview.printedTags, [rowID: tag])
            let restored = try XCTUnwrap(ShowInventoryScanDraft.restore(store: ledger))
            XCTAssertEqual(restored.batch.session.id, document.sessionID)
            XCTAssertEqual(restored.batch.list.id, document.listID)
            XCTAssertNil(restored.batch.list.orderedCards.first?.inventoryLocation)
            XCTAssertFalse(restored.checkPriceTags)
            XCTAssertTrue(restored.hasRecordedTag(for: rowID))
            XCTAssertEqual(restored.tagReading(for: rowID), .detected(tag))
            XCTAssertEqual(ledger.book, originalLedger)
        }
    }

    func testLegacyAdditiveScanInheritsPreferenceAndAppendsToTheSameSourceAfterRestore() throws {
        let disk = Disk(), ledger = store(disk)
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        try ledger.seedInventory([seed(quantity: 21)], sourceLocationID: 9)
        let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, mode: .add)
        try SessionService.commitDraft(draft.batch, card: card("before pause"), context: draft.container.mainContext)
        let first = try XCTUnwrap(draft.rows().first)
        let listID = draft.batch.list.id, sessionID = draft.batch.session.id
        try draft.pause()

        // Emulate a saved document from the version that hardcoded additive checking off.
        let url = ledger.rescanDraftDirectory.appendingPathComponent("draft.json")
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        legacy["version"] = 1
        try JSONSerialization.data(withJSONObject: legacy).write(to: url, options: .atomic)
        XCTAssertNil(ShowInventoryScanDraft.savedPriceTagPreference(store: ledger))

        let resumed = try XCTUnwrap(ShowInventoryScanDraft.restore(store: ledger, legacyAdditivePriceTagPreference: true))
        XCTAssertTrue(resumed.checkPriceTags)
        XCTAssertEqual(ShowInventoryScanDraft.savedPriceTagPreference(store: ledger), true)
        XCTAssertEqual(resumed.batch.list.id, listID)
        XCTAssertEqual(resumed.batch.session.id, sessionID)
        XCTAssertEqual(try resumed.rows(), [first])
        try SessionService.commitDraft(resumed.batch, card: card("after pause"), context: resumed.container.mainContext)
        let rows = try resumed.rows()
        let second = try XCTUnwrap(rows.last)
        XCTAssertNotEqual(second.id, first.id)
        try resumed.recordTagReading(.detected(.individual(200)), for: second.id)
        XCTAssertEqual(resumed.tagCheck()?.readings, [second.id: .detected(.individual(200))])
        XCTAssertEqual(total(ledger), 21)

        try resumed.finish(in: ledger)
        let addition = try XCTUnwrap(ledger.inventoryListAdditions.last)
        XCTAssertEqual(total(ledger), 23)
        XCTAssertEqual(addition.listID, listID)
        XCTAssertEqual(addition.rows.map(\.sourceRowID), [first.id, second.id])
        XCTAssertNil(addition.rows.first?.tagRead, "Enabling does not classify an earlier unchecked copy")
        XCTAssertEqual(addition.rows.last?.tagRead, .detected(.individual(200)))
        XCTAssertNil(try ShowInventoryScanDraft.restore(store: ledger))
    }

    func testSavedScanTagSettingChangesOnlyOnExplicitToggleAndRetainsReadingsForCurrentRows() throws {
        let disk = Disk(), ledger = store(disk)
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, checkPriceTags: false, mode: .add)
        try SessionService.commitDraft(draft.batch, card: card("keep"), context: draft.container.mainContext)
        try draft.pause()
        let disabled = try XCTUnwrap(ShowInventoryScanDraft.restore(store: ledger, legacyAdditivePriceTagPreference: true))
        XCTAssertFalse(disabled.checkPriceTags)
        XCTAssertThrowsError(try ShowInventoryScanDraft.setSavedPriceTagPreference(true, store: ledger)) {
            XCTAssertEqual($0 as? ShowInventoryRescanFailure, .draftInUse)
        }
        try disabled.pause()

        try ShowInventoryScanDraft.setSavedPriceTagPreference(true, store: ledger)
        let enabled = try XCTUnwrap(ShowInventoryScanDraft.restore(store: ledger, legacyAdditivePriceTagPreference: false))
        XCTAssertTrue(enabled.checkPriceTags)
        let context = enabled.container.mainContext
        try SessionService.commitDraft(enabled.batch, card: card("remove"), context: context)
        let first = try XCTUnwrap(enabled.batch.list.orderedCards.first)
        let last = try XCTUnwrap(enabled.batch.list.orderedCards.last)
        let keptID = first.id, removedID = last.id
        try enabled.recordTagReading(.detected(.individual(200)), for: keptID)
        try enabled.recordTagReading(.detected(.individual(900)), for: removedID)
        try SessionService.removeScannedRow(last, from: enabled.batch.list, session: enabled.batch.session, context: context, store: ledger)
        XCTAssertFalse(enabled.hasRecordedTag(for: removedID))
        enabled.forgetTag(for: removedID)
        try enabled.pause()

        try ShowInventoryScanDraft.setSavedPriceTagPreference(false, store: ledger)
        let checked = try XCTUnwrap(ShowInventoryScanDraft.restore(store: ledger, legacyAdditivePriceTagPreference: true))
        XCTAssertFalse(checked.checkPriceTags)
        XCTAssertTrue(checked.hasRecordedTag(for: keptID))
        XCTAssertEqual(checked.tagReading(for: keptID), .detected(.individual(200)))
        XCTAssertFalse(checked.hasRecordedTag(for: removedID))
        XCTAssertEqual(checked.tagCheck()?.readings, [keptID: .detected(.individual(200))])

        try SessionService.commitDraft(checked.batch, card: card("unchecked"), context: checked.container.mainContext)
        try checked.finish(in: ledger)
        let completion = try XCTUnwrap(ledger.inventoryListAdditions.last)
        XCTAssertEqual(completion.rows.first?.tagRead, .detected(.individual(200)))
        XCTAssertNil(completion.rows.last?.tagRead, "An unobserved copy must not enter Check Tags with capture disabled")
        XCTAssertEqual(ledger.inventoryTagResults.count, 1)
    }

    func testReplacementTagTogglesPreserveChecksWithoutClassifyingUncheckedCopies() throws {
        for enableAgain in [false, true] {
            let disk = Disk(), ledger = store(disk)
            defer { try? FileManager.default.removeItem(at: disk.directory) }
            let matching = card("matching", price: 5)
            try ledger.seedInventory([seed(card: matching, quantity: 4)], sourceLocationID: 9)
            let lotID = try XCTUnwrap(ledger.inventory.first).id

            let enabled = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, checkPriceTags: true)
            try SessionService.commitDraft(enabled.batch, card: matching, context: enabled.container.mainContext)
            let photographed = try XCTUnwrap(enabled.rows().first)
            try enabled.recordTagReading(.detected(.individual(200)), for: photographed.id)
            try SessionService.commitDraft(enabled.batch, card: matching, context: enabled.container.mainContext)
            try enabled.pause()

            try ShowInventoryScanDraft.setSavedPriceTagPreference(false, store: ledger)
            let disabled = try XCTUnwrap(ShowInventoryScanDraft.restore(store: ledger))
            try SessionService.commitDraft(disabled.batch, card: matching, context: disabled.container.mainContext)
            try SessionService.commitDraft(disabled.batch, card: card("only unchecked"), context: disabled.container.mainContext)
            if enableAgain {
                try disabled.pause()
                try ShowInventoryScanDraft.setSavedPriceTagPreference(true, store: ledger)
                let resumed = try XCTUnwrap(ShowInventoryScanDraft.restore(store: ledger))
                try SessionService.commitDraft(resumed.batch, card: matching, context: resumed.container.mainContext)
                let latest = try XCTUnwrap(resumed.rows().last)
                try resumed.recordTagReading(.detected(.individual(500)), for: latest.id)
                try resumed.finish(in: ledger)
            } else {
                try disabled.finish(in: ledger)
            }

            let reopened = store(disk)
            let report = try XCTUnwrap(reopened.book.rescanTagReport)
            let mixed = try XCTUnwrap(report.rows.first { $0.inventoryID == lotID })
            let unchecked = try XCTUnwrap(report.rows.first { $0.inventoryID != lotID })
            XCTAssertEqual(mixed.keep, enableAgain ? 1 : 0)
            XCTAssertEqual(mixed.replace, 1)
            XCTAssertEqual(mixed.review, 1, "The unphotographed copy added while checking was enabled remains in review")
            XCTAssertEqual(mixed.uncheckedCopies, 1)
            XCTAssertEqual(mixed.stockQuantity, enableAgain ? 4 : 3)
            XCTAssertEqual(unchecked.checkedQuantity, 0)
            XCTAssertEqual(unchecked.stockQuantity, 1)
            XCTAssertEqual(total(reopened), enableAgain ? 5 : 4)
        }
    }

    func testContinuingFinishedShowScanRetainsSourceAndDoesNotReapplyAfterRecovery() throws {
        let disk = Disk(), ledger = store(disk)
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let initial = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, mode: .add)
        try SessionService.commitDraft(initial.batch, card: card("first"), context: initial.container.mainContext)
        let firstRowID = try XCTUnwrap(initial.rows().first).id
        try initial.finish(in: ledger)
        let source = try XCTUnwrap(ledger.scanSources.first)
        XCTAssertEqual(source.id, initial.batch.list.id)

        let continued = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, mode: .add, continuing: source)
        XCTAssertEqual(continued.continuedSourceID, source.id)
        XCTAssertEqual(continued.batch.list.id, source.id)
        XCTAssertEqual(continued.batch.list.name, source.name)
        XCTAssertTrue(try continued.rows().isEmpty)
        try SessionService.commitDraft(continued.batch, card: card("second"), context: continued.container.mainContext)
        let secondRowID = try XCTUnwrap(continued.rows().first).id
        try continued.pause()

        do {
            let resumed = try XCTUnwrap(ShowInventoryScanDraft.restore(store: ledger))
            XCTAssertEqual(resumed.id, continued.id)
            XCTAssertEqual(resumed.continuedSourceID, source.id)
            XCTAssertEqual(try resumed.rows().map(\.id), [secondRowID])
            disk.failAfterPersist = true
            XCTAssertThrowsError(try resumed.finish(in: ledger))
            disk.failAfterPersist = false
        }

        let reopened = store(disk)
        XCTAssertEqual(total(reopened), 2)
        XCTAssertEqual(reopened.scanSources.map(\.id), [source.id])
        XCTAssertEqual(reopened.inventoryListAdditions.map(\.listID), [source.id, source.id])
        XCTAssertEqual(reopened.inventoryListAdditions.flatMap(\.rows).map(\.sourceRowID), [firstRowID, secondRowID])
        XCTAssertTrue(reopened.hasOwnedInventoryOperation(continued.id))
        XCTAssertNil(try ShowInventoryScanDraft.restore(store: reopened))
        XCTAssertEqual(total(reopened), 2)
    }

    func testResumedReplacementCannotOverwriteWorkingStockUpdatedAfterPause() throws {
        let disk = Disk(), ledger = store(disk)
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        try ledger.seedInventory([seed(quantity: 3)], sourceLocationID: 9)
        let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, checkPriceTags: true)
        var replacement = card("replacement", condition: "Lightly Played")
        replacement.name = " \u{200B}=TEST(\"a,b\")"
        try SessionService.commitDraft(draft.batch, card: replacement, context: draft.container.mainContext)
        let row = try XCTUnwrap(draft.batch.list.cards.first)
        try draft.recordTagReading(.detected(.individual(500)), for: row.id)
        try SessionService.commitDraft(draft.batch, card: card("second"), context: draft.container.mainContext)
        let staged = try draft.rows()
        try draft.pause()
        let previous = store(disk)
        XCTAssertFalse(try XCTUnwrap(ShowInventoryScanDraft.savedPreview(store: previous)).stockChanged)
        try ledger.addOwnedInventory(listID: UUID(), listName: "Other owned cards", rows: [.init(card: card("other"))])

        let writes = disk.writes
        let manifest = ledger.rescanDraftDirectory.appendingPathComponent("draft.json")
        let original = try Data(contentsOf: manifest)
        XCTAssertThrowsError(try ShowInventoryScanDraft.restore(store: previous)) {
            XCTAssertEqual($0 as? ShowInventoryRescanFailure, .stockChanged)
        }
        XCTAssertEqual(total(previous), 4)
        let preview = try XCTUnwrap(ShowInventoryScanDraft.savedPreview(store: previous))
        XCTAssertTrue(preview.stockChanged)
        XCTAssertEqual(preview.draftID, draft.id)
        XCTAssertEqual(preview.rows, staged)
        XCTAssertEqual(preview.printedTags[row.id], .individual(500))
        let csv = preview.csv()
        XCTAssertTrue(csv.contains("\"1\",\"1\",\"Pokémon\",\"' \u{200B}=TEST(\"\"a,b\"\")\""))
        XCTAssertTrue(csv.contains("\"Lightly Played\""))
        XCTAssertTrue(csv.contains("\"$5\"\r\n"))
        XCTAssertTrue(csv.contains("\"2\",\"1\",\"Pokémon\",\"Inventory second\""))
        XCTAssertFalse(csv.contains("Inventory other"))
        XCTAssertEqual(try Data(contentsOf: manifest), original)
        XCTAssertEqual(disk.writes, writes)
        try ShowInventoryScanDraft.discardSavedDraft(store: ledger)
        XCTAssertFalse(ShowInventoryScanDraft.hasSavedDraft(store: ledger))
    }

    func testPausedBinderCountResumesAfterOtherStockChangesButRechecksAfterResume() throws {
        let disk = Disk(), ledger = store(disk)
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, location: .binder)
        try SessionService.commitDraft(draft.batch, card: card(), context: draft.container.mainContext)
        try draft.pause()
        let other = store(disk)
        try other.addOwnedInventory(listID: UUID(), listName: "Top", rows: [.init(card: card())], location: .topLoaders)
        let restored = try XCTUnwrap(ShowInventoryScanDraft.restore(store: ledger, location: .binder))
        XCTAssertEqual(restored.id, draft.id)
        let review = try restored.review(in: ledger)
        try other.addOwnedInventory(listID: UUID(), listName: "Binder", rows: [.init(card: card())], location: .binder)
        for action in [ShowInventoryScanDraft.Mode.add, .replace] {
            XCTAssertThrowsError(try restored.finish(in: ledger, reviewed: review, action: action)) {
                XCTAssertEqual($0 as? ShowInventoryRescanFailure, .stockChanged)
            }
        }
        try restored.pause()
        XCTAssertTrue(try XCTUnwrap(ShowInventoryScanDraft.savedPreview(store: ledger, location: .binder)).stockChanged)
        XCTAssertThrowsError(try ShowInventoryScanDraft.restore(store: ledger, location: .binder)) {
            XCTAssertEqual($0 as? ShowInventoryRescanFailure, .stockChanged)
        }
        XCTAssertEqual(total(ledger), 2)
        XCTAssertTrue(ledger.transactions.isEmpty)
    }

    func testReopeningTwoPhysicalCountsReplacesOnlyTheirOwnLocations() throws {
        let disk = Disk(), ledger = store(disk)
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let shared = card("stocked-in-both", price: 5)
        let seed = ShowInventorySeed(sourceInventoryID: 9, card: shared, quantity: 5)
        try ledger.seedInventory([seed], sourceLocationID: 9)
        try ledger.addOwnedInventory(listID: UUID(), listName: "Binder stock",
            rows: [.init(card: shared, quantity: 4)], location: .binder)

        let topDraft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger,
            checkPriceTags: true, location: .topLoaders)
        let binderDraft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, location: .binder)
        let binderSourceID = binderDraft.batch.list.id
        try SessionService.commitDraft(topDraft.batch, card: shared, context: topDraft.container.mainContext)
        try SessionService.commitDraft(binderDraft.batch, card: card("binder-only"), context: binderDraft.container.mainContext)
        let topRow = try XCTUnwrap(topDraft.batch.list.orderedCards.first)
        try topDraft.recordTagReading(.detected(.individual(500)), for: topRow.id)
        try topDraft.pause()
        try binderDraft.pause()
        XCTAssertEqual(total(ledger), 9)

        let reopened = store(disk)
        XCTAssertEqual(try ShowInventoryScanDraft.savedPreview(store: reopened)?.draftID, topDraft.id)
        XCTAssertEqual(try ShowInventoryScanDraft.savedPreview(store: reopened, location: .binder)?.draftID, binderDraft.id)
        let binder = try XCTUnwrap(ShowInventoryScanDraft.restore(store: reopened, location: .binder))
        XCTAssertEqual(binder.location, .binder)
        try binder.finish(in: reopened)
        XCTAssertEqual(reopened.inventory(in: .topLoaders).map(\.quantity), [5])
        XCTAssertEqual(reopened.inventory(in: .binder).map(\.card.identity.productID), ["binder-only"])
        XCTAssertFalse(ShowInventoryScanDraft.hasSavedDraft(store: reopened, location: .binder))
        XCTAssertTrue(ShowInventoryScanDraft.hasSavedDraft(store: reopened))

        let top = try XCTUnwrap(ShowInventoryScanDraft.restore(store: reopened))
        XCTAssertTrue(try top.isCurrent(in: reopened))
        XCTAssertEqual(top.tagReading(for: topRow.id), .detected(.individual(500)))
        try top.finish(in: reopened)
        XCTAssertEqual(reopened.inventory(in: .topLoaders).map(\.quantity), [1])
        XCTAssertEqual(reopened.inventory(in: .binder).map(\.quantity), [1])
        XCTAssertEqual(reopened.lastInventoryRescanID(in: .topLoaders), topDraft.id)
        XCTAssertEqual(reopened.lastInventoryRescanID(in: .binder), binderDraft.id)
        XCTAssertEqual(reopened.book.rescanTagReport(in: .topLoaders)?.rows.first?.matchingStickers,
            [.init(tag: .individual(500), copies: 1)])
        XCTAssertNil(reopened.book.rescanTagReport(in: .binder))
        XCTAssertFalse(ShowInventoryScanDraft.hasSavedDraft(store: reopened))
        let binderSource = try XCTUnwrap(reopened.scanSources.first { $0.id == binderSourceID })
        XCTAssertEqual(binderSource.location, .binder)
        XCTAssertEqual(reopened.finishedInventoryScan(operationID: binderDraft.id)?.location, .binder)
        XCTAssertThrowsError(try ShowInventoryScanDraft.start(game: "Pokémon", store: reopened,
            mode: .add, continuing: binderSource, location: .topLoaders)) {
            XCTAssertEqual($0 as? ShowInventoryRescanFailure, .draftUnavailable)
        }
    }

    func testScannerHomeResumesOnlyAvailablePausedScansAndCountsCopies() throws {
        let disk = Disk(), ledger = store(disk)
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let location = ShowInventoryLocation.website(601)
        let locations = [location, .topLoaders, .binder, location]
        let first = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, mode: .add)
        let context = first.container.mainContext
        let sample = card("add")
        try SessionService.commitDraft(first.batch, card: sample, context: context)
        let row = try XCTUnwrap(first.batch.list.cards.first)
        try CardListService.edit(row, card: sample, quantity: 3, cashOverride: nil,
                                 tradeOverride: nil, maximumOverride: nil, context: context)
        XCTAssertTrue(ShowInventoryScanDraft.homeResumes(store: ledger, locations: locations).isEmpty)
        try first.pause()
        let homeIndex = ledger.rescanDraftDirectory.appendingPathComponent("home.json")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)],
                                              ofItemAtPath: homeIndex.path)
        let game = "Magic: The Gathering"
        let second = try ShowInventoryScanDraft.start(game: game, store: ledger, location: location)
        try SessionService.commitDraft(second.batch, card: card("count", game: game),
            context: second.container.mainContext, inventoryLocation: location)
        try second.pause()

        let reopened = store(disk), writes = disk.writes
        let shortcuts = ShowInventoryScanDraft.homeResumes(store: reopened, locations: locations)
        XCTAssertEqual(shortcuts.map(\.id), [second.id, first.id])
        XCTAssertEqual(shortcuts.map(\.location), [location, .topLoaders])
        XCTAssertEqual(shortcuts.map(\.mode), [.replace, .add])
        XCTAssertEqual(shortcuts.compactMap(\.quantity), [1, 3])
        XCTAssertEqual(shortcuts.compactMap(\.game), [game, "Pokémon"])
        XCTAssertEqual(ShowInventoryScanDraft.homeResumes(store: reopened, locations: [.topLoaders]).map(\.id), [first.id])
        let count = try XCTUnwrap(shortcuts.first)
        let restored = try XCTUnwrap(ShowInventoryScanDraft.restore(store: reopened, location: count.location,
            expectedDraftID: count.id, expectedMode: count.mode))
        XCTAssertEqual(restored.batch.session.game, game)
        XCTAssertEqual(ShowInventoryScanDraft.homeResumes(store: reopened, locations: locations).map(\.id), [first.id])
        XCTAssertEqual(disk.writes, writes)
        try restored.pause()
    }

    func testScannerHomeRejectsStaleResumeAndPreservesConflictedCountForExport() throws {
        let disk = Disk(), ledger = store(disk)
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        do {
            let original = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger)
            try SessionService.commitDraft(original.batch, card: card("original"), context: original.container.mainContext)
            try original.pause()
        }
        let stale = try XCTUnwrap(ShowInventoryScanDraft.homeResumes(store: ledger, locations: [.topLoaders]).first)
        try ShowInventoryScanDraft.discardSavedDraft(store: ledger)
        XCTAssertNil(try ShowInventoryScanDraft.restore(store: ledger, expectedDraftID: stale.id, expectedMode: stale.mode))
        XCTAssertFalse(ShowInventoryScanDraft.hasSavedDraft(store: ledger))

        let fresh = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger)
        try SessionService.commitDraft(fresh.batch, card: card("fresh"), context: fresh.container.mainContext)
        try fresh.pause()
        try ledger.addOwnedInventory(listID: UUID(), listName: "Later", rows: [.init(card: card("later"))])
        let writes = disk.writes
        let saved = try XCTUnwrap(ShowInventoryScanDraft.homeResumes(store: ledger, locations: [.topLoaders]).first)
        XCTAssertEqual(saved.id, fresh.id)
        XCTAssertThrowsError(try ShowInventoryScanDraft.restore(store: ledger, expectedDraftID: stale.id, expectedMode: stale.mode)) {
            XCTAssertEqual($0 as? ShowInventoryRescanFailure, .draftExists)
        }
        XCTAssertThrowsError(try ShowInventoryScanDraft.restore(store: ledger, expectedMode: .add)) {
            XCTAssertEqual($0 as? ShowInventoryRescanFailure, .draftExists)
        }
        XCTAssertThrowsError(try ShowInventoryScanDraft.restore(store: ledger, expectedDraftID: saved.id, expectedMode: saved.mode)) {
            XCTAssertEqual($0 as? ShowInventoryRescanFailure, .stockChanged)
        }
        let preview = try XCTUnwrap(ShowInventoryScanDraft.savedPreview(store: ledger))
        XCTAssertEqual(preview.draftID, fresh.id)
        XCTAssertTrue(preview.stockChanged)
        XCTAssertEqual(preview.rows.map(\.card.identity.productID), ["fresh"])
        XCTAssertEqual(disk.writes, writes)
    }

    func testCustomLocationDraftSurvivesRelaunchAndFinishesOnlyItsOwnStock() throws {
        let disk = Disk(), ledger = store(disk)
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let destination = ShowInventoryLocation.website(601)
        let other = ShowInventoryLocation.website(602)
        try ledger.addOwnedInventory(listID: UUID(), listName: "Display stock",
            rows: [.init(card: card("old-display"), quantity: 3)], location: destination)
        try ledger.addOwnedInventory(listID: UUID(), listName: "Traditional stock",
            rows: [.init(card: card("unrelated"), quantity: 4)], location: .binder)

        let displayDraft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, checkPriceTags: true,
            location: destination)
        let otherDraft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, mode: .add, location: other)
        let displayCard = card("new-display", price: 5)
        try SessionService.commitDraft(displayDraft.batch, card: displayCard,
            context: displayDraft.container.mainContext, inventoryLocation: destination)
        try SessionService.commitDraft(otherDraft.batch, card: card("new-annex"),
            context: otherDraft.container.mainContext, inventoryLocation: other)
        let displayRow = try XCTUnwrap(displayDraft.batch.list.cards.first)
        try displayDraft.recordTagReading(.detected(.individual(500)), for: displayRow.id)
        try displayDraft.pause()
        try otherDraft.pause()

        let reopened = store(disk)
        XCTAssertEqual(try ShowInventoryScanDraft.savedPreview(store: reopened, location: destination)?.draftID, displayDraft.id)
        XCTAssertEqual(try ShowInventoryScanDraft.savedPreview(store: reopened, location: other)?.draftID, otherDraft.id)
        XCTAssertFalse(ShowInventoryScanDraft.hasSavedDraft(store: reopened, location: .binder))
        let restoredOther = try XCTUnwrap(ShowInventoryScanDraft.restore(store: reopened, location: other))
        try restoredOther.finish(in: reopened)
        let restored = try XCTUnwrap(ShowInventoryScanDraft.restore(store: reopened, location: destination))
        XCTAssertEqual(restored.location, destination)
        XCTAssertEqual(restored.batch.list.cards.first?.inventoryLocation, destination)
        XCTAssertEqual(restored.tagReading(for: displayRow.id), .detected(.individual(500)))
        XCTAssertTrue(try restored.isCurrent(in: reopened))
        try restored.finish(in: reopened)

        let final = store(disk)
        XCTAssertTrue(final.isLoaded)
        XCTAssertEqual(final.inventory(in: destination).map(\.card.identity.productID), ["new-display"])
        XCTAssertEqual(final.inventory(in: other).map(\.card.identity.productID), ["new-annex"])
        XCTAssertEqual(final.inventory(in: .binder).map(\.quantity), [4])
        XCTAssertEqual(final.lastInventoryRescanID(in: destination), displayDraft.id)
        XCTAssertEqual(final.finishedInventoryScan(operationID: displayDraft.id)?.location, destination)
        XCTAssertFalse(ShowInventoryScanDraft.hasSavedDraft(store: final, location: destination))
    }

    func testLegacyTopLoaderCountSurvivesUnrelatedBinderStockChanges() throws {
        for hasWebsiteSource in [true, false] {
            let disk = Disk(), ledger = store(disk)
            defer { try? FileManager.default.removeItem(at: disk.directory) }
            if hasWebsiteSource { try ledger.seedInventory([seed(quantity: 5)], sourceLocationID: 9) }
            let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger)
            try SessionService.commitDraft(draft.batch, card: card(), context: draft.container.mainContext)
            try draft.pause()

            // Recreate the checksum and manifest written before physical locations.
            let manifest = ledger.rescanDraftDirectory.appendingPathComponent("draft.json")
            var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let checksum = Data(SHA256.hash(data: try encoder.encode(ledger.inventory)))
            legacy.removeValue(forKey: "location")
            var baseline: [String: Any] = ["inventoryHash": checksum.base64EncodedString(),
                "mutationCount": ledger.book.costMutations.count]
            baseline["sourceLocationID"] = ledger.inventorySourceLocationID
            legacy["baseline"] = baseline
            try JSONSerialization.data(withJSONObject: legacy).write(to: manifest, options: .atomic)

            let binder = card("binder")
            if hasWebsiteSource {
                try ledger.addOwnedInventory(listID: UUID(), listName: "Binder stock",
                    rows: [.init(card: binder, quantity: 2)], location: .binder)
            } else {
                try ledger.seedInventory([seed(card: binder, quantity: 2)], sourceLocationID: 9, location: .binder)
            }
            let restored = try XCTUnwrap(ShowInventoryScanDraft.restore(store: store(disk)))
            XCTAssertEqual(restored.location, .topLoaders)
            XCTAssertTrue(try restored.isCurrent(in: ledger))
            try restored.finish(in: ledger)
            XCTAssertEqual(ledger.inventory(in: .topLoaders).map(\.quantity), [1])
            XCTAssertEqual(ledger.inventory(in: .binder).map(\.quantity), [2])
        }
    }

    func testCompletedInventoryDraftRecoversWithoutReapplyingAfterFinishInterruption() throws {
        for mode in [ShowInventoryScanDraft.Mode.add, .replace] {
            let disk = Disk(), ledger = store(disk)
            defer { try? FileManager.default.removeItem(at: disk.directory) }
            try ledger.seedInventory([seed(quantity: 21)], sourceLocationID: 9)
            let showID = try ledger.create(name: "Show", startingCents: 5_000)
            let draftID: UUID
            do {
                let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, mode: mode)
                draftID = draft.id
                try SessionService.commitDraft(draft.batch, card: card("new"), context: draft.container.mainContext)
                try draft.pause()
                XCTAssertEqual(ShowInventoryScanDraft.savedMode(store: ledger), mode)
            }
            do {
                let restored = try XCTUnwrap(ShowInventoryScanDraft.restore(store: store(disk)))
                XCTAssertEqual(restored.id, draftID)
                disk.failAfterPersist = true
                XCTAssertThrowsError(try restored.finish(in: ledger))
                XCTAssertEqual(total(ledger), 21)
                disk.failAfterPersist = false
            }

            let reopened = store(disk)
            XCTAssertEqual(total(reopened), mode == .add ? 22 : 1)
            XCTAssertEqual(reopened.activeShow?.id, showID)
            XCTAssertEqual(reopened.activeShow?.startingCents, 5_000)
            XCTAssertTrue(reopened.transactions.isEmpty)
            XCTAssertEqual(reopened.inventoryListAdditions.count, mode == .add ? 1 : 0)
            XCTAssertEqual(reopened.lastInventoryRescanID, mode == .replace ? draftID : nil)
            let writes = disk.writes
            XCTAssertTrue(ShowInventoryScanDraft.homeResumes(store: reopened, locations: [.topLoaders]).isEmpty)
            XCTAssertTrue(ShowInventoryScanDraft.hasSavedDraft(store: reopened))
            XCTAssertNil(try ShowInventoryScanDraft.restore(store: reopened))
            XCTAssertFalse(ShowInventoryScanDraft.hasSavedDraft(store: reopened))
            XCTAssertEqual(disk.writes, writes)
        }
    }

    func testReopenedShowScannerConfirmsNewPhotosIntoTheSameDurableStagedList() async throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 21)], sourceLocationID: 9)
        let batchID: UUID, listID: UUID, originalRowID: UUID
        let opening = card("p:142"), repeated = card("p:255")
        do {
            let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, mode: .add)
            let provider = ResumedShowScannerProvider()
            let model = ScannerViewModel(provider: provider, pricing: StockCountPricing())
            let context = draft.container.mainContext
            batchID = draft.batch.session.id
            listID = draft.batch.list.id
            model.start(game: "Pokémon", list: draft.batch.list, context: context, session: draft.batch.session,
                        draft: draft.batch, inventoryLocation: draft.location)
            try await confirmShowPhoto(opening, provider: provider, model: model, draft: draft)
            originalRowID = try XCTUnwrap(draft.rows().first?.id)
            model.stop()
            try draft.pause()
        }
        XCTAssertEqual(total(ledger), 21)
        let appendedIDs: [UUID]
        do {
            let draft = try XCTUnwrap(ShowInventoryScanDraft.restore(store: ledger))
            let provider = ResumedShowScannerProvider()
            let model = ScannerViewModel(provider: provider, pricing: StockCountPricing())
            let context = draft.container.mainContext
            XCTAssertEqual(draft.batch.session.id, batchID)
            XCTAssertEqual(draft.batch.list.id, listID)
            XCTAssertEqual(try draft.rows().map(\.id), [originalRowID])
            model.start(game: "Pokémon", list: draft.batch.list, context: context, session: draft.batch.session,
                        draft: draft.batch, inventoryLocation: draft.location)
            try await confirmShowPhoto(repeated, provider: provider, model: model, draft: draft)
            try await confirmShowPhoto(repeated, provider: provider, model: model, draft: draft)
            model.stop() // Backgrounding retires capture without changing the staging store.
            model.start(game: "Pokémon", list: draft.batch.list, context: context, session: draft.batch.session,
                        draft: draft.batch, inventoryLocation: draft.location)
            try await confirmShowPhoto(opening, provider: provider, model: model, draft: draft)
            model.stop()
            XCTAssertEqual(draft.batch.session.addedQuantity, 4)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<CardList>()), 1)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<ScanSession>()), 1)
            appendedIDs = try draft.rows().map(\.id)
            XCTAssertEqual(Set(appendedIDs).count, 4, "Separate photos count distinct physical copies")
            try draft.pause()
        }
        XCTAssertEqual(total(ledger), 21, "A staged source updates only when explicitly committed")
        let restored = try XCTUnwrap(ShowInventoryScanDraft.restore(store: ledger))
        let rows = try restored.rows()
        XCTAssertEqual(rows.map(\.id), appendedIDs)
        XCTAssertEqual(rows.map(\.quantity), [1, 1, 1, 1])
        XCTAssertEqual(rows.map(\.card.identity.productID),
                       [opening.identity.productID, repeated.identity.productID, repeated.identity.productID, opening.identity.productID])
        try restored.finish(in: ledger)
        XCTAssertEqual(total(ledger), 25)
    }

    private func confirmShowPhoto(_ card: CardCandidate, provider: ResumedShowScannerProvider,
                                  model: ScannerViewModel, draft: ShowInventoryScanDraft) async throws {
        let before = draft.batch.list.quantity
        let photo = ScanResult(id: UUID(), candidates: [card], accepted: true, same: false)
        provider.send(photo)
        try await waitForScanner { model.result?.id == photo.id && !model.priceLoading }
        XCTAssertEqual(draft.batch.list.quantity, before)
        model.selectAndAdd(card, list: draft.batch.list, context: draft.container.mainContext)
        try await waitForScanner { !model.selectionInProgress }
        XCTAssertNil(model.error)
        XCTAssertEqual(draft.batch.list.quantity, before + 1)
        XCTAssertNil(model.selected)
    }

    private func waitForScanner(_ ready: () -> Bool) async throws {
        for _ in 0..<200 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw URLError(.timedOut)
    }

    func testRescanWriteFailureRollsBackAndStaleDraftCannotOverwriteNewStock() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 2)], sourceLocationID: 9)
        let original = ledger.inventory, bytes = disk.data
        let count = [ShowIncomingCard(card: card("new"), quantity: 4)]
        disk.fail = true
        XCTAssertThrowsError(try ledger.replaceWithOwnedCount(count, expectedInventory: original, expectedRescanID: nil)) {
            XCTAssertEqual($0 as? ShowBudgetStoreFailure, .saveFailed)
        }
        XCTAssertEqual(ledger.inventory, original)
        XCTAssertEqual(disk.data, bytes)
        XCTAssertNil(ledger.lastInventoryRescanID)

        disk.fail = false
        try ledger.replaceWithOwnedCount(count, expectedInventory: original, expectedRescanID: nil)
        let saved = ledger.inventory
        XCTAssertEqual(total(ledger), 4)
        XCTAssertThrowsError(try ledger.replaceWithOwnedCount(count, expectedInventory: saved, expectedRescanID: nil))
        XCTAssertEqual(store(disk).inventory, saved)
    }

    func testSeventyFourSourceRowsReplaceEightySixWorkingCopiesWithEightyAcrossDuplicateSKULots() throws {
        let disk = Disk(), ledger = store(disk)
        let shared = card("shared")
        var existing = [seed(1, card: shared, quantity: 7), seed(2, card: shared, quantity: 7)]
        existing += (3...74).map { seed($0, card: card("product-\($0)", sku: String($0))) }
        try ledger.seedInventory(existing, sourceLocationID: 9)
        let knownID = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.setInventoryCost(itemID: knownID, totalCostCents: 1_000)
        let original = ledger.inventory
        XCTAssertEqual(total(ledger), 86)

        var refreshed = [seed(1_001, card: shared, quantity: 4), seed(1_002, card: shared, quantity: 4)]
        refreshed += (3...74).map { seed(1_000 + $0, card: card("product-\($0)", sku: String($0))) }
        XCTAssertEqual(refreshed.count, 74)
        let result = try ledger.reconcileInventory(refreshed, sourceLocationID: 9,
            snapshotID: snapshot("74 rows / 80 copies"))

        XCTAssertEqual(result.totalQuantity, 80)
        XCTAssertEqual(result.addedQuantity, 0)
        XCTAssertEqual(result.removedQuantity, 6)
        XCTAssertFalse(result.unchangedSnapshot)
        XCTAssertEqual(total(ledger), 80)
        XCTAssertEqual(ledger.inventory.map(\.id), original.map(\.id))
        XCTAssertEqual(ledger.inventory.map(\.card), original.map(\.card))
        XCTAssertEqual(try item(knownID, in: ledger).quantity, 7)
        XCTAssertEqual(try item(knownID, in: ledger).remainingCostCents, 1_000)
        XCTAssertEqual(ledger.inventory.filter { $0.card.identity == shared.identity }.map(\.quantity).sorted(), [1, 7])
        XCTAssertEqual(ledger.inventoryReconciliations.count, 1)
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testReductionKeepsReceiptQuotesLotIdentityAndEveryRemainingCostCentWithoutPostingCash() throws {
        let disk = Disk(), ledger = store(disk)
        let originalCard = card(price: 10)
        try ledger.seedInventory([seed(card: originalCard, quantity: 3)], sourceLocationID: 9)
        let stockID = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.setInventoryCost(itemID: stockID, totalCostCents: 1_000)
        let showID = try ledger.create(name: "Inventory show", startingCents: 30_000)
        let sold = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: stockID, quantity: 1)], saleReceivedCents: 1_000), showID: showID)
        let cash = try XCTUnwrap(ledger.activeShow).totals()
        let profit = try ledger.profitSummary()
        let adjustments = ledger.costAdjustments

        let result = try ledger.reconcileInventory([seed(99, card: card(price: 99), quantity: 1)],
            sourceLocationID: 9, snapshotID: snapshot("reduce after sale"))

        XCTAssertEqual(result.removedQuantity, 1)
        let retained = try item(stockID, in: ledger)
        XCTAssertEqual(retained.quantity, 1)
        XCTAssertEqual(retained.remainingCostCents, 333)
        XCTAssertEqual(retained.card, originalCard)
        XCTAssertEqual(ledger.transactions, [sold])
        XCTAssertEqual(sold.totalCostCents, 334)
        XCTAssertEqual(sold.outgoing.first?.card, originalCard)
        XCTAssertEqual(try XCTUnwrap(ledger.activeShow).totals(), cash)
        XCTAssertEqual(try ledger.profitSummary(), profit)
        XCTAssertEqual(ledger.costAdjustments, adjustments)
        let mutation = try XCTUnwrap(ledger.book.costMutations.last)
        XCTAssertEqual(mutation.kind, .reconciliation)
        XCTAssertEqual(mutation.changes.first?.before?.quantity, 2)
        XCTAssertEqual(mutation.changes.first?.before?.remainingCostCents, 666)
        XCTAssertEqual(mutation.changes.first?.after.quantity, 1)
        XCTAssertEqual(mutation.changes.first?.after.remainingCostCents, 333)
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testIncreaseAddsOnlyNetNewCopiesAsSeparateUnknownCostLots() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 2)], sourceLocationID: 9)
        let original = try XCTUnwrap(ledger.inventory.first)
        try ledger.setInventoryCost(itemID: original.id, totalCostCents: 1_400)
        let retained = try item(original.id, in: ledger)

        let result = try ledger.reconcileInventory([seed(100, card: card(price: 90), quantity: 5)],
            sourceLocationID: 9, snapshotID: snapshot("increase"))

        XCTAssertEqual(result.addedQuantity, 3)
        XCTAssertEqual(result.removedQuantity, 0)
        XCTAssertEqual(total(ledger), 5)
        XCTAssertEqual(try item(original.id, in: ledger), retained)
        let added = try XCTUnwrap(ledger.inventory.first { $0.id != original.id })
        XCTAssertEqual(added.quantity, 3)
        XCTAssertNil(added.remainingCostCents)
        XCTAssertNil(added.acquiredByTransactionID)
        XCTAssertEqual(added.acquiredByReconciliationID, ledger.inventoryReconciliations.first?.id)
        XCTAssertEqual(added.card.marketPrice, 90)
        XCTAssertEqual(ledger.inventoryReconciliations.first?.createdInventoryIDs, [added.id])
        XCTAssertTrue(ledger.transactions.isEmpty)
        XCTAssertTrue(ledger.book.shows.isEmpty)
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testDuplicateSourceRowsCanExceedOneLotQuantityLimitWithoutLosingCopies() throws {
        let disk = Disk(), ledger = store(disk)
        let limit = ShowBudgetBook.maximumQuantity
        let source = [seed(1, quantity: limit), seed(2, quantity: 7)]

        let result = try ledger.reconcileInventory(source, sourceLocationID: 9,
            snapshotID: snapshot("aggregate larger than one lot"))

        XCTAssertEqual(result.addedQuantity, limit + 7)
        XCTAssertEqual(result.totalQuantity, limit + 7)
        XCTAssertEqual(ledger.inventory.map(\.quantity).sorted(), [7, limit])
        XCTAssertEqual(Set(ledger.inventory.map { $0.card.identity }).count, 1)
        XCTAssertTrue(ledger.inventory.allSatisfy { $0.remainingCostCents == nil })
        XCTAssertEqual(ledger.inventoryReconciliations.first?.createdInventoryIDs.count, 2)
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testExactVariantIdentityIncludesGameLanguageConditionAndSKU() throws {
        let disk = Disk(), ledger = store(disk)
        let variants = [card(), card(condition: "Lightly Played"), card(language: "Japanese"),
            card(game: "Magic"), card(sku: "200"), card(sku: nil)]
        XCTAssertEqual(Set(variants.prefix(4).map(\.id)).count, 1,
            "CardCandidate.id alone omits game, language, and condition")
        try ledger.seedInventory(variants.enumerated().map { seed($0.offset + 1, card: $0.element, quantity: 2) },
            sourceLocationID: 9)
        let ids = ledger.inventory.map(\.id)
        let refreshed = variants.enumerated().map { seed(100 + $0.offset, card: $0.element, quantity: $0.offset % 2 == 0 ? 1 : 2) }

        let result = try ledger.reconcileInventory(refreshed, sourceLocationID: 9,
            snapshotID: snapshot("exact variants"))

        XCTAssertEqual(result.addedQuantity, 0)
        XCTAssertEqual(result.removedQuantity, 3)
        XCTAssertEqual(ledger.inventory.map(\.id), ids)
        XCTAssertEqual(ledger.inventory.map(\.quantity), [1, 2, 1, 2, 1, 2])
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testSourceIdentityChangeRetiresOldConditionWithoutMutatingReceiptCard() throws {
        let disk = Disk(), ledger = store(disk)
        let nearMint = card()
        try ledger.seedInventory([seed(card: nearMint, quantity: 2)], sourceLocationID: 9)
        let original = try XCTUnwrap(ledger.inventory.first)
        try ledger.setInventoryCost(itemID: original.id, totalCostCents: 1_400)
        let showID = try ledger.create(name: "Variant show", startingCents: 10_000)
        let sold = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: original.id, quantity: 1)], saleReceivedCents: 1_000), showID: showID)
        let lightlyPlayed = card(price: 7, condition: "Lightly Played")
        let result = try ledger.reconcileInventory([seed(card: lightlyPlayed, quantity: 1)],
            sourceLocationID: 9, snapshotID: snapshot("condition corrected"))

        XCTAssertEqual(result.addedQuantity, 1)
        XCTAssertEqual(result.removedQuantity, 1)
        XCTAssertEqual(try item(original.id, in: ledger).quantity, 0)
        XCTAssertEqual(try item(original.id, in: ledger).remainingCostCents, 0)
        XCTAssertEqual(try item(original.id, in: ledger).card, nearMint)
        XCTAssertEqual(ledger.transactions, [sold])
        let replacement = try XCTUnwrap(ledger.inventory.first { $0.id != original.id })
        XCTAssertEqual(replacement.card, lightlyPlayed)
        XCTAssertNil(replacement.remainingCostCents)
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testFreshImportKeepsMissingLocalPurchaseWithItsCostAndCashHistory() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 2)], sourceLocationID: 9)
        let showID = try ledger.create(name: "Local purchase show", startingCents: 30_000)
        let bought = try ledger.recordTransaction(.init(kind: .purchase,
            incoming: [.init(card: card("local"), quantity: 3)], incomingValueCents: 2_100), showID: showID)
        let acquiredID = try XCTUnwrap(bought.incoming.first?.inventoryID)
        let acquired = try item(acquiredID, in: ledger)
        let cash = try XCTUnwrap(ledger.activeShow).totals()

        let result = try ledger.reconcileInventory([seed(quantity: 2)], sourceLocationID: 9,
            snapshotID: snapshot("website omits purchase"))

        XCTAssertEqual(result.removedQuantity, 0)
        XCTAssertEqual(result.totalQuantity, 5)
        XCTAssertEqual(total(ledger), 5)
        XCTAssertEqual(try item(acquiredID, in: ledger), acquired)
        XCTAssertEqual(ledger.transactions, [bought])
        XCTAssertEqual(try XCTUnwrap(ledger.activeShow).totals(), cash)
        XCTAssertEqual(ledger.inventoryReconciliations.last?.mode, .merge)
        try ledger.undoTransaction(bought.id)
        XCTAssertEqual(try item(acquiredID, in: ledger).quantity, 0)
        XCTAssertEqual(total(ledger), 2)
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testWebsiteMergeAdoptsRecountConfirmedPurchaseAndReplaysEarlierImport() throws {
        let disk = Disk(), ledger = store(disk)
        let show = try ledger.create(name: "Recount and import", startingCents: 10_000)
        let unidentified = card("731", sku: nil)
        let identified = card("p:731", sku: "9001")
        let purchase = try ledger.recordTransaction(.init(kind: .purchase,
            incoming: [.init(card: unidentified)], incomingValueCents: 2_000), showID: show)
        let originalID = try XCTUnwrap(purchase.incoming.first?.inventoryID)
        let earlier = try ledger.reconcileInventory([seed(card: identified)], sourceLocationID: 9,
            snapshotID: snapshot("website card before the purchase SKU was confirmed"))
        XCTAssertEqual(earlier.addedQuantity, 1)
        XCTAssertEqual(earlier.totalQuantity, 2)
        try ledger.reconcileInventory([], sourceLocationID: 9, snapshotID: snapshot("website card removed before recount"))
        try ledger.replaceWithOwnedCount([.init(card: identified)], expectedInventory: ledger.inventory,
            expectedRescanID: nil)
        let merged = try ledger.reconcileInventory([seed(card: identified)], sourceLocationID: 9,
            snapshotID: snapshot("website adds the physically counted card"))
        XCTAssertEqual(merged.addedQuantity, 0)
        XCTAssertEqual(merged.totalQuantity, 1)
        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        let available = reopened.inventory.filter { $0.quantity > 0 }
        XCTAssertEqual(available.count, 1)
        XCTAssertEqual(available.first?.adoptedFromInventoryID, originalID)
        XCTAssertEqual(available.first?.remainingCostCents, 2_000)
        XCTAssertEqual(available.first?.card.identity.productID, "p:731")
        XCTAssertEqual(available.first?.recountCard.identity.skuID, "9001")
        XCTAssertEqual(try item(originalID, in: reopened).card, unidentified)
        XCTAssertEqual(reopened.transactions.first?.incoming.first?.card.identity.productID, "731")
        XCTAssertNil(reopened.transactions.first?.incoming.first?.card.identity.skuID)
    }

    func testMergeAdoptsNewWebsiteCopiesWithoutDuplicatingLocalStockOrLosingCost() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 2)], sourceLocationID: 9)
        let showID = try ledger.create(name: "Local and source copies", startingCents: 30_000)
        let bought = try ledger.recordTransaction(.init(kind: .purchase,
            incoming: [.init(card: card("newly uploaded"), quantity: 3)], incomingValueCents: 1_000), showID: showID)
        let localID = try XCTUnwrap(bought.incoming.first?.inventoryID)
        let local = try item(localID, in: ledger)
        let cash = try XCTUnwrap(ledger.activeShow).totals()
        let rows = [seed(quantity: 2), seed(2, card: card("newly uploaded"), quantity: 2)]
        let marker = snapshot("two local copies now on the website")

        let result = try ledger.reconcileInventory(rows, sourceLocationID: 9, snapshotID: marker)
        XCTAssertEqual(result.totalQuantity, 5, "The two matched website copies must not duplicate the locally bought cards")
        let retained = try item(localID, in: ledger)
        XCTAssertEqual(retained.quantity, 1); XCTAssertEqual(retained.remainingCostCents, 333)
        XCTAssertEqual(retained.acquiredByTransactionID, bought.id)
        let adopted = try XCTUnwrap(ledger.inventory.first { $0.adoptedFromInventoryID == localID })
        XCTAssertEqual(adopted.quantity, 2); XCTAssertEqual(adopted.remainingCostCents, 667)
        XCTAssertEqual(adopted.sourceInventoryID, 2); XCTAssertEqual(adopted.sourceLocationID, 9)
        XCTAssertNil(adopted.acquiredByTransactionID)
        XCTAssertEqual(adopted.acquiredByReconciliationID, ledger.inventoryReconciliations.last?.id)
        let retainedCost = try XCTUnwrap(retained.remainingCostCents)
        let adoptedCost = try XCTUnwrap(adopted.remainingCostCents)
        XCTAssertEqual(retainedCost + adoptedCost, try XCTUnwrap(local.remainingCostCents))
        XCTAssertEqual(ledger.transactions, [bought]); XCTAssertEqual(bought.incoming.first?.inventoryID, localID)
        XCTAssertEqual(try XCTUnwrap(ledger.activeShow).totals(), cash)
        XCTAssertEqual(store(disk).book, ledger.book)

        let saved = ledger.book, writes = disk.writes
        XCTAssertTrue(try ledger.reconcileInventory(rows, sourceLocationID: 9, snapshotID: marker).unchangedSnapshot)
        XCTAssertEqual(ledger.book, saved); XCTAssertEqual(disk.writes, writes)
        _ = try ledger.reconcileInventory(rows, sourceLocationID: 9, snapshotID: snapshot("same website quantities fetched again"))
        XCTAssertEqual(try item(localID, in: ledger), retained)
        XCTAssertEqual(try item(adopted.id, in: ledger), adopted)
        XCTAssertEqual(total(ledger), 5)
        XCTAssertThrowsError(try ledger.undoTransaction(bought.id)) {
            XCTAssertEqual($0 as? ShowTransactionFailure, .inventoryReconciled,
                           "Adopted copies retain their purchase provenance; Undo cannot strand them in source stock")
        }
        XCTAssertEqual(store(disk).book, ledger.book)

        let reopened = store(disk)
        let sold = try reopened.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: adopted.id, quantity: 1)], saleReceivedCents: 1_000), showID: showID)
        XCTAssertEqual(sold.totalCostCents, 334)
        XCTAssertEqual(try item(adopted.id, in: reopened).quantity, 1)
        XCTAssertEqual(try item(adopted.id, in: reopened).remainingCostCents, 333)
        XCTAssertEqual(try item(adopted.id, in: reopened).adoptedFromInventoryID, localID)
        XCTAssertEqual(try item(localID, in: reopened), retained)
        XCTAssertEqual(reopened.transactions.first, bought)
        XCTAssertEqual(total(reopened), 4)
        XCTAssertEqual(store(disk).book, reopened.book)
    }

    func testWebsiteAdoptionPreservesPlacementAndCostAcrossASplitPurchaseLot() throws {
        let disk = Disk(), ledger = store(disk)
        let boughtCard = card("moved-before-website-adoption")
        let show = try ledger.create(name: "Website adoption with split stock", startingCents: 30_000)
        let purchase = try ledger.recordTransaction(.init(kind: .purchase,
            incoming: [.init(card: boughtCard, quantity: 5)], incomingValueCents: 5_000), showID: show)
        let localID = try XCTUnwrap(purchase.incoming.first?.inventoryID)
        try ledger.moveInventory(itemID: localID, quantity: 2, from: .topLoaders, to: .binder)
        let rows = [seed(9, card: boughtCard, quantity: 4)]
        let marker = snapshot("split-lot adoption")

        let result = try ledger.reconcileInventory(rows, sourceLocationID: 9, snapshotID: marker, location: .binder)
        XCTAssertEqual(result.totalQuantity, 5)
        XCTAssertEqual(result.addedQuantity, 0)
        XCTAssertEqual(result.removedQuantity, 0)
        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        let local = try item(localID, in: reopened)
        XCTAssertEqual(local.quantity(in: .topLoaders), 1)
        XCTAssertEqual(local.quantity(in: .binder), 0)
        XCTAssertEqual(local.remainingCostCents, 1_000)
        XCTAssertEqual(local.acquiredByTransactionID, purchase.id)
        let adopted = try XCTUnwrap(reopened.inventory.first { $0.adoptedFromInventoryID == localID })
        XCTAssertEqual(adopted.quantity(in: .topLoaders), 2)
        XCTAssertEqual(adopted.quantity(in: .binder), 2)
        XCTAssertEqual(adopted.remainingCostCents, 4_000)
        XCTAssertEqual(adopted.sourceInventoryID, 9)
        XCTAssertEqual(adopted.sourceLocationID, 9)
        XCTAssertEqual(reopened.inventorySource(forLotID: adopted.id)?.id, .transaction(purchase.id))
        XCTAssertEqual(reopened.availableInventory(forSource: .website(9)).map(\.id), [adopted.id])
        XCTAssertEqual(reopened.transactions, [purchase])
        let saved = reopened.book
        XCTAssertTrue(try reopened.reconcileInventory(rows, sourceLocationID: 9, snapshotID: marker,
            location: .binder).unchangedSnapshot)
        XCTAssertEqual(reopened.book, saved)
    }

    func testReplaceRemovesUnmatchedLocalStockWhilePreservingReceiptAndCashHistory() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 2)], sourceLocationID: 9)
        let showID = try ledger.create(name: "Replace website inventory", startingCents: 30_000)
        let bought = try ledger.recordTransaction(.init(kind: .purchase,
            incoming: [.init(card: card("not on website"), quantity: 3)], incomingValueCents: 2_100), showID: showID)
        let localID = try XCTUnwrap(bought.incoming.first?.inventoryID)
        let cash = try XCTUnwrap(ledger.activeShow).totals()
        let result = try ledger.reconcileInventory([seed(quantity: 2)], sourceLocationID: 9,
            snapshotID: snapshot("explicit replace"), mode: .replace)
        XCTAssertEqual(result.totalQuantity, 2); XCTAssertEqual(result.removedQuantity, 3)
        XCTAssertEqual(try item(localID, in: ledger).quantity, 0)
        XCTAssertEqual(try item(localID, in: ledger).remainingCostCents, 0)
        XCTAssertEqual(ledger.transactions, [bought]); XCTAssertEqual(try XCTUnwrap(ledger.activeShow).totals(), cash)
        XCTAssertEqual(ledger.inventoryReconciliations.last?.mode, .replace)
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testMergeDecreaseConsumesOnlySourceCostForTheSameCardIdentity() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 4)], sourceLocationID: 9)
        let sourceID = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.setInventoryCost(itemID: sourceID, totalCostCents: 1_000)
        let showID = try ledger.create(name: "Source decrease keeps local copies", startingCents: 30_000)
        let bought = try ledger.recordTransaction(.init(kind: .purchase,
            incoming: [.init(card: card(), quantity: 2)], incomingValueCents: 1_400), showID: showID)
        let localID = try XCTUnwrap(bought.incoming.first?.inventoryID)
        let local = try item(localID, in: ledger)
        let cash = try XCTUnwrap(ledger.activeShow).totals()

        let result = try ledger.reconcileInventory([seed(quantity: 1)], sourceLocationID: 9,
            snapshotID: snapshot("website reduces the shared identity"))

        XCTAssertEqual(result.removedQuantity, 3); XCTAssertEqual(result.addedQuantity, 0)
        XCTAssertEqual(result.totalQuantity, 3)
        XCTAssertEqual(try item(sourceID, in: ledger).quantity, 1)
        XCTAssertEqual(try item(sourceID, in: ledger).remainingCostCents, 250)
        XCTAssertEqual(try item(localID, in: ledger), local)
        XCTAssertEqual(ledger.transactions, [bought]); XCTAssertEqual(try XCTUnwrap(ledger.activeShow).totals(), cash)
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testReplaceAdoptsSurvivingLocalCopiesBeforeAnUnchangedMerge() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 2)], sourceLocationID: 9)
        let showID = try ledger.create(name: "Replace then merge", startingCents: 30_000)
        let bought = try ledger.recordTransaction(.init(kind: .purchase,
            incoming: [.init(card: card("surviving local"), quantity: 2)], incomingValueCents: 1_000), showID: showID)
        let localID = try XCTUnwrap(bought.incoming.first?.inventoryID)
        let source = [seed(2, card: card("surviving local"), quantity: 1)]
        let cash = try XCTUnwrap(ledger.activeShow).totals()

        let replaced = try ledger.reconcileInventory(source, sourceLocationID: 9,
            snapshotID: snapshot("replace keeps one known local copy"), mode: .replace)

        XCTAssertEqual(replaced.totalQuantity, 1)
        XCTAssertEqual(try item(localID, in: ledger).quantity, 0)
        XCTAssertEqual(try item(localID, in: ledger).remainingCostCents, 0)
        let adopted = try XCTUnwrap(ledger.inventory.first { $0.adoptedFromInventoryID == localID })
        XCTAssertEqual(adopted.quantity, 1); XCTAssertEqual(adopted.remainingCostCents, 500)
        XCTAssertEqual(adopted.sourceInventoryID, 2)
        XCTAssertNil(adopted.acquiredByTransactionID)
        XCTAssertEqual(ledger.transactions, [bought]); XCTAssertEqual(try XCTUnwrap(ledger.activeShow).totals(), cash)
        XCTAssertEqual(store(disk).book, ledger.book)

        let merged = try ledger.reconcileInventory(source, sourceLocationID: 9,
            snapshotID: snapshot("merge after explicit replace"))
        XCTAssertEqual(merged.totalQuantity, 1); XCTAssertEqual(merged.addedQuantity, 0)
        XCTAssertEqual(try item(adopted.id, in: ledger), adopted)
        XCTAssertThrowsError(try ledger.undoTransaction(bought.id)) {
            XCTAssertEqual($0 as? ShowTransactionFailure, .inventoryReconciled)
        }
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testMergeNeverAdoptsLocalCardsWithAnotherLanguageConditionOrSKU() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed()], sourceLocationID: 9)
        let showID = try ledger.create(name: "Exact local identity", startingCents: 30_000)
        let variants = [card("variant", condition: "Lightly Played"), card("variant", language: "Japanese"),
                        card("variant", sku: "200")]
        let bought = try ledger.recordTransaction(.init(kind: .purchase,
            incoming: variants.map { .init(card: $0, quantity: 1) }, incomingValueCents: 900), showID: showID)
        let locals = try bought.incoming.map { try item($0.inventoryID, in: ledger) }

        let result = try ledger.reconcileInventory([seed(), seed(2, card: card("variant"))],
            sourceLocationID: 9, snapshotID: snapshot("different exact local variants"))

        XCTAssertEqual(result.addedQuantity, 1); XCTAssertEqual(result.totalQuantity, 5)
        for local in locals { XCTAssertEqual(try item(local.id, in: ledger), local) }
        XCTAssertFalse(ledger.inventory.contains { $0.adoptedFromInventoryID != nil })
        XCTAssertEqual(ledger.transactions, [bought])
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testUnchangedWebsiteBaselineAfterLocalSalesDoesNotAdoptRemainingLocalCopies() throws {
        let disk = Disk(), ledger = store(disk)
        let source = [seed(quantity: 3)]
        try ledger.seedInventory(source, sourceLocationID: 9)
        _ = try ledger.reconcileInventory(source, sourceLocationID: 9, snapshotID: snapshot("prior website count"))
        let sourceID = try XCTUnwrap(ledger.inventory.first?.id)
        let showID = try ledger.create(name: "Local sales keep website baseline", startingCents: 30_000)
        _ = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: sourceID, quantity: 2)], saleReceivedCents: 2_000), showID: showID)
        let bought = try ledger.recordTransaction(.init(kind: .purchase,
            incoming: [.init(card: card(), quantity: 2)], incomingValueCents: 1_000), showID: showID)
        let localID = try XCTUnwrap(bought.incoming.first?.inventoryID)
        let soldLocal = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: localID, quantity: 1)], saleReceivedCents: 1_000), showID: showID)
        let local = try item(localID, in: ledger)
        XCTAssertEqual(local.quantity, 1); XCTAssertEqual(local.remainingCostCents, 500)

        let result = try ledger.reconcileInventory(source, sourceLocationID: 9,
            snapshotID: snapshot("unchanged website after local sales"))

        XCTAssertEqual(result.addedQuantity, 2); XCTAssertEqual(result.removedQuantity, 0)
        XCTAssertEqual(result.totalQuantity, 4)
        XCTAssertEqual(try item(localID, in: ledger), local)
        XCTAssertFalse(ledger.inventory.contains { $0.adoptedFromInventoryID != nil })
        XCTAssertEqual(store(disk).book, ledger.book)
        try ledger.undoTransaction(soldLocal.id)
        XCTAssertEqual(try item(localID, in: ledger).quantity, 2)
        XCTAssertEqual(try item(localID, in: ledger).remainingCostCents, 1_000)
        XCTAssertEqual(total(ledger), 5)
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testFailedMergeAdoptionLeavesEveryLocalCostCentAvailableForRetryAfterReopen() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed()], sourceLocationID: 9)
        let showID = try ledger.create(name: "Atomic adoption", startingCents: 30_000)
        let bought = try ledger.recordTransaction(.init(kind: .purchase,
            incoming: [.init(card: card("uploaded"), quantity: 3)], incomingValueCents: 1_000), showID: showID)
        let localID = try XCTUnwrap(bought.incoming.first?.inventoryID)
        let before = ledger.book, bytes = disk.data
        let source = [seed(), seed(2, card: card("uploaded"), quantity: 2)]
        let marker = snapshot("retry atomic adoption")
        disk.fail = true

        XCTAssertThrowsError(try ledger.reconcileInventory(source, sourceLocationID: 9, snapshotID: marker))
        XCTAssertEqual(ledger.book, before); XCTAssertEqual(disk.data, bytes)
        XCTAssertNil(ledger.lastInventorySnapshotID)
        XCTAssertEqual(try item(localID, in: ledger).quantity, 3)
        XCTAssertEqual(try item(localID, in: ledger).remainingCostCents, 1_000)
        let reopened = store(disk)
        XCTAssertEqual(reopened.book, before)
        disk.fail = false

        let result = try reopened.reconcileInventory(source, sourceLocationID: 9, snapshotID: marker)
        XCTAssertEqual(result.totalQuantity, 4); XCTAssertEqual(result.addedQuantity, 0)
        XCTAssertEqual(try item(localID, in: reopened).quantity, 1)
        XCTAssertEqual(try item(localID, in: reopened).remainingCostCents, 333)
        let adopted = try XCTUnwrap(reopened.inventory.first { $0.adoptedFromInventoryID == localID })
        XCTAssertEqual(adopted.quantity, 2); XCTAssertEqual(adopted.remainingCostCents, 667)
        XCTAssertEqual(reopened.transactions, [bought]); XCTAssertEqual(reopened.lastInventorySnapshotID, marker)
        XCTAssertEqual(store(disk).book, reopened.book)
    }

    func testTradeAcquisitionRemainsAvailableForSaleAfterAnEmptyWebsiteRefresh() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 2)], sourceLocationID: 9)
        let sourceID = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.setInventoryCost(itemID: sourceID, totalCostCents: 1_400)
        let showID = try ledger.create(name: "Trade and sell locally", startingCents: 30_000)
        let traded = try ledger.recordTransaction(.init(kind: .trade,
            incoming: [.init(card: card("trade acquisition"), quantity: 3)],
            outgoing: [.init(inventoryID: sourceID, quantity: 1)],
            incomingValueCents: 2_000, outgoingValueCents: 2_000), showID: showID)
        let localID = try XCTUnwrap(traded.incoming.first?.inventoryID)
        let local = try item(localID, in: ledger)
        let cash = try XCTUnwrap(ledger.activeShow).totals()

        let refreshed = try ledger.reconcileInventory([], sourceLocationID: 9,
            snapshotID: snapshot("empty website keeps the received trade cards"))
        XCTAssertEqual(refreshed.removedQuantity, 1)
        XCTAssertEqual(refreshed.totalQuantity, 3)
        XCTAssertEqual(try item(localID, in: ledger), local)
        XCTAssertEqual(try XCTUnwrap(ledger.activeShow).totals(), cash)
        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertEqual(try item(localID, in: reopened), local)

        let sold = try reopened.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: localID, quantity: 1)], saleReceivedCents: 1_000), showID: showID)
        XCTAssertEqual(try item(localID, in: reopened).quantity, 2)
        let consumed = try XCTUnwrap(sold.accounting?.outgoing.first?.totalCostCents)
        XCTAssertEqual(try item(localID, in: reopened).remainingCostCents, try XCTUnwrap(local.remainingCostCents) - consumed)
        XCTAssertEqual(store(disk).book, reopened.book)
        XCTAssertThrowsError(try reopened.undoTransaction(traded.id)) {
            XCTAssertEqual($0 as? ShowTransactionFailure, .inventoryReconciled,
                           "The imported outgoing lot changed, so Undo must not restore source copies")
        }
    }

    func testLegacyReconciliationWithoutPolicyReplaysWithoutRevivingRetiredLocalCards() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 2)], sourceLocationID: 9)
        let showID = try ledger.create(name: "Historical authoritative import", startingCents: 30_000)
        let bought = try ledger.recordTransaction(.init(kind: .purchase,
            incoming: [.init(card: card("historically removed"), quantity: 3)], incomingValueCents: 2_100), showID: showID)
        let localID = try XCTUnwrap(bought.incoming.first?.inventoryID)
        var historical = ledger.book
        let event = ShowInventoryReconciliation(id: UUID(), sourceLocationID: 9,
            snapshotID: snapshot("old all-stock refresh"), recordedAt: disk.now,
            sourceRows: [seed(quantity: 2)], createdInventoryIDs: [])
        let before = historical.inventory
        let plan = try ShowInventoryReconciliationMath.plan(event, inventory: before)
        XCTAssertEqual(plan.summary.removedQuantity, 3, "An event without the new policy uses its original all-stock rules")
        historical.inventory = plan.inventory
        historical.inventoryReconciliations.append(event)
        historical.costMutations.append(try .capturing(kind: .reconciliation, operationID: event.id,
            recordedAt: event.recordedAt, itemIDs: plan.changedIDs, before: before, after: plan.inventory))
        try historical.validate()
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(historical)) as? [String: Any])
        var events = try XCTUnwrap(document["inventoryReconciliations"] as? [[String: Any]])
        for index in events.indices { events[index].removeValue(forKey: "mode") }
        document["inventoryReconciliations"] = events
        disk.data = try JSONSerialization.data(withJSONObject: document)
        let bytes = disk.data, writes = disk.writes

        let reopened = store(disk)
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertEqual(try item(localID, in: reopened).quantity, 0)
        XCTAssertEqual(try item(localID, in: reopened).remainingCostCents, 0)
        XCTAssertEqual(reopened.transactions, [bought])
        XCTAssertEqual(disk.data, bytes); XCTAssertEqual(disk.writes, writes)
        XCTAssertNil(reopened.inventoryReconciliations.first?.mode)
        XCTAssertEqual(reopened.inventoryReconciliations.first?.effectiveMode, .replace)
        XCTAssertThrowsError(try reopened.undoTransaction(bought.id)) {
            XCTAssertEqual($0 as? ShowTransactionFailure, .inventoryReconciled)
        }
        _ = try reopened.reconcileInventory([seed(quantity: 2)], sourceLocationID: 9,
            snapshotID: snapshot("new source-only refresh"))
        XCTAssertEqual(try item(localID, in: reopened).quantity, 0, "The new policy must not guess that an old retired lot can be restored")
        XCTAssertEqual(reopened.inventoryReconciliations.last?.mode, .merge)
        XCTAssertEqual(store(disk).book, reopened.book)
    }

    func testFirstMergeAdoptsLegacyMatchingLocalSurvivorWithoutAdoptingLaterPurchase() throws {
        let disk = Disk()
        let legacy = try legacyReplaceRetainingKnownLocalPurchase(disk)
        let ledger = legacy.ledger
        let later = try ledger.recordTransaction(.init(kind: .purchase,
            incoming: [.init(card: card(), quantity: 1)], incomingValueCents: 600), showID: legacy.showID)
        let laterID = try XCTUnwrap(later.incoming.first?.inventoryID)
        let laterLot = try item(laterID, in: ledger)
        let cash = try XCTUnwrap(ledger.activeShow).totals()

        let result = try ledger.reconcileInventory([seed(quantity: 2)], sourceLocationID: 9,
            snapshotID: snapshot("first merge after historical matching-local replace"))

        XCTAssertEqual(result.totalQuantity, 3)
        XCTAssertEqual(result.addedQuantity, 0); XCTAssertEqual(result.removedQuantity, 0)
        XCTAssertEqual(try item(legacy.localID, in: ledger).quantity, 0)
        XCTAssertEqual(try item(legacy.localID, in: ledger).remainingCostCents, 0)
        let adopted = try XCTUnwrap(ledger.inventory.first { $0.adoptedFromInventoryID == legacy.localID })
        XCTAssertEqual(adopted.quantity, 2); XCTAssertEqual(adopted.remainingCostCents, 1_400)
        XCTAssertEqual(adopted.sourceInventoryID, 1); XCTAssertNil(adopted.acquiredByTransactionID)
        XCTAssertEqual(try item(laterID, in: ledger), laterLot)
        XCTAssertEqual(ledger.transactions, [legacy.purchase, later])
        XCTAssertEqual(try XCTUnwrap(ledger.activeShow).totals(), cash)
        XCTAssertEqual(store(disk).book, ledger.book)

        _ = try ledger.reconcileInventory([seed(quantity: 2)], sourceLocationID: 9,
            snapshotID: snapshot("later unchanged merge after historical overlap consumed"))
        XCTAssertEqual(total(ledger), 3)
        XCTAssertEqual(try item(laterID, in: ledger), laterLot)
        XCTAssertEqual(try item(adopted.id, in: ledger), adopted)
        try ledger.undoTransaction(later.id)
        XCTAssertEqual(total(ledger), 2)
        XCTAssertEqual(try item(adopted.id, in: ledger), adopted)
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testFirstMergeRetiresLegacyLocalOverlapButKeepsPurchasesMadeAfterLegacyReplace() throws {
        for websiteQuantity in [1, 0] {
            let disk = Disk()
            let legacy = try legacyReplaceRetainingKnownLocalPurchase(disk)
            let ledger = legacy.ledger
            let later = try ledger.recordTransaction(.init(kind: .purchase,
                incoming: [.init(card: card(), quantity: 2)], incomingValueCents: 1_000), showID: legacy.showID)
            let laterID = try XCTUnwrap(later.incoming.first?.inventoryID)
            let laterLot = try item(laterID, in: ledger)
            let cash = try XCTUnwrap(ledger.activeShow).totals()
            let source = websiteQuantity == 0 ? [] : [seed(quantity: websiteQuantity)]

            let result = try ledger.reconcileInventory(source, sourceLocationID: 9,
                snapshotID: snapshot("first merge reduces historical overlap to \(websiteQuantity)"))

            XCTAssertEqual(result.totalQuantity, websiteQuantity + 2)
            XCTAssertEqual(result.addedQuantity, 0); XCTAssertEqual(result.removedQuantity, 2 - websiteQuantity)
            XCTAssertEqual(try item(legacy.localID, in: ledger).quantity, 0)
            XCTAssertEqual(try item(legacy.localID, in: ledger).remainingCostCents, 0)
            let adopted = ledger.inventory.filter { $0.adoptedFromInventoryID == legacy.localID }
            XCTAssertEqual(adopted.reduce(0) { $0 + $1.quantity }, websiteQuantity)
            XCTAssertEqual(adopted.compactMap(\.remainingCostCents).reduce(0, +), Int64(websiteQuantity * 700))
            XCTAssertEqual(try item(laterID, in: ledger), laterLot)
            XCTAssertEqual(ledger.transactions, [legacy.purchase, later])
            XCTAssertEqual(try XCTUnwrap(ledger.activeShow).totals(), cash)
            XCTAssertEqual(store(disk).book, ledger.book)
        }
    }

    func testChangingOrRemovingMergeModeCannotReinterpretTheNewJournal() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 1)], sourceLocationID: 9)
        let showID = try ledger.create(name: "Preserved import proof", startingCents: 30_000)
        _ = try ledger.recordTransaction(.init(kind: .purchase,
            incoming: [.init(card: card("protected local"), quantity: 2)], incomingValueCents: 1_000), showID: showID)
        _ = try ledger.reconcileInventory([], sourceLocationID: 9, snapshotID: snapshot("source absent, local kept"))
        let valid = try object(disk)
        for mode in [ShowInventoryImportMode.replace.rawValue, nil] as [String?] {
            var changed = valid
            var events = try XCTUnwrap(changed["inventoryReconciliations"] as? [[String: Any]])
            if let mode { events[0]["mode"] = mode }
            else { events[0].removeValue(forKey: "mode") }
            changed["inventoryReconciliations"] = events
            try assertRejected(changed)
        }
    }

    func testReductionPrefersUnknownCostBeforeKnownAndNewerBeforeOlderLots() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 2)], sourceLocationID: 9)
        let knownID = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.setInventoryCost(itemID: knownID, totalCostCents: 1_400)
        _ = try ledger.reconcileInventory([seed(quantity: 4)], sourceLocationID: 9,
            snapshotID: snapshot("add unknown older"))
        let older = try XCTUnwrap(ledger.inventory.first { $0.id != knownID })
        disk.now.addTimeInterval(10)
        _ = try ledger.reconcileInventory([seed(quantity: 6)], sourceLocationID: 9,
            snapshotID: snapshot("add unknown newer"))
        let newer = try XCTUnwrap(ledger.inventory.first { $0.id != knownID && $0.id != older.id })

        _ = try ledger.reconcileInventory([seed(quantity: 3)], sourceLocationID: 9,
            snapshotID: snapshot("remove unknown first"))

        XCTAssertEqual(try item(knownID, in: ledger).quantity, 2)
        XCTAssertEqual(try item(knownID, in: ledger).remainingCostCents, 1_400)
        XCTAssertEqual(try item(newer.id, in: ledger).quantity, 0)
        XCTAssertEqual(try item(older.id, in: ledger).quantity, 1)
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testSameSnapshotAfterLocalSaleAndCostEditDoesNotRestockOrRewriteMarker() throws {
        let disk = Disk(), ledger = store(disk)
        let source = [seed(quantity: 3)], marker = snapshot("one durable source snapshot")
        _ = try ledger.reconcileInventory(source, sourceLocationID: 9, snapshotID: marker)
        let stockID = try XCTUnwrap(ledger.inventory.first?.id)
        let showID = try ledger.create(name: "Snapshot show", startingCents: 30_000)
        _ = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: stockID, quantity: 1)], saleReceivedCents: 1_000), showID: showID)
        try ledger.setInventoryCost(itemID: stockID, totalCostCents: 1_400)
        let book = ledger.book, writes = disk.writes, bytes = disk.data

        let result = try ledger.reconcileInventory(source, sourceLocationID: 9, snapshotID: marker)

        XCTAssertTrue(result.unchangedSnapshot)
        XCTAssertEqual(ledger.book, book)
        XCTAssertEqual(total(ledger), 2)
        XCTAssertEqual(disk.writes, writes)
        XCTAssertEqual(disk.data, bytes)
        XCTAssertEqual(ledger.lastInventorySnapshotID, marker)
        let restarted = store(disk)
        let relaunchedWrites = disk.writes
        XCTAssertTrue(try restarted.reconcileInventory(source, sourceLocationID: 9,
            snapshotID: marker).unchangedSnapshot)
        XCTAssertEqual(restarted.book, book)
        XCTAssertEqual(disk.writes, relaunchedWrites)
    }

    func testOldCommittedSnapshotCannotReplayAfterAnotherFreshImport() throws {
        let disk = Disk(), ledger = store(disk)
        let old = snapshot("old"), fresh = snapshot("fresh")
        _ = try ledger.reconcileInventory([seed(quantity: 3)], sourceLocationID: 9, snapshotID: old)
        _ = try ledger.reconcileInventory([seed(quantity: 1)], sourceLocationID: 9, snapshotID: fresh)
        let book = ledger.book, writes = disk.writes

        XCTAssertTrue(try ledger.reconcileInventory([seed(quantity: 3)], sourceLocationID: 9,
            snapshotID: old).unchangedSnapshot)
        XCTAssertEqual(ledger.book, book)
        XCTAssertEqual(total(ledger), 1)
        XCTAssertEqual(ledger.lastInventorySnapshotID, fresh)
        XCTAssertEqual(disk.writes, writes)
    }

    func testCommittedSnapshotCannotBeReusedForDifferentDesiredStock() throws {
        let disk = Disk(), ledger = store(disk)
        let marker = snapshot("immutable snapshot identity")
        _ = try ledger.reconcileInventory([seed(quantity: 2)], sourceLocationID: 9, snapshotID: marker)
        let book = ledger.book, bytes = disk.data, writes = disk.writes

        XCTAssertThrowsError(try ledger.reconcileInventory([seed(quantity: 8)], sourceLocationID: 9,
            snapshotID: marker))

        XCTAssertEqual(ledger.book, book)
        XCTAssertEqual(disk.data, bytes)
        XCTAssertEqual(disk.writes, writes)
        XCTAssertEqual(total(ledger), 2)
    }

    func testCommittedSnapshotCannotBeReusedWithADifferentImportMode() throws {
        for mode in ShowInventoryImportMode.allCases {
            let disk = Disk(), ledger = store(disk)
            let source = [seed(quantity: 2)], marker = snapshot("one durable import mode")
            _ = try ledger.reconcileInventory(source, sourceLocationID: 9, snapshotID: marker, mode: mode)
            let book = ledger.book, bytes = disk.data, writes = disk.writes
            let changedMode: ShowInventoryImportMode = mode == .merge ? .replace : .merge

            XCTAssertThrowsError(try ledger.reconcileInventory(source, sourceLocationID: 9,
                snapshotID: marker, mode: changedMode))

            XCTAssertEqual(ledger.book, book); XCTAssertEqual(disk.data, bytes); XCTAssertEqual(disk.writes, writes)
            XCTAssertEqual(store(disk).book, book)
        }
    }

    func testFreshSnapshotCanApplyTheSameQuantitiesAfterALocalSale() throws {
        let disk = Disk(), ledger = store(disk)
        let source = [seed(quantity: 3)]
        _ = try ledger.reconcileInventory(source, sourceLocationID: 9, snapshotID: snapshot("first fetch"))
        let stockID = try XCTUnwrap(ledger.inventory.first?.id)
        let showID = try ledger.create(name: "Fresh refresh show", startingCents: 30_000)
        _ = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: stockID, quantity: 1)], saleReceivedCents: 1_000), showID: showID)

        let result = try ledger.reconcileInventory(source, sourceLocationID: 9,
            snapshotID: snapshot("later explicit fetch"))

        XCTAssertFalse(result.unchangedSnapshot)
        XCTAssertEqual(result.addedQuantity, 1)
        XCTAssertEqual(total(ledger), 3)
        XCTAssertEqual(try item(stockID, in: ledger).quantity, 2)
        XCTAssertEqual(ledger.inventory.filter { $0.quantity > 0 }.count, 2)
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testEmptyFreshInventoryRetiresAllLotsWithoutDeletingTheirHistory() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 3), seed(2, card: card("other"), quantity: 2)], sourceLocationID: 9)
        let originalIDs = ledger.inventory.map(\.id)
        try ledger.setInventoryCost(itemID: originalIDs[0], totalCostCents: 1_000)

        let result = try ledger.reconcileInventory([], sourceLocationID: 9, snapshotID: snapshot("empty website"))

        XCTAssertEqual(result.removedQuantity, 5)
        XCTAssertEqual(result.totalQuantity, 0)
        XCTAssertEqual(ledger.inventory.map(\.id), originalIDs)
        XCTAssertTrue(ledger.inventory.allSatisfy { $0.quantity == 0 })
        XCTAssertEqual(try item(originalIDs[0], in: ledger).remainingCostCents, 0)
        XCTAssertNil(try item(originalIDs[1], in: ledger).remainingCostCents)
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testAllFreshRowsAndSnapshotAreValidatedBeforeAnyMutation() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 3)], sourceLocationID: 9)
        let book = ledger.book, bytes = disk.data, writes = disk.writes
        var invalidCard = card("invalid"); invalidCard.name = ""
        let invalidInputs = [[seed(2, quantity: 1), seed(3, quantity: -1)],
            [seed(2, quantity: 1), seed(3, card: invalidCard)],
            [seed(2), seed(2)], [seed(0)], [seed(quantity: ShowBudgetBook.maximumQuantity + 1)]]
        for (index, rows) in invalidInputs.enumerated() {
            XCTAssertThrowsError(try ledger.reconcileInventory(rows, sourceLocationID: 9,
                snapshotID: snapshot("invalid \(index)")))
            XCTAssertEqual(ledger.book, book)
            XCTAssertEqual(disk.data, bytes)
            XCTAssertEqual(disk.writes, writes)
        }
        XCTAssertThrowsError(try ledger.reconcileInventory([seed()], sourceLocationID: 9,
            snapshotID: Data(repeating: 1, count: 4_097)))
        XCTAssertThrowsError(try ledger.reconcileInventory([seed()], sourceLocationID: 10,
            snapshotID: snapshot("another location"))) {
            XCTAssertEqual($0 as? ShowTransactionFailure, .inventoryLocationConflict)
        }
        XCTAssertEqual(ledger.book, book)
        XCTAssertEqual(disk.data, bytes)
        XCTAssertEqual(disk.writes, writes)
    }

    func testAtomicWriteFailureKeepsStockCostsJournalAndMarkerRetryableAcrossRelaunch() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 3)], sourceLocationID: 9)
        let stockID = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.setInventoryCost(itemID: stockID, totalCostCents: 1_000)
        let showID = try ledger.create(name: "Failure keeps local stock", startingCents: 30_000)
        let bought = try ledger.recordTransaction(.init(kind: .purchase,
            incoming: [.init(card: card("retry local acquisition"), quantity: 3)], incomingValueCents: 2_100), showID: showID)
        let localID = try XCTUnwrap(bought.incoming.first?.inventoryID)
        let local = try item(localID, in: ledger)
        let book = ledger.book, bytes = disk.data, marker = snapshot("retry failed fresh import")
        let source = [seed(10, quantity: 1), seed(11, card: card("new"), quantity: 2)]
        disk.fail = true

        XCTAssertThrowsError(try ledger.reconcileInventory(source, sourceLocationID: 9, snapshotID: marker)) {
            XCTAssertEqual($0 as? ShowBudgetStoreFailure, .saveFailed)
        }
        XCTAssertEqual(ledger.book, book)
        XCTAssertEqual(disk.data, bytes)
        XCTAssertNil(ledger.lastInventorySnapshotID)
        XCTAssertTrue(ledger.inventoryReconciliations.isEmpty)
        XCTAssertEqual(try item(localID, in: ledger), local)
        let restarted = store(disk)
        XCTAssertEqual(restarted.book, book)

        disk.fail = false
        let result = try restarted.reconcileInventory(source, sourceLocationID: 9, snapshotID: marker)
        XCTAssertEqual(result.removedQuantity, 2)
        XCTAssertEqual(result.addedQuantity, 2)
        XCTAssertEqual(restarted.lastInventorySnapshotID, marker)
        XCTAssertEqual(restarted.inventoryReconciliations.count, 1)
        XCTAssertEqual(try item(stockID, in: restarted).remainingCostCents, 333)
        XCTAssertEqual(try item(localID, in: restarted), local)
        XCTAssertEqual(result.totalQuantity, 6)
        let committed = restarted.book, writes = disk.writes
        XCTAssertTrue(try restarted.reconcileInventory(source, sourceLocationID: 9,
            snapshotID: marker).unchangedSnapshot)
        XCTAssertEqual(restarted.book, committed)
        XCTAssertEqual(disk.writes, writes)
        XCTAssertEqual(store(disk).book, committed)
    }

    func testVersionFourMigratesWithoutPretendingExistingSourceWasReconciled() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 3)], sourceLocationID: 9)
        let stockID = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.setInventoryCost(itemID: stockID, totalCostCents: 1_000)
        let showID = try ledger.create(name: "Before upgrade", startingCents: 30_000)
        let sold = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: stockID, quantity: 1)], saleReceivedCents: 1_000), showID: showID)
        var legacy = try object(disk)
        legacy["version"] = 4
        legacy.removeValue(forKey: "inventoryReconciliations")
        legacy.removeValue(forKey: "lastInventorySnapshotID")
        disk.data = try JSONSerialization.data(withJSONObject: legacy)
        let bytes = disk.data, writes = disk.writes

        let migrated = store(disk)

        XCTAssertTrue(migrated.isLoaded)
        XCTAssertEqual(migrated.book.version, 6)
        XCTAssertNil(migrated.lastInventorySnapshotID)
        XCTAssertTrue(migrated.inventoryReconciliations.isEmpty)
        XCTAssertEqual(total(migrated), 2)
        XCTAssertEqual(try item(stockID, in: migrated).remainingCostCents, 666)
        XCTAssertEqual(migrated.transactions, [sold])
        XCTAssertEqual(disk.data, bytes)
        XCTAssertEqual(disk.writes, writes)
        _ = try migrated.reconcileInventory([seed(quantity: 1)], sourceLocationID: 9,
            snapshotID: snapshot("first explicit refresh after upgrade"))
        XCTAssertEqual(total(migrated), 1)
        XCTAssertEqual(try item(stockID, in: migrated).remainingCostCents, 333)
        XCTAssertEqual(store(disk).book, migrated.book)
    }

    func testTamperedDesiredQuantityCostDeltaOriginAndMissingAuditAreRejected() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 3)], sourceLocationID: 9)
        let stockID = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.setInventoryCost(itemID: stockID, totalCostCents: 1_000)
        _ = try ledger.reconcileInventory([seed(quantity: 1), seed(2, card: card("new"), quantity: 2)],
            sourceLocationID: 9, snapshotID: snapshot("audited"))
        let valid = try object(disk)

        var changed = valid
        var events = try XCTUnwrap(changed["inventoryReconciliations"] as? [[String: Any]])
        var rows = try XCTUnwrap(events[0]["sourceRows"] as? [[String: Any]])
        rows[0]["quantity"] = 2
        events[0]["sourceRows"] = rows
        changed["inventoryReconciliations"] = events
        try assertRejected(changed)

        changed = valid
        var mutations = try XCTUnwrap(changed["costMutations"] as? [[String: Any]])
        let reconciliationIndex = try XCTUnwrap(mutations.firstIndex { ($0["kind"] as? String) == "reconciliation" })
        var changes = try XCTUnwrap(mutations[reconciliationIndex]["changes"] as? [[String: Any]])
        let knownIndex = try XCTUnwrap(changes.firstIndex {
            (($0["after"] as? [String: Any])?["id"] as? String) == stockID.uuidString
        })
        var after = try XCTUnwrap(changes[knownIndex]["after"] as? [String: Any])
        after["remainingCostCents"] = 334
        changes[knownIndex]["after"] = after
        mutations[reconciliationIndex]["changes"] = changes
        changed["costMutations"] = mutations
        try assertRejected(changed)

        changed = valid
        var inventory = try XCTUnwrap(changed["inventory"] as? [[String: Any]])
        let addedIndex = try XCTUnwrap(inventory.firstIndex { $0["acquiredByReconciliationID"] != nil })
        inventory[addedIndex]["acquiredByReconciliationID"] = UUID().uuidString
        changed["inventory"] = inventory
        try assertRejected(changed)

        changed = valid
        changed.removeValue(forKey: "inventoryReconciliations")
        try assertRejected(changed)
    }

    func testDowngradingVersionCannotHideAReconciliationJournalAsLegacyStock() throws {
        let disk = Disk(), ledger = store(disk)
        _ = try ledger.reconcileInventory([seed(quantity: 2)], sourceLocationID: 9,
            snapshotID: snapshot("cannot downgrade imported audit"))
        let valid = try object(disk)
        for version in [3, 4] {
            var changed = valid
            changed["version"] = version
            changed.removeValue(forKey: "inventoryReconciliations")
            var inventory = try XCTUnwrap(changed["inventory"] as? [[String: Any]])
            for index in inventory.indices { inventory[index].removeValue(forKey: "acquiredByReconciliationID") }
            changed["inventory"] = inventory
            if version == 3 {
                for key in ["costLedgerBaseline", "legacyTransactionIDs", "legacyReversedTransactionIDs"] {
                    changed.removeValue(forKey: key)
                }
            }

            try assertRejected(changed)
        }
    }

    func testImportedCopiesWithSameIdentityAsPurchaseDoNotPreventLocalPurchaseUndo() throws {
        let disk = Disk(), ledger = store(disk)
        let source = [seed(), seed(2, card: card("purchase"), quantity: 2)]
        try ledger.seedInventory(source, sourceLocationID: 9)
        let showID = try ledger.create(name: "Undo show", startingCents: 30_000)
        let sourceID = try XCTUnwrap(ledger.inventory.first { $0.sourceInventoryID == 2 }?.id)
        let sold = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: sourceID, quantity: 1)], saleReceivedCents: 1_000), showID: showID)
        let cashBeforePurchase = try XCTUnwrap(ledger.activeShow).totals().availableCents
        let bought = try ledger.recordTransaction(.init(kind: .purchase,
            incoming: [.init(card: card("purchase"), quantity: 2)], incomingValueCents: 1_400), showID: showID)
        let purchasedID = try XCTUnwrap(bought.incoming.first?.inventoryID)
        let purchased = try item(purchasedID, in: ledger)
        let result = try ledger.reconcileInventory(source, sourceLocationID: 9,
            snapshotID: snapshot("website count unchanged after source sale and local purchase"))
        XCTAssertEqual(result.addedQuantity, 1)
        XCTAssertEqual(result.removedQuantity, 0)
        XCTAssertEqual(result.totalQuantity, 5)
        XCTAssertEqual(ledger.book.costMutations.last?.changes.count, 1)
        XCTAssertEqual(try item(purchasedID, in: ledger), purchased,
                       "Only growth from the previous website count may adopt a local purchase")
        let imported = try XCTUnwrap(ledger.inventory.first { $0.acquiredByReconciliationID != nil })
        XCTAssertEqual(imported.quantity, 1)
        XCTAssertNil(imported.adoptedFromInventoryID)
        XCTAssertNil(imported.remainingCostCents)

        try ledger.undoTransaction(bought.id)

        XCTAssertEqual(try item(purchasedID, in: ledger).quantity, 0)
        XCTAssertEqual(try item(purchasedID, in: ledger).remainingCostCents, 0)
        XCTAssertEqual(total(ledger), 3, "The independently imported copies remain after Undo removes the local purchase")
        XCTAssertEqual(try XCTUnwrap(ledger.activeShow).totals().availableCents, cashBeforePurchase)
        XCTAssertThrowsError(try ledger.undoTransaction(sold.id)) {
            XCTAssertEqual($0 as? ShowTransactionFailure, .inventoryReconciled)
        }
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testReconciledOutgoingLotBlocksUndoRatherThanAddingCopiesBeyondItsAudit() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 3)], sourceLocationID: 9)
        let stockID = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.setInventoryCost(itemID: stockID, totalCostCents: 1_000)
        let showID = try ledger.create(name: "Outgoing Undo show", startingCents: 30_000)
        let sold = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: stockID, quantity: 1)], saleReceivedCents: 1_000), showID: showID)
        _ = try ledger.reconcileInventory([seed(quantity: 1)], sourceLocationID: 9,
            snapshotID: snapshot("outgoing lot reduced"))
        let book = ledger.book, bytes = disk.data, writes = disk.writes

        XCTAssertThrowsError(try ledger.undoTransaction(sold.id)) {
            XCTAssertEqual($0 as? ShowTransactionFailure, .inventoryReconciled)
        }

        XCTAssertEqual(ledger.book, book)
        XCTAssertEqual(disk.data, bytes)
        XCTAssertEqual(disk.writes, writes)
        XCTAssertEqual(store(disk).book, book)
    }

    func testNewImportedLotInSameIdentityGroupBlocksEarlierSaleUndoWithoutChangingCash() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 2)], sourceLocationID: 9)
        let stockID = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.setInventoryCost(itemID: stockID, totalCostCents: 1_400)
        let showID = try ledger.create(name: "Same identity Undo show", startingCents: 30_000)
        let sold = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: stockID, quantity: 1)], saleReceivedCents: 1_000), showID: showID)
        let oldRemaining = try item(stockID, in: ledger)
        _ = try ledger.reconcileInventory([seed(quantity: 2)], sourceLocationID: 9,
            snapshotID: snapshot("website adds a separate copy"))
        XCTAssertEqual(try item(stockID, in: ledger), oldRemaining)
        XCTAssertEqual(ledger.inventory.filter { $0.id != stockID }.map(\.quantity), [1])
        let book = ledger.book, bytes = disk.data, writes = disk.writes
        let cash = try XCTUnwrap(ledger.activeShow).totals()

        XCTAssertThrowsError(try ledger.undoTransaction(sold.id)) {
            XCTAssertEqual($0 as? ShowTransactionFailure, .inventoryReconciled)
        }

        XCTAssertEqual(ledger.book, book)
        XCTAssertEqual(disk.data, bytes)
        XCTAssertEqual(disk.writes, writes)
        XCTAssertEqual(total(ledger), 2)
        XCTAssertEqual(try XCTUnwrap(ledger.activeShow).totals(), cash)
        XCTAssertEqual(ledger.transactions, [sold])
        XCTAssertEqual(store(disk).book, book)
    }

    func testImportChangingDifferentIdentityDoesNotBlockUnaffectedReceiptUndo() throws {
        let disk = Disk(), ledger = store(disk)
        try ledger.seedInventory([seed(quantity: 2), seed(2, card: card("other"), quantity: 2)], sourceLocationID: 9)
        let stockID = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.setInventoryCost(itemID: stockID, totalCostCents: 1_400)
        let showID = try ledger.create(name: "Unaffected Undo show", startingCents: 30_000)
        let sold = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: stockID, quantity: 1)], saleReceivedCents: 1_000), showID: showID)
        _ = try ledger.reconcileInventory([seed(quantity: 1), seed(2, card: card("other"), quantity: 1)],
            sourceLocationID: 9, snapshotID: snapshot("only the other identity changes"))

        try ledger.undoTransaction(sold.id)

        XCTAssertEqual(try item(stockID, in: ledger).quantity, 2)
        XCTAssertEqual(try item(stockID, in: ledger).remainingCostCents, 1_400)
        XCTAssertEqual(ledger.inventory.first { $0.card.identity.productID == "other" }?.quantity, 1)
        XCTAssertEqual(try XCTUnwrap(ledger.activeShow).totals().availableCents, 30_000)
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testReconciliationJournalCanRetireMoreThanTwentyThousandPermanentLots() throws {
        // Build the checked book directly: this exercises the stock journal's
        // larger reconciliation bound independently of the JSON file size cap.
        let groupCount = 7_000
        let cards = (1...groupCount).map { card("capacity-\($0)", sku: String($0)) }
        var book = ShowBudgetBook(inventorySourceLocationID: 9)
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        for quantity in 1...3 {
            let rows = cards.enumerated().map { seed($0.offset + 1, card: $0.element, quantity: quantity) }
            let event = ShowInventoryReconciliation(id: UUID(), sourceLocationID: 9,
                snapshotID: snapshot("capacity step \(quantity)"), recordedAt: timestamp,
                sourceRows: rows, createdInventoryIDs: (0..<groupCount).map { _ in UUID() })
            let before = book.inventory
            let plan = try ShowInventoryReconciliationMath.plan(event, inventory: before)
            book.inventory = plan.inventory
            book.inventoryReconciliations.append(event)
            book.costMutations.append(try .capturing(kind: .reconciliation, operationID: event.id,
                recordedAt: timestamp, itemIDs: plan.changedIDs, before: before, after: plan.inventory))
        }
        XCTAssertEqual(book.inventory.count, 21_000)
        let event = ShowInventoryReconciliation(id: UUID(), sourceLocationID: 9,
            snapshotID: snapshot("retire all capacity stock"), recordedAt: timestamp,
            sourceRows: [], createdInventoryIDs: [])
        let before = book.inventory
        let plan = try ShowInventoryReconciliationMath.plan(event, inventory: before)
        book.inventory = plan.inventory
        book.inventoryReconciliations.append(event)
        book.costMutations.append(try .capturing(kind: .reconciliation, operationID: event.id,
            recordedAt: timestamp, itemIDs: plan.changedIDs, before: before, after: plan.inventory))

        XCTAssertEqual(book.costMutations.last?.changes.count, 21_000)
        XCTAssertEqual(plan.summary.removedQuantity, 21_000)
        XCTAssertTrue(book.inventory.allSatisfy { $0.quantity == 0 })
        try book.validate()
    }

    func testUnknownImportedBasisStaysUnknownWhenSoldAndKnownZeroIsPreserved() throws {
        let disk = Disk(), ledger = store(disk)
        _ = try ledger.reconcileInventory([seed(quantity: 2)], sourceLocationID: 9,
            snapshotID: snapshot("unknown imported acquisition"))
        let stockID = try XCTUnwrap(ledger.inventory.first?.id)
        let showID = try ledger.create(name: "Imported cost show", startingCents: 30_000)
        let sold = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: stockID, quantity: 1)], saleReceivedCents: 1_000), showID: showID)
        XCTAssertNil(sold.totalCostCents)
        XCTAssertNil(sold.profitCents)
        XCTAssertNil(try item(stockID, in: ledger).remainingCostCents)
        try ledger.setInventoryCost(itemID: stockID, totalCostCents: 0)

        _ = try ledger.reconcileInventory([seed(quantity: 3)], sourceLocationID: 9,
            snapshotID: snapshot("zero and new unknown"))

        XCTAssertEqual(try item(stockID, in: ledger).quantity, 1)
        XCTAssertEqual(try item(stockID, in: ledger).remainingCostCents, 0)
        XCTAssertEqual(ledger.inventory.filter { $0.id != stockID }.map(\.quantity), [2])
        XCTAssertTrue(ledger.inventory.filter { $0.id != stockID }.allSatisfy { $0.remainingCostCents == nil })
        XCTAssertEqual(ledger.transactions, [sold])
        XCTAssertEqual(store(disk).book, ledger.book)
    }

    func testPendingPreviewShowsOnlyNewRowsWithinTheSameSourceAndKeepsTheDraftResumable() throws {
        let disk = Disk(), ledger = store(disk)
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let initial = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, mode: .add)
        try SessionService.commitDraft(initial.batch, card: card("original"), context: initial.container.mainContext)
        try initial.finish(in: ledger)
        let source = try XCTUnwrap(ledger.scanSources.first)
        let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger,
            checkPriceTags: true, mode: .add, continuing: source)
        let added = card("new")
        try SessionService.commitDraft(draft.batch, card: added, context: draft.container.mainContext)
        let row = try XCTUnwrap(draft.batch.list.orderedCards.first)
        let rowID = row.id
        try draft.recordTagReading(.detected(.individual(200)), for: rowID)
        XCTAssertThrowsError(try ShowInventoryScanDraft.savedPreview(store: ledger)) {
            XCTAssertEqual($0 as? ShowInventoryRescanFailure, .draftInUse)
        }
        try draft.pause()

        let manifest = ledger.rescanDraftDirectory.appendingPathComponent("draft.json")
        let savedDocument = try Data(contentsOf: manifest)
        let stock = ledger.book
        let shortcut = try XCTUnwrap(ShowInventoryScanDraft.homeResumes(store: ledger, locations: [.topLoaders]).first)
        XCTAssertEqual(shortcut.id, draft.id)
        XCTAssertEqual(shortcut.quantity, 1)
        // A missing or unreadable display cache cannot hide an older continuation.
        let homeIndex = ledger.rescanDraftDirectory.appendingPathComponent("home.json")
        try Data("invalid".utf8).write(to: homeIndex, options: .atomic)
        let legacy = try XCTUnwrap(ShowInventoryScanDraft.homeResumes(store: ledger, locations: [.topLoaders]).first)
        XCTAssertEqual(legacy.id, draft.id)
        XCTAssertNil(legacy.quantity)
        XCTAssertNil(legacy.game)
        let preview = try XCTUnwrap(ShowInventoryScanDraft.savedPreview(store: ledger))
        XCTAssertEqual(preview.draftID, draft.id)
        XCTAssertEqual(preview.sourceID, source.id)
        XCTAssertEqual(preview.name, source.name)
        XCTAssertTrue(preview.isContinuation)
        XCTAssertEqual(preview.newQuantity, 1)
        XCTAssertEqual(preview.totalQuantity, 2)
        XCTAssertEqual(preview.rows, [ShowIncomingCard(id: rowID, card: added, quantity: 1)])
        XCTAssertEqual(preview.printedTags, [rowID: .individual(200)])
        XCTAssertEqual(try Data(contentsOf: manifest), savedDocument)
        XCTAssertEqual(ledger.book, stock)
        let reopened = try XCTUnwrap(ShowInventoryScanDraft.restore(store: ledger))
        XCTAssertEqual(reopened.id, preview.draftID)
        XCTAssertEqual(try reopened.rows(), preview.rows)
    }
}

@MainActor private final class ResumedShowScannerProvider: ScannerProvider {
    let label = "Show scanner fixture"
    private var channel = AsyncStream<ScanResult>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var results: AsyncStream<ScanResult> { channel.stream }

    func start(game: String) {
        channel.continuation.finish()
        channel = AsyncStream<ScanResult>.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func send(_ scan: ScanResult) { channel.continuation.yield(scan) }
    func stop() { channel.continuation.finish() }
    func clearCache() async throws {}
}
