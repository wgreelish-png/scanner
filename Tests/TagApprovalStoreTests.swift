import XCTest
@testable import CardShowScanner

@MainActor final class TagApprovalStoreTests: XCTestCase {
    private func location() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("TagApprovalStoreTests-" + UUID().uuidString, isDirectory: true)
            .appendingPathComponent("tag-approvals.json")
    }

    private func store(_ storage: TagApprovalTestStorage, clock: TagApprovalTestClock? = nil) -> TagApprovalStore {
        let clock = clock ?? TagApprovalTestClock()
        return TagApprovalStore(url: location(), read: { _ in try storage.read() },
                                write: { data, _ in try storage.write(data) }, now: { clock.date })
    }

    private func request(_ id: UUID, cents: Int64 = 1_000, market: Decimal? = 10,
                         manual: Bool = false) -> TagApprovalRequest {
        TagApprovalRequest(id: id, approvedTag: .individual(cents), currentMarket: market,
                           isManualOverride: manual)
    }

    private func item(id: UUID = UUID(), quantity: Int = 3, cost: Int64? = 1_000) -> ShowInventoryItem {
        let card = CardCandidate(identity: .init(game: "Pokémon", productID: "p:42", printing: "Normal"),
            name: "Approval fixture", set: "Set", number: "42", marketPrice: 10,
            confidence: 100, printings: ["Normal"])
        return ShowInventoryItem(id: id, card: card, quantity: quantity, remainingCostCents: cost)
    }

    private func labels(for id: UUID, cents: Int64 = 1_000, copies: Int = 2,
                        pricingRevisionID: UUID? = nil, rescanID: UUID? = nil,
                        scanOperationID: UUID? = nil, scanStockQuantity: Int? = nil,
                        ordinaryPrint: OrdinaryLabelPrintBasis? = nil) throws -> [LabelQueueEntry] {
        var draft = InventoryLabelDraft(item: item(id: id))
        draft.askingPriceText = InventoryLabelDraft.inputText(cents)
        draft.copies = copies
        let raster = LabelRaster(width: draft.paperSize.headDots, height: draft.paperSize.feedDots,
                                 data: Data(repeating: 0x80, count: 12 * draft.paperSize.feedDots))
        return try (1...copies).map {
            try LabelQueueEntry(draft: draft, raster: raster, copyNumber: $0,
                                pricingRevisionID: pricingRevisionID, inventoryRescanID: rescanID,
                                isRescanReplacement: rescanID == nil ? nil : true, showScanOperationID: scanOperationID,
                                showScanStockQuantity: scanStockQuantity, ordinaryPrint: ordinaryPrint)
        }
    }

    func testConditionMatchedRecountRetainsConfirmedLabelsCostAndPriceWithoutRetainingOldQueue() throws {
        let clock = TagApprovalTestClock(), approvals = store(TagApprovalTestStorage(), clock: clock)
        var bytes: Data?
        let stock = ShowBudgetStore(read: { _ in bytes }, write: { data, _ in bytes = data }, now: { clock.date })
        var played = item().card
        played.identity.condition = "Lightly Played"
        played.identity.skuID = "521"
        try stock.addOwnedInventory(listID: UUID(), listName: "Show", rows: [.init(card: played, quantity: 2)], location: .binder)
        let lot = try XCTUnwrap(stock.inventory.first)
        try stock.setInventoryCost(itemID: lot.id, totalCostCents: 750)
        try approvals.approve([request(lot.id, manual: true)])
        let revision = try XCTUnwrap(approvals.record(for: lot.id)?.priceRevisionID)
        let basis = try XCTUnwrap(approvals.ordinaryPrintBases(in: stock, scopeID: nil,
            scopedQuantities: [lot.id: 2], mode: .all, location: .binder)[lot.id])
        var draft = InventoryLabelDraft(item: lot)
        draft.askingPriceText = "10"
        draft.copies = 2
        let raster = try InventoryLabelRenderer.renderRaster(draft)
        var entries = try (1...2).map {
            try LabelQueueEntry(draft: draft, raster: raster, copyNumber: $0,
                pricingRevisionID: revision, ordinaryPrint: basis)
        }
        for index in entries.indices { entries[index].state = .completed }
        try approvals.observeCompletedQueue(entries, stock: stock)
        let confirmed = try XCTUnwrap(approvals.record(for: lot.id))
        XCTAssertEqual(confirmed.lastPrintedTag, .individual(1_000))

        clock.date.addTimeInterval(10)
        var incoming = played
        incoming.marketPrice = 12
        let rows = [ShowIncomingCard(card: incoming, quantity: 2), ShowIncomingCard(card: item().card)]
        try stock.replaceWithOwnedCount(rows, expectedInventory: stock.inventory, expectedRescanID: nil, location: .binder)
        stock.reload()
        approvals.reload()
        let inventory = stock.inventory(in: .binder)
        let retained = try XCTUnwrap(inventory.first { $0.id == lot.id })
        let added = try XCTUnwrap(inventory.first { $0.id != lot.id })
        XCTAssertEqual(retained.card.identity.condition, "Lightly Played")
        XCTAssertEqual(retained.remainingCostCents, 750)
        XCTAssertEqual(approvals.record(for: retained.id), confirmed)
        XCTAssertEqual(added.card.identity.condition, "Near Mint")
        XCTAssertNil(added.remainingCostCents)
        XCTAssertNil(approvals.record(for: added.id))
        XCTAssertTrue(entries[0].isStaleInventoryLabel(currentRescanID: stock.lastInventoryRescanID(in: .binder)))
        XCTAssertNotEqual(stock.labelStockVersion(for: lot.id, location: .binder).index, basis.stockVersion)
        for mode in [InventoryLabelBatchMode.unprinted, .priceChanged] {
            let requirements = InventoryLabelBatch.requirements(mode: mode, inventory: inventory, inventoryStore: stock,
                sourceID: nil, inventoryLocation: .binder, approvals: approvals, queueEntries: [])
            let copies = InventoryLabelBatch.selectedCopies(mode: mode, inventory: inventory, store: approvals,
                scannedLabels: requirements.scannedLabels, unprintedCopies: requirements.unprintedCopies,
                changedCopies: requirements.changedCopies)
            XCTAssertEqual(copies, [added.id: 1])
        }

        clock.date.addTimeInterval(1)
        try approvals.approve([request(lot.id, cents: 1_200)])
        let lastPrinted = InventoryLabelBatch.lastPrintedTexts(in: stock, location: .binder, sourceID: nil,
            items: inventory, approvals: approvals, queueEntries: [])
        XCTAssertEqual(lastPrinted, [lot.id: "$10"], "A new asking price does not change the sticker in hand")
        XCTAssertEqual(approvals.ordinaryLabelCoverage(in: stock, scopeID: nil, scopedQuantities: [lot.id: 2],
            location: .binder)[lot.id], .init(printed: 2, currentPrice: 0))

        clock.date.addTimeInterval(10)
        try stock.replaceWithOwnedCount(rows, expectedInventory: stock.inventory,
            expectedRescanID: stock.lastInventoryRescanID(in: .binder),
            tagCheck: .init(readings: [:], approvedTags: [:]), location: .binder)
        let missing = InventoryLabelBatch.requirements(mode: .unprinted, inventory: stock.inventory(in: .binder),
            inventoryStore: stock, sourceID: nil, inventoryLocation: .binder, approvals: approvals, queueEntries: entries)
        XCTAssertEqual(missing.unprintedCopies[lot.id], 2, "A new check without readable tags must take priority")
    }

    func testUncheckedRecountRetainsExplicitStickerButCannotConfirmLateQueueOutput() throws {
        let clock = TagApprovalTestClock(), approvals = store(TagApprovalTestStorage(), clock: clock)
        var bytes: Data?
        let stock = ShowBudgetStore(read: { _ in bytes }, write: { data, _ in bytes = data }, now: { clock.date })
        let card = item().card
        try stock.addOwnedInventory(listID: UUID(), listName: "Local", rows: [.init(card: card)])
        let id = try XCTUnwrap(stock.inventory.first?.id)
        try approvals.approve([request(id)])
        let basis = try XCTUnwrap(approvals.ordinaryPrintBases(in: stock, scopeID: nil,
            scopedQuantities: [id: 1], mode: .all)[id])
        let revision = try XCTUnwrap(approvals.record(for: id)?.priceRevisionID)
        var late = try XCTUnwrap(labels(for: id, copies: 1, pricingRevisionID: revision, ordinaryPrint: basis).first)
        clock.date.addTimeInterval(10)
        try stock.replaceWithOwnedCount([.init(card: card)], expectedInventory: stock.inventory, expectedRescanID: nil)
        late.state = .completed
        try approvals.observeCompletedQueue([late], stock: stock)
        XCTAssertEqual(approvals.ordinaryLabelCoverage(in: stock, scopeID: nil, scopedQuantities: [id: 1])[id], .init())
        clock.date.addTimeInterval(10)
        try approvals.prepareForPrinting([request(id)], keepingExistingStickerIDs: [id], stock: stock)
        clock.date.addTimeInterval(10)
        try stock.replaceWithOwnedCount([.init(card: card)], expectedInventory: stock.inventory,
            expectedRescanID: stock.lastInventoryRescanID)
        XCTAssertEqual(approvals.ordinaryLabelCoverage(in: stock, scopeID: nil, scopedQuantities: [id: 1])[id],
                       .init(printed: 1, currentPrice: 1))
    }

    func testOrdinaryProofSurvivesQueueReplayButNotSaleAndUndoAtTheSameQuantity() throws {
        let clock = TagApprovalTestClock(), storage = TagApprovalTestStorage(), approvals = store(storage, clock: clock)
        var stockBytes: Data?
        let stock = ShowBudgetStore(read: { _ in stockBytes }, write: { data, _ in stockBytes = data }, now: { clock.date })
        try stock.addOwnedInventory(listID: UUID(), listName: "Owned", rows: [.init(card: item().card, quantity: 2)])
        let id = try XCTUnwrap(stock.inventory.first?.id)
        let show = try stock.create(name: "Show", startingCents: 1_000)
        try approvals.prepareForPrinting([request(id)])
        let basis = try XCTUnwrap(approvals.ordinaryPrintBases(in: stock, scopeID: nil,
            scopedQuantities: [id: 2], mode: .all)[id])
        let revision = try XCTUnwrap(approvals.record(for: id)?.priceRevisionID)
        var entries = try labels(for: id, pricingRevisionID: revision, ordinaryPrint: basis)
        for index in entries.indices { entries[index].state = .completed }
        try approvals.observeCompletedQueue(entries, stock: stock)
        let confirmed = try XCTUnwrap(approvals.record(for: id))
        XCTAssertEqual(confirmed.lastPrintedTag, .individual(1_000))
        clock.date.addTimeInterval(1)
        let sale = try stock.recordTransaction(.init(kind: .sale, outgoing: [.init(inventoryID: id, quantity: 1)],
            saleReceivedCents: 1_000), showID: show)
        try stock.undoTransaction(sale.id)
        XCTAssertEqual(stock.inventory.first?.quantity, 2)
        try approvals.observeCompletedQueue(entries, stock: stock)
        approvals.reload()
        let old = approvals.ordinaryLabelCoverage(in: stock, scopeID: nil, scopedQuantities: [id: 2], queueEntries: entries)
        XCTAssertEqual(old[id], .init())
        try stock.replaceWithOwnedCount([.init(card: item().card, quantity: 2)], expectedInventory: stock.inventory,
            expectedRescanID: nil)
        XCTAssertEqual(approvals.ordinaryLabelCoverage(in: stock, scopeID: nil, scopedQuantities: [id: 2])[id], .init())
        clock.date.addTimeInterval(1)
        try approvals.prepareForPrinting([request(id)], keepingExistingStickerIDs: [id], stock: stock)
        XCTAssertEqual(approvals.ordinaryLabelCoverage(in: stock, scopeID: nil, scopedQuantities: [id: 2])[id],
                       .init(printed: 2, currentPrice: 2))
        XCTAssertNil(approvals.record(for: id)?.ordinaryPrintBatchID)
    }

    func testOrdinaryPrintedCopiesInOneInventoryNeverClearTheOtherInventory() throws {
        let clock = TagApprovalTestClock(), storage = TagApprovalTestStorage(), approvals = store(storage, clock: clock)
        var bytes: Data?
        let stock = ShowBudgetStore(read: { _ in bytes }, write: { data, _ in bytes = data }, now: { clock.date })
        let third = ShowInventoryLocation.website(736)
        try stock.addOwnedInventory(listID: UUID(), listName: "Owned", rows: [.init(card: item().card, quantity: 4)])
        let id = try XCTUnwrap(stock.inventory.first?.id)
        try stock.moveInventory(itemID: id, quantity: 1, from: .topLoaders, to: .binder)
        try stock.moveInventory(itemID: id, quantity: 1, from: .topLoaders, to: third)
        try approvals.approve([request(id)])
        let revision = try XCTUnwrap(approvals.record(for: id)?.priceRevisionID)
        @MainActor func coverage(_ place: ShowInventoryLocation?) -> OrdinaryLabelCoverage? {
            let count = stock.availableInventoryQuantity(forLotID: id, source: nil, location: place)
            return approvals.ordinaryLabelCoverage(in: stock, scopeID: nil, scopedQuantities: [id: count], location: place)[id]
        }
        @MainActor func printOne(_ place: ShowInventoryLocation) throws {
            let cap = stock.availableInventoryQuantity(forLotID: id, source: nil, location: place)
            let basis = try XCTUnwrap(approvals.ordinaryPrintBases(in: stock, scopeID: nil,
                scopedQuantities: [id: cap], mode: .unprinted, location: place)[id])
            XCTAssertEqual(basis.stockQuantity, cap)
            var entry = try XCTUnwrap(labels(for: id, copies: 1, pricingRevisionID: revision, ordinaryPrint: basis).first)
            entry.state = .completed
            XCTAssertEqual(entry.inventoryLocation, place)
            try approvals.observeCompletedQueue([entry], stock: stock)
            try approvals.observeCompletedQueue([entry], stock: stock)
            approvals.reload()
        }
        let combinedBasis = try XCTUnwrap(approvals.ordinaryPrintBases(in: stock, scopeID: nil,
            scopedQuantities: [id: 4], mode: .custom)[id])
        var unlocated = try XCTUnwrap(labels(for: id, copies: 1, pricingRevisionID: revision, ordinaryPrint: combinedBasis).first)
        unlocated.state = .completed
        for place in [.topLoaders, .binder, third] {
            let local = stock.availableInventoryQuantity(forLotID: id, source: nil, location: place)
            XCTAssertEqual(approvals.ordinaryLabelCoverage(in: stock, scopeID: nil, scopedQuantities: [id: local],
                queueEntries: [unlocated], location: place)[id], .init())
        }
        XCTAssertEqual(approvals.ordinaryLabelCoverage(in: stock, scopeID: nil, scopedQuantities: [id: 4],
            queueEntries: [unlocated])[id], .init(printed: 1, currentPrice: 1))

        try printOne(.binder)
        XCTAssertEqual(coverage(.binder), .init(printed: 1, currentPrice: 1))
        XCTAssertEqual(coverage(.topLoaders), .init())
        XCTAssertEqual(coverage(third), .init())
        XCTAssertEqual(coverage(nil), .init(printed: 1, currentPrice: 1))
        XCTAssertNil(approvals.record(for: id)?.lastPrintedTag)

        try printOne(third)
        XCTAssertEqual(coverage(third), .init(printed: 1, currentPrice: 1))
        XCTAssertEqual(coverage(.topLoaders), .init())
        XCTAssertEqual(coverage(nil), .init(printed: 2, currentPrice: 2))
        try printOne(.topLoaders)
        XCTAssertEqual(coverage(.topLoaders), .init(printed: 1, currentPrice: 1))
        XCTAssertEqual(coverage(nil), .init(printed: 3, currentPrice: 3))
        let show = try stock.create(name: "Show", startingCents: 0)
        clock.date.addTimeInterval(1)
        _ = try stock.recordTransaction(.init(kind: .sale, outgoing: [.init(inventoryID: id, quantity: 1)],
            saleReceivedCents: 1_000, location: .topLoaders), showID: show)
        XCTAssertEqual(coverage(.binder), .init(printed: 1, currentPrice: 1))
        XCTAssertEqual(coverage(.topLoaders), .init())
        XCTAssertEqual(coverage(nil), .init(printed: 2, currentPrice: 2))
        try stock.moveInventory(itemID: id, quantity: 1, from: .binder, to: .topLoaders)
        XCTAssertEqual(coverage(.topLoaders), .init())
        XCTAssertEqual(coverage(third), .init(printed: 1, currentPrice: 1))
        XCTAssertEqual(coverage(nil), .init(printed: 1, currentPrice: 1))
    }

    func testPricingBinderSeparatelyPreservesKnownOlderStickersInTopLoaders() throws {
        let clock = TagApprovalTestClock(), approvals = store(TagApprovalTestStorage(), clock: clock)
        var bytes: Data?
        let stock = ShowBudgetStore(read: { _ in bytes }, write: { data, _ in bytes = data }, now: { clock.date })
        try stock.addOwnedInventory(listID: UUID(), listName: "Owned", rows: [.init(card: item().card, quantity: 2)])
        let id = try XCTUnwrap(stock.inventory.first?.id)
        try stock.moveInventory(itemID: id, quantity: 1, from: .topLoaders, to: .binder)
        clock.date.addTimeInterval(1)
        try approvals.prepareForPrinting([request(id)], keepingExistingStickerIDs: [id], stock: stock)
        clock.date.addTimeInterval(1)
        try approvals.approve([request(id, cents: 1_200)])
        let revision = try XCTUnwrap(approvals.record(for: id)?.priceRevisionID)
        let basis = try XCTUnwrap(approvals.ordinaryPrintBases(in: stock, scopeID: nil, scopedQuantities: [id: 1],
            mode: .priceChanged, location: .binder)[id])
        var entry = try XCTUnwrap(labels(for: id, cents: 1_200, copies: 1, pricingRevisionID: revision, ordinaryPrint: basis).first)
        entry.state = .completed
        try approvals.observeCompletedQueue([entry], stock: stock)
        approvals.reload()
        let top = approvals.ordinaryLabelCoverage(in: stock, scopeID: nil, scopedQuantities: [id: 1], location: .topLoaders)
        XCTAssertEqual(top[id], .init(printed: 1, currentPrice: 0))
        let binder = approvals.ordinaryLabelCoverage(in: stock, scopeID: nil, scopedQuantities: [id: 1], location: .binder)
        XCTAssertEqual(binder[id], .init(printed: 1, currentPrice: 1))
        XCTAssertNil(approvals.record(for: id)?.lastPrintedTag)
    }

    func testOrdinaryWriteInOutputCountsPhysicalCopiesWithoutCreatingAPriceApproval() throws {
        let storage = TagApprovalTestStorage(), approvals = store(storage)
        var budget: Data?
        let stock = ShowBudgetStore(read: { _ in budget }, write: { bytes, _ in budget = bytes })
        try stock.addOwnedInventory(listID: UUID(), listName: "Saved cards", rows: [.init(card: item().card, quantity: 3)])
        let lot = try XCTUnwrap(stock.inventory.first), id = lot.id
        let basis = try XCTUnwrap(approvals.ordinaryPrintBases(in: stock, scopeID: nil,
            scopedQuantities: [id: 3], mode: .unprinted)[id])
        var draft = InventoryLabelDraft(item: lot)
        draft.askingPriceText = ""; draft.isBulk = false; draft.copies = 2
        let raster = try InventoryLabelRenderer.renderRaster(draft)
        var one = try LabelQueueEntry(draft: draft, raster: raster, copyNumber: 1, ordinaryPrint: basis)
        var two = try LabelQueueEntry(draft: draft, raster: raster, copyNumber: 2, ordinaryPrint: basis)
        one.state = .uncertain
        one.lastIssue = .responseTimeout
        two.state = .completed
        try approvals.observeCompletedQueue([one, two], stock: stock)
        approvals.reload()
        XCTAssertEqual(approvals.ordinaryLabelCoverage(in: stock, scopeID: nil, scopedQuantities: [id: 3])[id],
                       .init(printed: 1, currentPrice: 0))
        one.state = .completed
        one.lastIssue = nil
        try approvals.observeCompletedQueue([one], stock: stock)
        try approvals.observeCompletedQueue([two, one], stock: stock)
        XCTAssertEqual(approvals.ordinaryLabelCoverage(in: stock, scopeID: nil, scopedQuantities: [id: 3])[id],
                       .init(printed: 2, currentPrice: 0))
        XCTAssertNil(approvals.record(for: id))
    }

    func testRescanReplacementHistoryCountsEachCopyOnceAcrossReloadAndQueueClear() throws {
        let storage = TagApprovalTestStorage(), store = store(storage), id = UUID(), rescanID = UUID()
        try store.approve([request(id)])
        let revision = try XCTUnwrap(store.record(for: id)?.priceRevisionID)
        var entries = try labels(for: id, pricingRevisionID: revision, rescanID: rescanID)
        entries[0].state = .completed
        try store.observeCompletedQueue(entries, currentRescanID: rescanID)
        XCTAssertEqual(store.completedRescanReplacements(rescanID: rescanID, queueEntries: entries), [id: 1])
        XCTAssertEqual(storage.writes, 2)
        try store.observeCompletedQueue(entries, currentRescanID: rescanID)
        XCTAssertEqual(storage.writes, 2)
        XCTAssertEqual(self.store(storage).completedRescanReplacements(rescanID: rescanID), [id: 1])

        entries[1].state = .completed
        try store.observeCompletedQueue(entries, currentRescanID: rescanID)
        XCTAssertTrue(try XCTUnwrap(store.record(for: id)).needsLabels)
        XCTAssertNil(store.record(for: id)?.lastPrintedTag)
        let reopened = self.store(storage)
        XCTAssertEqual(reopened.completedRescanReplacements(rescanID: rescanID), [id: 2])
        try reopened.observeCompletedQueue(entries, currentRescanID: rescanID)
        XCTAssertEqual(storage.writes, 3)
        XCTAssertTrue(reopened.completedRescanReplacements(rescanID: UUID()).isEmpty)

        // Old receipts cannot replace the current rescan's copy history.
        let nextRescanID = UUID()
        var next = try labels(for: id, copies: 1, pricingRevisionID: revision, rescanID: nextRescanID)
        next[0].state = .completed
        try reopened.observeCompletedQueue(next, currentRescanID: nextRescanID)
        try reopened.observeCompletedQueue(entries, currentRescanID: nextRescanID)
        XCTAssertTrue(reopened.completedRescanReplacements(rescanID: rescanID).isEmpty)
        XCTAssertEqual(reopened.completedRescanReplacements(rescanID: nextRescanID), [id: 1])
        try reopened.approve([request(id, cents: 1_100)])
        XCTAssertTrue(reopened.completedRescanReplacements(rescanID: nextRescanID).isEmpty)
    }

    func testScanReplacementArchiveSurvivesFailedWriteAndIsolatedOperationRevisions() throws {
        let storage = TagApprovalTestStorage(), approvals = store(storage), inventoryID = UUID()
        let firstScan = UUID(), secondScan = UUID()
        try approvals.prepareForPrinting([.init(id: inventoryID, approvedTag: .individual(1_000),
            currentMarket: 10, scanOperationID: firstScan)])
        let approval = try XCTUnwrap(approvals.record(for: inventoryID))
        var first = try labels(for: inventoryID, pricingRevisionID: approval.priceRevisionID, scanOperationID: firstScan,
            scanStockQuantity: 2)
        first[0].state = .completed
        // Inject an already durable queue snapshot containing a confirmed page.
        let queueBytes = try JSONSerialization.data(withJSONObject: [
            "version": 1, "entries": JSONSerialization.jsonObject(with: JSONEncoder().encode(first))
        ])
        let reopenedQueue = LabelPrintQueue(read: { _ in queueBytes }, write: { _, _ in },
            archiveCompletedScanCopies: { try approvals.observeCompletedQueue($0) })
        storage.failWrite = true
        XCTAssertThrowsError(try reopenedQueue.clearCompleted())
        XCTAssertEqual(reopenedQueue.entries, first)
        XCTAssertEqual(self.store(storage).completedScanReplacements(operationIDs: [firstScan, secondScan],
            queueEntries: first), [firstScan: [inventoryID: 1]])

        storage.failWrite = false
        approvals.reload()
        try reopenedQueue.clearCompleted()
        XCTAssertEqual(reopenedQueue.entries.map(\.state), [.pending])
        var second = try labels(for: inventoryID, copies: 1, pricingRevisionID: approval.priceRevisionID,
            scanOperationID: secondScan)
        second[0].state = .completed
        try approvals.observeCompletedQueue(second)
        let restored = self.store(storage)
        XCTAssertEqual(restored.completedScanReplacements(operationIDs: [firstScan, secondScan], queueEntries: first + second),
            [firstScan: [inventoryID: 1], secondScan: [inventoryID: 1]])
        XCTAssertNil(restored.record(for: inventoryID)?.lastPrintedTag, "Scoped completion does not mark the entire lot")
        try restored.approve([request(inventoryID, cents: 1_100)])
        XCTAssertTrue(restored.completedScanReplacements(operationIDs: [firstScan, secondScan]).isEmpty)
        XCTAssertEqual(restored.lastScannedReplacementTags(operationIDs: [firstScan], queueEntries: [])[firstScan]?[inventoryID],
            ScannedReplacementPrint(tag: .individual(1_000), copies: 1, totalCopies: 1, stockQuantity: 2),
            "The prior physical output still displays after a new price approval")
    }

    func testLaterFullLotPrintSupersedesScannedStickerWithoutChangingApproval() throws {
        let storage = TagApprovalTestStorage(), clock = TagApprovalTestClock(), approvals = store(storage, clock: clock)
        let id = UUID()
        try approvals.approve([request(id)])
        try approvals.markLabeled(ids: [id])
        let record = try XCTUnwrap(approvals.record(for: id))
        let scanTime = clock.date.addingTimeInterval(60)
        clock.date.addTimeInterval(120)
        var entries = try labels(for: id, pricingRevisionID: record.priceRevisionID)
        entries[0].state = .completed
        try approvals.observeCompletedQueue(entries, scannedStock: [id: (scanTime, 2)])
        XCTAssertEqual(approvals.record(for: id), record, "An incomplete batch cannot supersede a scan")
        entries[1].state = .completed
        try approvals.observeCompletedQueue(entries, scannedStock: [id: (scanTime, 2)])
        let printed = try XCTUnwrap(approvals.record(for: id))
        XCTAssertEqual(printed.priceRevisionID, record.priceRevisionID)
        XCTAssertEqual(printed.approvedTag, record.approvedTag)
        XCTAssertEqual(printed.lastPrintedAt, clock.date)
        XCTAssertEqual(self.store(storage).record(for: id), printed)
    }

    func testMissingFileDoesNotCreateApprovalOrInferPrintedBaselineFromOldQueue() throws {
        let storage = TagApprovalTestStorage(), store = store(storage), id = UUID()
        XCTAssertTrue(store.isLoaded)
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertEqual(storage.writes, 0)
        var oldQueue = try labels(for: id)
        for index in oldQueue.indices { oldQueue[index].state = .completed }
        try store.observeCompletedQueue(oldQueue)
        XCTAssertNil(store.record(for: id))
        XCTAssertEqual(storage.writes, 0, "Completed legacy labels cannot create an approval")
        try store.approve([request(id)])
        try store.observeCompletedQueue(oldQueue)
        XCTAssertTrue(try XCTUnwrap(store.record(for: id)).needsLabels)
        XCTAssertNil(store.record(for: id)?.lastPrintedTag)
        XCTAssertEqual(storage.writes, 1, "Legacy labels without a pricing revision cannot acknowledge a new approval")
    }

    func testEveryApprovalResetsCurrentMarketAndManualStatusEvenWhenTagIsUnchanged() throws {
        let storage = TagApprovalTestStorage(), clock = TagApprovalTestClock(), store = store(storage, clock: clock)
        let id = UUID()
        XCTAssertEqual(try store.approve([request(id, market: 10, manual: true)]), [id])
        let firstDate = clock.date
        let firstRevision = try XCTUnwrap(store.record(for: id)).priceRevisionID
        clock.date.addTimeInterval(60)
        XCTAssertEqual(try store.approve([request(id, market: Decimal(string: "10.40"))]), [])
        let record = try XCTUnwrap(store.record(for: id))
        XCTAssertEqual(record.marketAtLastApproval, Decimal(string: "10.40"))
        XCTAssertFalse(record.isManualOverride)
        XCTAssertEqual(record.approvedAt, clock.date)
        XCTAssertNotEqual(record.approvedAt, firstDate)
        XCTAssertEqual(record.priceRevisionID, firstRevision)
        XCTAssertTrue(record.needsLabels)
        let restored = self.store(storage)
        XCTAssertEqual(restored.record(for: id), record)
        clock.date.addTimeInterval(60)
        XCTAssertEqual(try store.approve([request(id, market: nil, manual: true)]), [])
        XCTAssertNil(store.record(for: id)?.marketAtLastApproval)
        XCTAssertEqual(store.record(for: id)?.isManualOverride, true)
        XCTAssertEqual(store.record(for: id)?.priceRevisionID, firstRevision)
    }

    func testMarketChangesAccumulateAgainstLastApprovalUntilExplicitlyApprovedAgain() throws {
        let storage = TagApprovalTestStorage(), store = store(storage), id = UUID()
        try store.approve([request(id, market: 10)])
        for quote in [Decimal(string: "10.40")!, Decimal(string: "10.80")!, Decimal(string: "11.00")!] {
            let evaluation = RepricingPolicy.evaluate(baselineMarket: store.record(for: id)?.marketAtLastApproval,
                currentMarket: quote, approvedStickerCents: store.record(for: id)?.approvedTag.integerPriceCents)
            XCTAssertEqual(evaluation.marketDelta, quote - 10)
            XCTAssertEqual(evaluation.reasons.contains(.marketIncrease), quote >= 11)
        }
        XCTAssertEqual(store.record(for: id)?.marketAtLastApproval, 10)
        XCTAssertEqual(storage.writes, 1)
        XCTAssertEqual(try store.approve([request(id, market: 11)]), [])
        let reset = RepricingPolicy.evaluate(baselineMarket: store.record(for: id)?.marketAtLastApproval,
                                            currentMarket: Decimal(string: "11.40"), approvedStickerCents: 1_000)
        XCTAssertFalse(reset.reasons.contains(.marketIncrease))
    }

    func testAllApprovedTagsDifferentFromLastPrintedTagNeedLabels() throws {
        let storage = TagApprovalTestStorage(), store = store(storage), id = UUID(), bulk = UUID()
        try store.approve([request(id), .init(id: bulk, approvedTag: .twoForOne, currentMarket: 0.5)])
        XCTAssertTrue(try XCTUnwrap(store.record(for: id)).needsLabels)
        XCTAssertTrue(try XCTUnwrap(store.record(for: bulk)).needsLabels)
        try store.markLabeled(ids: [id])
        let printed = try XCTUnwrap(store.record(for: id))
        XCTAssertFalse(printed.needsLabels)
        XCTAssertEqual(printed.lastPrintedTag, .individual(1_000))
        XCTAssertNotNil(printed.lastPrintedAt)
        XCTAssertEqual(try store.approve([request(id, market: 11)]), [])
        XCTAssertFalse(try XCTUnwrap(store.record(for: id)).needsLabels)
        XCTAssertEqual(try store.approve([request(id, cents: 1_100, market: 11)]), [id])
        XCTAssertTrue(try XCTUnwrap(store.record(for: id)).needsLabels)
        XCTAssertEqual(store.record(for: id)?.lastPrintedTag, printed.lastPrintedTag)
        XCTAssertEqual(store.record(for: id)?.lastPrintedAt, printed.lastPrintedAt)
        XCTAssertEqual(try store.approve([request(id)]), [id])
        XCTAssertFalse(try XCTUnwrap(store.record(for: id)).needsLabels,
                       "Returning to the physical tag does not require another label")
    }

    func testQueueCompletionWaitsForEveryCurrentPriceCopyAndIgnoresStalePrices() throws {
        let storage = TagApprovalTestStorage(), clock = TagApprovalTestClock(), store = store(storage, clock: clock)
        let id = UUID()
        try store.approve([request(id)])
        let revision = try XCTUnwrap(store.record(for: id)).priceRevisionID
        var current = try labels(for: id, pricingRevisionID: revision)
        var stale = try labels(for: id, cents: 900, copies: 1, pricingRevisionID: revision)
        stale[0].state = .completed
        current[0].state = .completed
        try store.observeCompletedQueue(current + stale)
        XCTAssertNil(store.record(for: id)?.lastPrintedTag)
        current[1].state = .failed
        current[1].lastIssue = .printerNotReady
        try store.observeCompletedQueue(current + stale)
        XCTAssertTrue(try XCTUnwrap(store.record(for: id)).needsLabels)
        current[1].state = .completed
        current[1].lastIssue = nil
        clock.date.addTimeInterval(60)
        try store.observeCompletedQueue(current + stale)
        let printed = try XCTUnwrap(store.record(for: id))
        XCTAssertFalse(printed.needsLabels)
        XCTAssertEqual(printed.lastPrintedTag, .individual(1_000))
        XCTAssertEqual(printed.lastPrintedAt, clock.date)
        let writes = storage.writes
        clock.date.addTimeInterval(60)
        try store.observeCompletedQueue(current + stale)
        try store.observeCompletedQueue([])
        XCTAssertEqual(storage.writes, writes, "Callbacks and a cleared queue keep the durable print history")
        XCTAssertEqual(store.record(for: id), printed)
        try store.approve([request(id, cents: 1_100)])
        try store.observeCompletedQueue(current)
        XCTAssertTrue(try XCTUnwrap(store.record(for: id)).needsLabels)
        XCTAssertEqual(store.record(for: id)?.lastPrintedTag, .individual(1_000))
    }

    func testCompletedQueueFromEarlierPriceCycleCannotAcknowledgeMatchingCurrentPrice() throws {
        let storage = TagApprovalTestStorage(), store = store(storage), id = UUID()
        try store.approve([request(id)])
        let firstRevision = try XCTUnwrap(store.record(for: id)).priceRevisionID
        var originalQueue = try labels(for: id, pricingRevisionID: firstRevision)
        for index in originalQueue.indices { originalQueue[index].state = .completed }
        try store.observeCompletedQueue(originalQueue)
        XCTAssertFalse(try XCTUnwrap(store.record(for: id)).needsLabels)

        try store.approve([request(id, cents: 1_200, market: 12)])
        let secondRevision = try XCTUnwrap(store.record(for: id)).priceRevisionID
        XCTAssertNotEqual(secondRevision, firstRevision)
        try store.markLabeled(ids: [id])
        XCTAssertEqual(store.record(for: id)?.lastPrintedTag, .individual(1_200))

        try store.approve([request(id)])
        let currentRevision = try XCTUnwrap(store.record(for: id)).priceRevisionID
        XCTAssertNotEqual(currentRevision, firstRevision)
        XCTAssertNotEqual(currentRevision, secondRevision)
        try store.observeCompletedQueue(originalQueue)
        XCTAssertTrue(try XCTUnwrap(store.record(for: id)).needsLabels,
                      "An old completed queue with the same price belongs to its original approval cycle")
        XCTAssertEqual(store.record(for: id)?.lastPrintedTag, .individual(1_200))

        var currentQueue = try labels(for: id, pricingRevisionID: currentRevision)
        currentQueue[0].state = .completed
        try store.observeCompletedQueue(originalQueue + currentQueue)
        XCTAssertTrue(try XCTUnwrap(store.record(for: id)).needsLabels)
        currentQueue[1].state = .completed
        try store.observeCompletedQueue(originalQueue + currentQueue)
        XCTAssertFalse(try XCTUnwrap(store.record(for: id)).needsLabels)
        XCTAssertEqual(store.record(for: id)?.lastPrintedTag, .individual(1_000))
    }

    func testExplicitMarkLabeledIsAtomicAndDoesNotApproveUnknownLots() throws {
        let storage = TagApprovalTestStorage(), store = store(storage), id = UUID()
        try store.approve([request(id)])
        let before = storage.bytes
        XCTAssertThrowsError(try store.markLabeled(ids: [id, UUID()]))
        XCTAssertTrue(try XCTUnwrap(store.record(for: id)).needsLabels)
        XCTAssertEqual(storage.bytes, before)
        try store.markLabeled(ids: [id])
        let writes = storage.writes, printed = store.record(for: id)
        try store.markLabeled(ids: [id])
        XCTAssertEqual(storage.writes, writes)
        XCTAssertEqual(store.record(for: id), printed)
    }

    func testBatchApprovalAndExistingStickerConfirmationUseOneAtomicSave() throws {
        let storage = TagApprovalTestStorage(), clock = TagApprovalTestClock(), store = store(storage, clock: clock)
        let changed = UUID(), retained = UUID(), untouched = UUID(), added = UUID(), bulk = UUID()
        try store.approve([request(changed), request(retained), request(untouched)])
        try store.markLabeled(ids: [retained])
        let oldChanged = try XCTUnwrap(store.record(for: changed))
        let oldRetained = try XCTUnwrap(store.record(for: retained))
        let oldUntouched = try XCTUnwrap(store.record(for: untouched))
        let writes = storage.writes
        clock.date.addTimeInterval(60)

        XCTAssertEqual(try store.approve([
            request(added, cents: 0, market: 0), request(changed, cents: 1_100, market: nil, manual: true),
            request(retained, market: 11), .init(id: bulk, approvedTag: .twoForOne, currentMarket: 0.5)
        ], keepingExistingStickerIDs: [added, changed, retained]), [added, changed, bulk])

        XCTAssertEqual(storage.writes, writes + 1)
        XCTAssertEqual(store.records.map(\.id), [changed, retained, untouched, added, bulk],
                       "Updating a batch retains saved record order and appends new records in request order")
        let confirmed = try XCTUnwrap(store.record(for: changed))
        XCTAssertEqual(confirmed.approvedTag, .individual(1_100))
        XCTAssertNotEqual(confirmed.priceRevisionID, oldChanged.priceRevisionID)
        XCTAssertNil(confirmed.marketAtLastApproval, "An explicitly unavailable current quote resets the baseline")
        XCTAssertTrue(confirmed.isManualOverride)
        XCTAssertEqual(confirmed.approvedAt, clock.date)
        XCTAssertEqual(confirmed.lastPrintedTag, .individual(1_100))
        XCTAssertEqual(confirmed.lastPrintedAt, clock.date)
        XCTAssertFalse(confirmed.needsLabels)
        XCTAssertEqual(store.record(for: retained)?.priceRevisionID, oldRetained.priceRevisionID)
        XCTAssertEqual(store.record(for: retained)?.lastPrintedAt, oldRetained.lastPrintedAt,
                       "Keeping an already confirmed sticker does not rewrite its physical-label history")
        XCTAssertEqual(store.record(for: retained)?.marketAtLastApproval, 11)
        XCTAssertEqual(store.record(for: untouched), oldUntouched)
        XCTAssertEqual(store.record(for: added)?.lastPrintedTag, .individual(0))
        XCTAssertFalse(try XCTUnwrap(store.record(for: added)).needsLabels)
        XCTAssertTrue(try XCTUnwrap(store.record(for: bulk)).needsLabels)
        XCTAssertNil(store.record(for: bulk)?.lastPrintedTag)
        XCTAssertEqual(self.store(storage).records, store.records)
    }

    func testCombinedApprovalRejectsUnknownOrUnselectedStickerIDsWithoutPartialApproval() throws {
        let storage = TagApprovalTestStorage(), store = store(storage)
        let selected = UUID(), unselected = UUID(), added = UUID()
        try store.approve([request(selected), request(unselected)])
        let before = storage.bytes, records = store.records, writes = storage.writes
        let selections: [Set<UUID>] = [[UUID()], [unselected], [selected, UUID()]]
        for ids in selections {
            XCTAssertThrowsError(try store.approve([
                request(selected, cents: 1_100, market: 11), request(added)
            ], keepingExistingStickerIDs: ids)) {
                XCTAssertEqual($0 as? TagApprovalStoreFailure, .invalidSelection)
            }
            XCTAssertEqual(store.records, records)
            XCTAssertEqual(storage.bytes, before)
            XCTAssertEqual(storage.writes, writes)
            XCTAssertTrue(store.isLoaded)
            XCTAssertNil(store.record(for: added))
        }
    }

    func testCombinedApprovalConfirmsBulkCategoryWithoutChangingItToAnIndividualZeroSticker() throws {
        let storage = TagApprovalTestStorage(), store = store(storage), id = UUID(), bulk = UUID()
        try store.approve([request(id)])
        let writes = storage.writes
        XCTAssertNoThrow(try store.approve([
            request(id, cents: 1_100), .init(id: bulk, approvedTag: .twoForOne, currentMarket: 0.5)
        ], keepingExistingStickerIDs: [id, bulk]))
        XCTAssertEqual(store.record(for: bulk)?.approvedTag, .twoForOne)
        XCTAssertEqual(store.record(for: bulk)?.lastPrintedTag, .twoForOne)
        XCTAssertFalse(try XCTUnwrap(store.record(for: bulk)).needsLabels)
        XCTAssertEqual(store.record(for: id)?.lastPrintedTag, .individual(1_100))
        XCTAssertEqual(storage.writes, writes + 1)
        XCTAssertTrue(store.isLoaded)
    }

    func testCombinedApprovalSaveFailurePublishesNeitherApprovalNorStickerHistoryUntilReload() throws {
        for failAfterPersist in [false, true] {
            let storage = TagApprovalTestStorage(), store = store(storage), id = UUID(), added = UUID()
            try store.approve([request(id)])
            let before = storage.bytes, records = store.records, writes = storage.writes
            storage.failWrite = true
            storage.failAfterPersist = failAfterPersist
            XCTAssertThrowsError(try store.approve([
                request(id, cents: 1_100, market: 11, manual: true), request(added)
            ], keepingExistingStickerIDs: [id])) {
                XCTAssertEqual($0 as? TagApprovalStoreFailure, .saveFailed)
            }
            XCTAssertEqual(store.records, records)
            XCTAssertFalse(store.isLoaded)
            XCTAssertEqual(storage.writes, writes + 1)
            if !failAfterPersist { XCTAssertEqual(storage.bytes, before) }
            XCTAssertThrowsError(try store.approve([request(id)], keepingExistingStickerIDs: [id])) {
                XCTAssertEqual($0 as? TagApprovalStoreFailure, .notLoaded)
            }
            storage.failWrite = false
            store.reload()
            XCTAssertTrue(store.isLoaded)
            if failAfterPersist {
                let restored = try XCTUnwrap(store.record(for: id))
                XCTAssertEqual(restored.approvedTag, .individual(1_100))
                XCTAssertEqual(restored.lastPrintedTag, .individual(1_100))
                XCTAssertFalse(restored.needsLabels)
                XCTAssertTrue(restored.isManualOverride)
                XCTAssertNotNil(store.record(for: added))
                XCTAssertTrue(try XCTUnwrap(store.record(for: added)).needsLabels)
            } else {
                XCTAssertEqual(store.records, records)
                XCTAssertNil(store.record(for: added))
            }
        }
    }

    func testEmptyCombinedApprovalDoesNotWriteAndCannotConfirmUnselectedSticker() throws {
        let storage = TagApprovalTestStorage(), store = store(storage), id = UUID()
        XCTAssertEqual(try store.approve([], keepingExistingStickerIDs: []), [])
        XCTAssertEqual(storage.writes, 0)
        try store.approve([request(id)])
        let records = store.records, bytes = storage.bytes, writes = storage.writes
        XCTAssertThrowsError(try store.approve([], keepingExistingStickerIDs: [id])) {
            XCTAssertEqual($0 as? TagApprovalStoreFailure, .invalidSelection)
        }
        XCTAssertEqual(store.records, records)
        XCTAssertEqual(storage.bytes, bytes)
        XCTAssertEqual(storage.writes, writes)
    }

    func testInvalidApprovalRejectsWholeBatchWithoutReplacingStoredBaseline() throws {
        let storage = TagApprovalTestStorage(), store = store(storage), existing = UUID()
        try store.approve([request(existing)])
        let before = storage.bytes, records = store.records
        let invalid = [request(UUID(), cents: -100), request(UUID(), cents: 101),
                       request(UUID(), cents: ShowBudgetMoney.maximumCents + 1),
                       request(UUID(), market: -1), request(UUID(), market: Decimal.nan),
                       request(UUID(), market: ShowBudgetMoney.decimal(ShowBudgetMoney.maximumCents) + 1)]
        for bad in invalid {
            XCTAssertThrowsError(try store.approve([request(existing, cents: 1_100, market: 11), bad]))
            XCTAssertEqual(store.records, records)
            XCTAssertEqual(storage.bytes, before)
            XCTAssertTrue(store.isLoaded)
        }
        let duplicate = request(UUID())
        XCTAssertThrowsError(try store.approve([duplicate, duplicate]))
        let zero = UUID(), maximum = UUID(), unknown = UUID()
        XCTAssertEqual(Set(try store.approve([request(zero, cents: 0, market: 0),
            request(maximum, cents: ShowBudgetMoney.maximumCents / 100 * 100), request(unknown, market: nil)])),
                       [zero, maximum, unknown])
        XCTAssertEqual(store.record(for: zero)?.marketAtLastApproval, 0)
        XCTAssertNil(store.record(for: unknown)?.marketAtLastApproval)
    }

    func testFailedSaveBeforeOrAfterReplacementBlocksEditsUntilReloadAndAllowsExplicitRetry() throws {
        for failAfterPersist in [false, true] {
            let storage = TagApprovalTestStorage(), store = store(storage), id = UUID()
            try store.approve([request(id)])
            let old = store.record(for: id), before = storage.bytes
            storage.failWrite = true
            storage.failAfterPersist = failAfterPersist
            XCTAssertThrowsError(try store.approve([request(id, cents: 1_100, market: 11)])) {
                XCTAssertEqual($0 as? TagApprovalStoreFailure, .saveFailed)
            }
            XCTAssertEqual(store.record(for: id), old)
            XCTAssertFalse(store.isLoaded)
            XCTAssertNotNil(store.error)
            if !failAfterPersist { XCTAssertEqual(storage.bytes, before) }
            XCTAssertThrowsError(try store.markLabeled(ids: [id])) {
                XCTAssertEqual($0 as? TagApprovalStoreFailure, .notLoaded)
            }
            storage.failWrite = false
            store.reload()
            XCTAssertTrue(store.isLoaded)
            XCTAssertEqual(store.record(for: id)?.approvedTag, .individual(failAfterPersist ? 1_100 : 1_000))
            try store.approve([request(id, cents: 1_100, market: 11)])
            XCTAssertEqual(store.record(for: id)?.approvedTag, .individual(1_100))
        }
    }

    func testAtomicDiskStorageRestoresApprovalsPreferencesAndPrintedHistory() throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = TagApprovalStore(url: url), id = UUID()
        var preferences = TagPricingPreferences()
        preferences.minimumDesiredProfitCents = 200
        preferences.percentagePaymentFee = Decimal(string: "0.029")!
        preferences.enableTwoFiveForNine = true
        try store.updatePreferences(preferences)
        try store.approve([request(id, manual: true)])
        try store.markLabeled(ids: [id])
        let restored = TagApprovalStore(url: url)
        XCTAssertTrue(restored.isLoaded)
        XCTAssertEqual(restored.records, store.records)
        XCTAssertEqual(restored.preferences, preferences)
        XCTAssertFalse(try XCTUnwrap(restored.record(for: id)).needsLabels)
    }

    func testInvalidSavedDocumentsFailClosedPreserveBytesAndBlockChanges() throws {
        let source = TagApprovalTestStorage(), valid = store(source), id = UUID()
        try valid.approve([request(id)])
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(source.bytes)) as? [String: Any])
        let rows = try XCTUnwrap(document["records"] as? [[String: Any]])
        var unsupported = document
        unsupported["version"] = 2
        var duplicates = document
        duplicates["records"] = rows + rows
        var negativeMarket = document, badRow = try XCTUnwrap(rows.first)
        badRow["marketAtLastApproval"] = -1
        negativeMarket["records"] = [badRow]
        var invalidDate = document
        badRow = try XCTUnwrap(rows.first)
        badRow["approvedAt"] = "invalid"
        invalidDate["records"] = [badRow]
        var invalidPreferences = document
        var preferences = try XCTUnwrap(document["preferences"] as? [String: Any])
        preferences["percentagePaymentFee"] = 1
        invalidPreferences["preferences"] = preferences
        var duplicateProof = document
        let proof = [
            "queueEntryID": UUID().uuidString,
            "inventoryID": id.uuidString,
            "pricingRevisionID": try XCTUnwrap(valid.record(for: id)).priceRevisionID.uuidString
        ]
        duplicateProof["rescanReplacementHistory"] = ["rescanID": UUID().uuidString, "copies": [proof, proof]]
        let invalidData = try [unsupported, duplicates, negativeMarket, invalidDate, invalidPreferences, duplicateProof]
            .map { try JSONSerialization.data(withJSONObject: $0) }
            + [Data("broken".utf8), Data(repeating: 0, count: TagApprovalStore.maximumBytes + 1)]
        for bytes in invalidData {
            let storage = TagApprovalTestStorage(bytes: bytes), store = store(storage)
            XCTAssertFalse(store.isLoaded)
            XCTAssertTrue(store.records.isEmpty)
            XCTAssertEqual(storage.bytes, bytes)
            XCTAssertEqual(storage.writes, 0)
            XCTAssertThrowsError(try store.approve([request(UUID())]))
            XCTAssertThrowsError(try store.updatePreferences(TagPricingPreferences()))
            XCTAssertEqual(storage.bytes, bytes)
        }
    }

    func testReloadReadFailureKeepsVisibleHistoryAndDoesNotOverwriteFile() throws {
        let storage = TagApprovalTestStorage(), store = store(storage), id = UUID()
        try store.approve([request(id)])
        let before = storage.bytes, records = store.records, writes = storage.writes
        storage.failRead = true
        store.reload()
        XCTAssertFalse(store.isLoaded)
        XCTAssertEqual(store.records, records)
        XCTAssertEqual(storage.bytes, before)
        XCTAssertEqual(storage.writes, writes)
        storage.failRead = false
        store.reload()
        XCTAssertTrue(store.isLoaded)
        XCTAssertEqual(store.records, records)
    }

    func testPreferencesKeepUnknownAndKnownZeroCostsDistinctAndRoundLotCostConservatively() throws {
        let preferences = TagPricingPreferences()
        XCTAssertNil(preferences.minimumDesiredProfitCents)
        XCTAssertEqual(preferences.allocatedExpensesCents, 0)
        XCTAssertEqual(preferences.fixedPaymentFeeCents, 0)
        XCTAssertEqual(preferences.percentagePaymentFee, 0)
        XCTAssertFalse(preferences.enableTwoFiveForNine)
        XCTAssertFalse(preferences.enableThreeFiveForThirteen)
        XCTAssertFalse(preferences.allowPromotionStacking)
        let unknown = preferences.profitInputs(for: item(cost: nil))
        XCTAssertNil(unknown.acquisitionCost)
        XCTAssertNil(unknown.minimumDesiredProfit)
        XCTAssertEqual(preferences.profitInputs(for: item(cost: 0)).acquisitionCost, 0)
        XCTAssertEqual(preferences.profitInputs(for: item(quantity: 3, cost: 1_000)).acquisitionCost,
                       Decimal(string: "3.34"))
        XCTAssertEqual(preferences.profitInputs(for: item(quantity: 2, cost: 666)).acquisitionCost,
                       Decimal(string: "3.33"))
        XCTAssertEqual(preferences.profitInputs(for: item(quantity: 3, cost: 1_000), quantity: 2).acquisitionCost,
                       Decimal(string: "3.335"), "Two selected copies consume exactly 667 cents together")
        XCTAssertNil(preferences.profitInputs(for: item(), quantity: 0).acquisitionCost)
        XCTAssertNil(preferences.profitInputs(for: item(), quantity: 4).acquisitionCost)
        var configured = preferences
        configured.minimumDesiredProfitCents = 0
        configured.allocatedExpensesCents = 25
        configured.fixedPaymentFeeCents = 30
        configured.percentagePaymentFee = Decimal(string: "0.029")!
        let inputs = configured.profitInputs(for: item())
        XCTAssertEqual(inputs.minimumDesiredProfit, 0)
        XCTAssertEqual(inputs.allocatedExpenses, Decimal(string: "0.25"))
        XCTAssertEqual(inputs.fixedPaymentFee, Decimal(string: "0.30"))
        XCTAssertEqual(inputs.percentagePaymentFee, Decimal(string: "0.029"))
    }

    func testInvalidPreferencesCannotReplaceSavedSettingsOrApprovals() throws {
        let storage = TagApprovalTestStorage(), store = store(storage), id = UUID()
        try store.approve([request(id)])
        var configured = TagPricingPreferences()
        configured.minimumDesiredProfitCents = 0
        try store.updatePreferences(configured)
        let before = storage.bytes, records = store.records
        var invalid: [TagPricingPreferences] = []
        var next = configured; next.minimumDesiredProfitCents = -1; invalid.append(next)
        next = configured; next.allocatedExpensesCents = -1; invalid.append(next)
        next = configured; next.fixedPaymentFeeCents = ShowBudgetMoney.maximumCents + 1; invalid.append(next)
        for fee in [Decimal(-1), Decimal(1), Decimal.nan] {
            next = configured; next.percentagePaymentFee = fee; invalid.append(next)
        }
        for preferences in invalid {
            XCTAssertThrowsError(try store.updatePreferences(preferences))
            XCTAssertEqual(store.preferences, configured)
            XCTAssertEqual(store.records, records)
            XCTAssertEqual(storage.bytes, before)
            XCTAssertTrue(store.isLoaded)
        }
    }

    func testPrintPreparationReusesUnchangedRecordsExactlyWithoutWritingOrResettingReviewMetadata() throws {
        let storage = TagApprovalTestStorage(), clock = TagApprovalTestClock(), store = store(storage, clock: clock)
        let pending = UUID(), printed = UUID(), bulk = UUID()
        try store.approve([request(pending, manual: true), request(printed, market: nil, manual: true),
                           .init(id: bulk, approvedTag: .twoForOne, currentMarket: 0.5, isManualOverride: true)])
        try store.markLabeled(ids: [printed])
        let records = store.records, bytes = storage.bytes, writes = storage.writes
        clock.date.addTimeInterval(120)
        storage.failWrite = true

        try store.prepareForPrinting([request(pending, market: 99), request(printed, market: 42),
            .init(id: bulk, approvedTag: .twoForOne, currentMarket: 2)])
        try store.prepareForPrinting([])

        XCTAssertEqual(store.records, records, "A print request cannot change any unchanged price-cycle field")
        XCTAssertEqual(storage.bytes, bytes)
        XCTAssertEqual(storage.writes, writes, "Unchanged printing must succeed without attempting a new save")
        XCTAssertTrue(store.isLoaded)
        XCTAssertNil(store.error)
        XCTAssertTrue(try XCTUnwrap(store.record(for: pending)).needsLabels)
        XCTAssertFalse(try XCTUnwrap(store.record(for: printed)).needsLabels)
    }

    func testPrintPreparationAtomicallyBindsNewOrChangedPricesAndRetainsUnchangedRecordsAndPhysicalHistory() throws {
        let storage = TagApprovalTestStorage(), clock = TagApprovalTestClock(), store = store(storage, clock: clock)
        let changed = UUID(), unchanged = UUID(), untouched = UUID(), added = UUID(), bulk = UUID()
        try store.approve([request(changed), request(unchanged, manual: true), request(untouched)])
        try store.markLabeled(ids: [changed])
        let oldChanged = try XCTUnwrap(store.record(for: changed))
        let oldUnchanged = try XCTUnwrap(store.record(for: unchanged))
        let oldUntouched = try XCTUnwrap(store.record(for: untouched))
        let writes = storage.writes
        clock.date.addTimeInterval(60)

        try store.prepareForPrinting([request(added, cents: 0, market: 0),
            request(changed, cents: 1_200, market: nil, manual: true), request(unchanged, market: 500),
            .init(id: bulk, approvedTag: .twoForOne, currentMarket: 0.5)])

        XCTAssertEqual(storage.writes, writes + 1)
        XCTAssertEqual(store.records.map(\.id), [changed, unchanged, untouched, added, bulk])
        XCTAssertEqual(store.record(for: unchanged), oldUnchanged)
        XCTAssertEqual(store.record(for: untouched), oldUntouched)
        let bound = try XCTUnwrap(store.record(for: changed))
        XCTAssertEqual(bound.approvedTag, .individual(1_200))
        XCTAssertNotEqual(bound.priceRevisionID, oldChanged.priceRevisionID)
        XCTAssertNil(bound.marketAtLastApproval)
        XCTAssertTrue(bound.isManualOverride)
        XCTAssertEqual(bound.approvedAt, clock.date)
        XCTAssertEqual(bound.lastPrintedTag, oldChanged.lastPrintedTag)
        XCTAssertEqual(bound.lastPrintedAt, oldChanged.lastPrintedAt)
        XCTAssertTrue(bound.needsLabels, "Preparing new artwork alone cannot confirm that it was printed")
        let new = try XCTUnwrap(store.record(for: added))
        XCTAssertEqual(new.approvedTag, .individual(0))
        XCTAssertEqual(new.marketAtLastApproval, 0)
        XCTAssertEqual(new.approvedAt, clock.date)
        XCTAssertNil(new.lastPrintedTag)
        XCTAssertTrue(new.needsLabels)
        XCTAssertEqual(store.record(for: bulk)?.approvedTag, .twoForOne)
        XCTAssertEqual(self.store(storage).records, store.records)
    }

    func testPrintPreparationKeepsImmutableRevisionGuardsAcrossReprintsAndLaterPriceCycles() throws {
        let storage = TagApprovalTestStorage(), store = store(storage), id = UUID()
        try store.prepareForPrinting([request(id)])
        let first = try XCTUnwrap(store.record(for: id))
        let originalQueue = try labels(for: id, pricingRevisionID: first.priceRevisionID)
        XCTAssertNil(TagPricingContext.printingIssue(for: originalQueue[0], store: store))

        try store.prepareForPrinting([request(id, market: 99, manual: true)])
        XCTAssertEqual(store.record(for: id), first)
        XCTAssertNil(TagPricingContext.printingIssue(for: originalQueue[0], store: store))

        try store.prepareForPrinting([request(id, cents: 1_200, market: 12)])
        let second = try XCTUnwrap(store.record(for: id))
        XCTAssertNotEqual(second.priceRevisionID, first.priceRevisionID)
        XCTAssertNotNil(TagPricingContext.printingIssue(for: originalQueue[0], store: store))
        let changedQueue = try labels(for: id, cents: 1_200, pricingRevisionID: second.priceRevisionID)
        XCTAssertNil(TagPricingContext.printingIssue(for: changedQueue[0], store: store))

        try store.prepareForPrinting([request(id)])
        let current = try XCTUnwrap(store.record(for: id))
        XCTAssertNotEqual(current.priceRevisionID, first.priceRevisionID)
        XCTAssertNotEqual(current.priceRevisionID, second.priceRevisionID)
        XCTAssertNotNil(TagPricingContext.printingIssue(for: originalQueue[0], store: store),
                        "A return to the same numeric price must retain a distinct queue cycle")
        XCTAssertNotNil(TagPricingContext.printingIssue(for: changedQueue[0], store: store))
        let currentQueue = try labels(for: id, pricingRevisionID: current.priceRevisionID)
        XCTAssertNil(TagPricingContext.printingIssue(for: currentQueue[0], store: store))
        XCTAssertNil(current.lastPrintedTag)
    }

    func testPrintPreparationSavesExplicitExistingStickerConfirmationsInTheSameAtomicBinding() throws {
        let storage = TagApprovalTestStorage(), clock = TagApprovalTestClock(), store = store(storage, clock: clock)
        let unchanged = UUID(), changed = UUID(), alreadyPrinted = UUID(), added = UUID()
        try store.approve([request(unchanged, manual: true), request(changed), request(alreadyPrinted)])
        try store.markLabeled(ids: [alreadyPrinted])
        let oldUnchanged = try XCTUnwrap(store.record(for: unchanged))
        let oldPrinted = try XCTUnwrap(store.record(for: alreadyPrinted))
        let writes = storage.writes
        clock.date.addTimeInterval(90)

        try store.prepareForPrinting([request(unchanged, market: 100), request(changed, cents: 1_100, market: 11),
                                      request(alreadyPrinted, market: nil, manual: true), request(added, cents: 0, market: 0)],
                                     keepingExistingStickerIDs: [unchanged, changed, alreadyPrinted, added])

        XCTAssertEqual(storage.writes, writes + 1)
        var expected = oldUnchanged
        expected.lastPrintedTag = expected.approvedTag
        expected.lastPrintedAt = clock.date
        XCTAssertEqual(store.record(for: unchanged), expected,
                       "Explicit confirmation may update only printed history when the price is unchanged")
        XCTAssertEqual(store.record(for: alreadyPrinted), oldPrinted)
        XCTAssertEqual(store.record(for: changed)?.lastPrintedTag, .individual(1_100))
        XCTAssertEqual(store.record(for: changed)?.lastPrintedAt, clock.date)
        XCTAssertEqual(store.record(for: added)?.lastPrintedTag, .individual(0))
        XCTAssertTrue(store.records.allSatisfy { !$0.needsLabels })
        let records = store.records, bytes = storage.bytes, writesAfter = storage.writes
        clock.date.addTimeInterval(60)
        try store.prepareForPrinting([request(unchanged, market: nil)], keepingExistingStickerIDs: [unchanged])
        XCTAssertEqual(store.records, records)
        XCTAssertEqual(storage.bytes, bytes)
        XCTAssertEqual(storage.writes, writesAfter, "Confirming an already matching physical sticker is also a no-op")
    }

    func testPrintPreparationSaveFailurePublishesNoPartialBindingsOrStickerHistoryAndRequiresReload() throws {
        for failAfterPersist in [false, true] {
            let storage = TagApprovalTestStorage(), store = store(storage), existing = UUID(), added = UUID()
            try store.approve([request(existing)])
            let records = store.records, bytes = storage.bytes, writes = storage.writes
            storage.failWrite = true
            storage.failAfterPersist = failAfterPersist

            XCTAssertThrowsError(try store.prepareForPrinting([request(existing, cents: 1_200, market: 12, manual: true), request(added)],
                                                             keepingExistingStickerIDs: [existing])) {
                XCTAssertEqual($0 as? TagApprovalStoreFailure, .saveFailed)
            }
            XCTAssertEqual(store.records, records)
            XCTAssertNil(store.record(for: added))
            XCTAssertFalse(store.isLoaded)
            XCTAssertEqual(storage.writes, writes + 1)
            if !failAfterPersist { XCTAssertEqual(storage.bytes, bytes) }
            XCTAssertThrowsError(try store.prepareForPrinting([request(existing)])) {
                XCTAssertEqual($0 as? TagApprovalStoreFailure, .notLoaded)
            }
            storage.failWrite = false
            store.reload()
            XCTAssertTrue(store.isLoaded)
            if failAfterPersist {
                XCTAssertEqual(store.record(for: existing)?.approvedTag, .individual(1_200))
                XCTAssertEqual(store.record(for: existing)?.lastPrintedTag, .individual(1_200))
                XCTAssertEqual(store.record(for: existing)?.isManualOverride, true)
                XCTAssertNotNil(store.record(for: added))
            } else {
                XCTAssertEqual(store.records, records)
                XCTAssertNil(store.record(for: added))
            }
        }
    }

    func testPrintPreparationValidatesEntireSelectionIncludingIgnoredQuotesBeforeChangingAnything() throws {
        let storage = TagApprovalTestStorage(), store = store(storage), existing = UUID(), unselected = UUID()
        try store.approve([request(existing), request(unselected)])
        let records = store.records, bytes = storage.bytes, writes = storage.writes
        let invalid = [request(UUID(), cents: -100), request(UUID(), cents: 101),
            request(UUID(), cents: ShowBudgetMoney.maximumCents + 1), request(UUID(), market: -1),
            request(UUID(), market: Decimal.nan), request(UUID(), market: ShowBudgetMoney.decimal(ShowBudgetMoney.maximumCents) + 1),
            request(existing, market: Decimal.nan)]
        for bad in invalid {
            let first = bad.id == existing ? request(UUID()) : request(existing, cents: 1_200)
            XCTAssertThrowsError(try store.prepareForPrinting([first, bad])) {
                XCTAssertEqual($0 as? TagApprovalStoreFailure, .invalidApproval)
            }
            XCTAssertEqual(store.records, records)
            XCTAssertEqual(storage.bytes, bytes)
            XCTAssertEqual(storage.writes, writes)
        }
        XCTAssertThrowsError(try store.prepareForPrinting([request(existing), request(existing, cents: 1_100)])) {
            XCTAssertEqual($0 as? TagApprovalStoreFailure, .duplicateIdentity)
        }
        for keep in [Set([UUID()]), Set([unselected]), Set([existing, UUID()])] {
            XCTAssertThrowsError(try store.prepareForPrinting([request(existing, cents: 1_200)], keepingExistingStickerIDs: keep)) {
                XCTAssertEqual($0 as? TagApprovalStoreFailure, .invalidSelection)
            }
        }
        XCTAssertThrowsError(try store.prepareForPrinting([], keepingExistingStickerIDs: [existing])) {
            XCTAssertEqual($0 as? TagApprovalStoreFailure, .invalidSelection)
        }
        XCTAssertEqual(store.records, records)
        XCTAssertEqual(storage.bytes, bytes)
        XCTAssertEqual(storage.writes, writes)
        XCTAssertTrue(store.isLoaded)
    }

    func testPrintPreparationCannotBindOrSilentlyRepairAnUnavailableStore() throws {
        let storage = TagApprovalTestStorage(bytes: Data("broken".utf8)), store = store(storage)
        let bytes = storage.bytes
        XCTAssertFalse(store.isLoaded)
        for requests in [[], [request(UUID())]] {
            XCTAssertThrowsError(try store.prepareForPrinting(requests)) {
                XCTAssertEqual($0 as? TagApprovalStoreFailure, .notLoaded)
            }
        }
        XCTAssertEqual(storage.bytes, bytes)
        XCTAssertEqual(storage.writes, 0)
        XCTAssertTrue(store.records.isEmpty)
    }
}

@MainActor private final class TagApprovalTestClock {
    var date = Date(timeIntervalSince1970: 1_700_000_000)
}

@MainActor private final class TagApprovalTestStorage {
    var bytes: Data?
    var writes = 0
    var failRead = false
    var failWrite = false
    var failAfterPersist = false

    init(bytes: Data? = nil) { self.bytes = bytes }

    func read() throws -> Data? {
        if failRead { throw CocoaError(.fileReadUnknown) }
        return bytes
    }

    func write(_ data: Data) throws {
        writes += 1
        if failWrite && !failAfterPersist { throw CocoaError(.fileWriteUnknown) }
        bytes = data
        if failWrite { throw CocoaError(.fileWriteUnknown) }
    }
}
