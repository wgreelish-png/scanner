import XCTest
@testable import CardShowScanner

@MainActor final class InventoryLabelBatchTests: XCTestCase {
    private func store(now: @escaping TagApprovalStore.Clock = Date.init) -> TagApprovalStore {
        TagApprovalStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                         read: { _ in nil }, write: { _, _ in }, now: now)
    }

    private func item(_ index: Int, name: String = "Card", market: Decimal? = 10,
                      quantity: Int = 1, game: String = "Pokémon") -> ShowInventoryItem {
        let card = CardCandidate(identity: .init(game: game, productID: "p:42", printing: "Normal"),
            name: name, set: "Set", number: "42", marketPrice: market, confidence: 100, printings: ["Normal"])
        return ShowInventoryItem(id: UUID(uuidString: String(format: "20000000-0000-0000-0000-%012d", index))!,
                                 card: card, quantity: quantity)
    }

    private func approve(_ item: ShowInventoryItem, in store: TagApprovalStore,
                         tag: StickerPrice = .individual(1_000), baseline: Decimal? = 10,
                         manual: Bool = false, labeled: Bool = true) throws {
        try store.approve([.init(id: item.id, approvedTag: tag, currentMarket: baseline, isManualOverride: manual)])
        if labeled { try store.markLabeled(ids: [item.id]) }
    }

    private func scopedDrafts(_ mode: InventoryLabelBatchMode, ledger: ShowBudgetStore, source: ShowInventorySource.ID?,
                              approvals: TagApprovalStore, queue: [LabelQueueEntry] = []) -> [InventoryLabelDraft] {
        let inventory = ledger.availableInventory(forSource: source)
        let plan = InventoryLabelBatch.requirements(mode: mode, inventory: inventory, inventoryStore: ledger,
            sourceID: source, approvals: approvals, queueEntries: queue)
        return InventoryLabelBatch.drafts(mode: mode, inventory: inventory, store: approvals, scannedLabels: plan.scannedLabels,
            unprintedCopies: plan.unprintedCopies, changedCopies: plan.changedCopies)
    }

    func testSelectedLabelsQueueExactlyTheChosenCopiesAndKeepSplitLocationProofs() throws {
        let ledger = ShowBudgetStore(read: { _ in nil }, write: { _, _ in })
        let approvals = store(), listID = UUID()
        let display = ShowInventoryLocation.website(401)
        let scopes: Set<ShowInventoryLocation> = [.topLoaders, display]
        let source: ShowInventorySource.ID = .list(listID)
        let priced = item(1, name: "Split stock").card
        let blank = item(2, name: "Write-in stock", market: nil).card
        try ledger.addOwnedInventory(listID: listID, listName: "Selected stock", rows: [
            .init(card: priced, quantity: 200), .init(card: blank, quantity: 3, inventoryLocation: display)
        ])
        let pricedLot = try XCTUnwrap(ledger.inventory.first { $0.card == priced })
        let blankLot = try XCTUnwrap(ledger.inventory.first { $0.card == blank })
        try ledger.moveInventory(itemID: pricedLot.id, quantity: 100, from: .topLoaders, to: display)

        let topKey = ShowInventorySelectionKey(lotID: pricedLot.id, location: .topLoaders)
        let displayKey = ShowInventorySelectionKey(lotID: pricedLot.id, location: display)
        let blankKey = ShowInventorySelectionKey(lotID: blankLot.id, location: display)
        let selection = try SelectedInventoryLabelBatch(quantities: [topKey: 81, displayKey: 72, blankKey: 1],
            stock: ledger, sourceID: source, includedLocations: scopes)
        XCTAssertEqual(selection.copies(for: pricedLot.id), 153)
        XCTAssertEqual(selection.inventory.first { $0.id == pricedLot.id }?.quantity(in: display), 72)
        let originalStock = ledger.inventory
        XCTAssertNoThrow(try selection.validateCurrent(stock: ledger, includedLocations: scopes))
        try approve(pricedLot, in: approvals, labeled: false)
        let bases = selection.ordinaryPrintBases(stock: ledger, approvals: approvals, queueEntries: [])
        XCTAssertNotEqual(bases[topKey]?.id, bases[displayKey]?.id)
        let queued = try selection.inventory.flatMap { lot -> [LabelQueueEntry] in
            let draft = InventoryLabelBatch.draft(for: lot, mode: .custom, marketQuotes: [:], store: approvals)
            let raster = LabelRaster(width: draft.paperSize.headDots, height: draft.paperSize.feedDots,
                                     data: Data(repeating: 0x80, count: 12 * draft.paperSize.feedDots))
            return try selection.queueEntries(for: draft, raster: raster,
                pricingRevisionID: approvals.record(for: lot.id)?.priceRevisionID, bases: bases)
        }
        let savedQueue = try JSONDecoder().decode([LabelQueueEntry].self, from: JSONEncoder().encode(queued))
        XCTAssertEqual(savedQueue.count, 154)
        let groups = Dictionary(grouping: savedQueue, by: { $0.stockLocation })
        XCTAssertEqual(groups[.topLoaders]?.map(\.copyNumber), Array(1...81))
        XCTAssertEqual(groups[display]?.filter { $0.inventoryID == pricedLot.id }.map(\.copyNumber), Array(1...72))
        XCTAssertEqual(groups[display]?.first { $0.inventoryID == blankLot.id }?.blankPrice, true)
        XCTAssertTrue(savedQueue.allSatisfy { $0.inventorySourceID == source })
        XCTAssertEqual(savedQueue.first { $0.stockLocation == .topLoaders }?.inventorySourceQuantity, 100)
        XCTAssertEqual(savedQueue.first { $0.inventoryID == blankLot.id }?.inventorySourceQuantity, 3)
        XCTAssertEqual(ledger.inventory, originalStock)

        let topCompleted = savedQueue.map { entry -> LabelQueueEntry in
            var copy = entry
            if copy.stockLocation == .topLoaders { copy.state = .completed }
            return copy
        }
        let left = approvals.ordinaryLabelCoverage(in: ledger, scopeID: source, scopedQuantities: [pricedLot.id: 100],
            queueEntries: topCompleted, location: .topLoaders)
        let right = approvals.ordinaryLabelCoverage(in: ledger, scopeID: source, scopedQuantities: [pricedLot.id: 100],
            queueEntries: topCompleted, location: display)
        XCTAssertEqual(left[pricedLot.id]?.currentPrice, 81)
        XCTAssertEqual(right[pricedLot.id]?.currentPrice, 0)
    }

    func testSelectedLabelSnapshotRejectsOtherSourcesAndRestockedCopies() throws {
        let ledger = ShowBudgetStore(read: { _ in nil }, write: { _, _ in })
        let listID = UUID()
        let source = ShowInventorySource.ID.list(listID)
        let location = ShowInventoryLocation.website(402)
        try ledger.addOwnedInventory(listID: listID, listName: "Owned", rows: [.init(card: item(1).card, quantity: 2)], location: location)
        let lotID = try XCTUnwrap(ledger.inventory.first?.id)
        let key = ShowInventorySelectionKey(lotID: lotID, location: location)
        XCTAssertThrowsError(try SelectedInventoryLabelBatch(quantities: [key: 1], stock: ledger,
            sourceID: .list(UUID()), includedLocations: [location]))
        XCTAssertThrowsError(try SelectedInventoryLabelBatch(quantities: [key: 101], stock: ledger,
            sourceID: source, includedLocations: [location])) {
            XCTAssertEqual($0 as? SelectedInventoryLabelFailure, .tooManyCopies)
        }
        let expectedVersions = [key: ledger.labelStockVersion(for: lotID, location: location).index]
        let selected = try SelectedInventoryLabelBatch(quantities: [key: 1], stock: ledger,
            sourceID: source, includedLocations: [location], expectedStockVersions: expectedVersions)
        XCTAssertThrowsError(try selected.validateCurrent(stock: ledger, includedLocations: []))
        try ledger.moveInventory(itemID: lotID, quantity: 1, from: location, to: .binder)
        try ledger.moveInventory(itemID: lotID, quantity: 1, from: .binder, to: location)
        XCTAssertEqual(ledger.availableInventoryQuantity(forLotID: lotID, source: source, location: location), 2)
        XCTAssertThrowsError(try selected.validateCurrent(stock: ledger, includedLocations: [location])) {
            XCTAssertEqual($0 as? SelectedInventoryLabelFailure, .changed)
        }
        XCTAssertThrowsError(try SelectedInventoryLabelBatch(quantities: [key: 1], stock: ledger, sourceID: source,
            includedLocations: [location], expectedStockVersions: expectedVersions)) {
            XCTAssertEqual($0 as? SelectedInventoryLabelFailure, .changed)
        }
    }

    func testSelectedInventoryKeepsInterleavedDestinationsAndDuplicateScansAcrossResume() throws {
        var bytes: Data?
        let ledger = ShowBudgetStore(read: { _ in bytes }, write: { data, _ in bytes = data })
        let list = UUID()
        let first = item(1, name: "Zubat").card
        let second = item(2, name: "Alakazam").card
        let initial = [ShowIncomingCard(card: first, quantity: 2, inventoryLocation: .topLoaders),
                       ShowIncomingCard(card: second, quantity: 1, inventoryLocation: .binder)]
        try ledger.addOwnedInventory(listID: list, listName: "Intake", rows: initial)
        try ledger.addOwnedInventory(listID: list, listName: "Intake",
            rows: initial + [ShowIncomingCard(card: first, inventoryLocation: .topLoaders)])
        ledger.reload()
        XCTAssertTrue(ledger.isLoaded)
        let source = ShowInventorySource.ID.list(list)
        let available = ledger.availableInventory(forSource: source)
        XCTAssertEqual(available.map(\.card), [first, second, first])
        let selection = Dictionary(uniqueKeysWithValues: try available.reversed().map { lot in
            let key = ShowInventorySelectionKey(lotID: lot.id, location: try XCTUnwrap(lot.allocatedLocations.first))
            return (key, lot.quantity)
        })
        let batch = try SelectedInventoryLabelBatch(quantities: selection, stock: ledger, sourceID: source,
            includedLocations: [.binder, .topLoaders])
        XCTAssertEqual(batch.inventory.map(\.id), available.map(\.id))
        XCTAssertEqual(batch.inventory.map(\.quantity), [2, 1, 1])
        XCTAssertEqual(Set(batch.inventory.map(\.id)).count, 3)
    }

    func testRecountInterleavesCopiesOfOneRetainedLotAndKeepsOnlyMismatchedScansInPlace() throws {
        let ledger = ShowBudgetStore(read: { _ in nil }, write: { _, _ in })
        let approvals = store(), list = UUID()
        let a = item(1, name: "Zubat").card
        var b = item(2, name: "Alakazam").card
        b.identity.productID = "p:43"
        try ledger.addOwnedInventory(listID: UUID(), listName: "Before", rows: [
            .init(card: b), .init(card: a, quantity: 2)
        ])
        let oldLots = ledger.inventory.map(\.id)
        let scans = [ShowIncomingCard(card: a), ShowIncomingCard(card: b), ShowIncomingCard(card: a)]
        try ledger.replaceWithOwnedCount(scans, expectedInventory: ledger.inventory, expectedRescanID: nil,
            tagCheck: .init(readings: [scans[0].id: .detected(.individual(1_000)),
                                       scans[1].id: .detected(.individual(500)),
                                       scans[2].id: .detected(.individual(500))], approvedTags: [:]),
            sourceListID: list)
        XCTAssertEqual(ledger.inventory.map(\.id), oldLots)
        let source = ShowInventorySource.ID.list(list)
        let stock = ledger.availableInventory(forSource: source)
        let drafts = InventoryLabelBatch.drafts(mode: .all, inventory: stock, store: approvals)
        let plan = InventoryLabelScanOrder(stock: ledger, sourceID: source, locations: [.topLoaders], mode: .all)
        let runs = plan.runs(drafts, copies: { $0.copies })
        XCTAssertEqual(plan.orderedInventory(stock).map(\.card.name), ["Zubat", "Alakazam"])
        XCTAssertEqual(runs.map(\.draft.cardName), ["Zubat", "Alakazam", "Zubat"])
        XCTAssertEqual(runs.map(\.count), [1, 1, 1])
        let entries = try drafts.flatMap { draft -> [LabelQueueEntry] in
            let raster = try InventoryLabelRenderer.renderRaster(draft)
            return try (1...draft.copies).map { try LabelQueueEntry(draft: draft, raster: raster, copyNumber: $0) }
        }
        let ordered = LabelPrintOrder.scanOrder.prepare(try plan.entries(entries, runs: runs))
        XCTAssertEqual(ordered.map(\.cardName), runs.map(\.draft.cardName))
        XCTAssertEqual(ordered.map(\.copyNumber), [1, 1, 2])
        XCTAssertEqual(Set(ordered.map(\.id)), Set(entries.map(\.id)))
        let printed = ordered.map { entry -> LabelQueueEntry in
            var confirmed = entry
            confirmed.state = .completed
            return confirmed
        }
        let receipt = try XCTUnwrap(LabelPrintReceipt(id: UUID(), entries: printed, requestedIDs: Set(entries.map(\.id))))
        XCTAssertEqual(receipt.confirmed.map(\.id), ordered.map(\.id))
        let requirements = InventoryLabelBatch.requirements(mode: .priceChanged, inventory: stock, inventoryStore: ledger,
            sourceID: source, approvals: approvals, queueEntries: [])
        let changed = InventoryLabelBatch.drafts(mode: .priceChanged, inventory: stock, store: approvals,
            scannedLabels: requirements.scannedLabels, changedCopies: requirements.changedCopies)
        let replacements = InventoryLabelScanOrder(stock: ledger, sourceID: nil, locations: [.topLoaders],
            mode: .priceChanged, scannedLabels: requirements.scannedLabels)
        XCTAssertEqual(replacements.runs(changed, copies: { $0.copies }).map(\.draft.cardName), ["Alakazam", "Zubat"])
    }

    func testRemovingFirstIdenticalScanDoesNotMoveLaterCopyAheadOfInterveningCards() throws {
        let ledger = ShowBudgetStore(read: { _ in nil }, write: { _, _ in })
        let repeated = item(1, name: "Zubat").card
        var middle = item(2, name: "Alakazam").card
        middle.identity.productID = "p:43"
        try ledger.replaceWithOwnedCount([.init(card: repeated), .init(card: middle), .init(card: repeated)],
            expectedInventory: [], expectedRescanID: nil, tagCheck: .init(readings: [:], approvedTags: [:]))
        let first = try XCTUnwrap(ledger.inventory.first)
        let key = ShowInventorySelectionKey(lotID: first.id, location: .topLoaders)
        try ledger.deleteInventory([key: 1], expectedAvailable: [key: 1], operationID: UUID())
        let plan = InventoryLabelScanOrder(stock: ledger, sourceID: nil, locations: [.topLoaders], mode: .all)
        let visible = ledger.availableInventory(forSource: nil)
        XCTAssertEqual(plan.orderedInventory(visible).map(\.card.name), ["Alakazam", "Zubat"])
    }

    func testBinderCountWithoutTagReadsKeepsSurvivingDuplicatesAndResumeInScanOrder() throws {
        var data: Data?
        let ledger = ShowBudgetStore(read: { _ in data }, write: { bytes, _ in data = bytes })
        let list = UUID(), repeated = item(1, name: "Zubat").card
        var middle = item(2, name: "Alakazam").card
        middle.identity.productID = "p:43"
        try ledger.replaceWithOwnedCount([.init(card: repeated), .init(card: middle), .init(card: repeated)],
            expectedInventory: [], expectedRescanID: nil, tagCheck: nil, sourceListID: list, location: .binder)
        let original = ledger.inventory.map(\.id)
        let first = ShowInventorySelectionKey(lotID: try XCTUnwrap(original.first), location: .binder)
        try ledger.deleteInventory([first: 1], expectedAvailable: [first: 1], operationID: UUID())
        try ledger.addOwnedInventory(listID: list, listName: "Resumed binder", rows: [.init(card: repeated)],
            source: .showScan, location: .binder)
        let appended = try XCTUnwrap(ledger.inventory.last?.id)
        ledger.reload()
        XCTAssertTrue(ledger.isLoaded)
        XCTAssertNil(ledger.book.rescanTagReport(in: .binder))
        let expected = Array(original.dropFirst()) + [appended]
        let sources: [ShowInventorySource.ID?] = [nil, .list(list)]
        for source in sources {
            let visible = ledger.availableInventory(forSource: source, location: .binder)
            let order = InventoryLabelScanOrder(stock: ledger, sourceID: source, locations: [.binder], mode: .all)
            XCTAssertEqual(order.orderedInventory(visible).map(\.id), expected)
            let drafts = InventoryLabelBatch.drafts(mode: .all, inventory: visible, store: store())
            let runs = order.runs(drafts, copies: { $0.copies })
            XCTAssertEqual(runs.map(\.draft.id), expected)
            XCTAssertEqual(runs.map(\.count), [1, 1, 1])
        }
    }

    func testAllUsesAvailableStockQuantitiesInSourceOrderWithoutChangingSource() {
        let store = store(), first = item(1, quantity: 3), second = item(2, quantity: 4)
        let later = item(3, name: "Zubat", quantity: 101), soldOut = item(4, quantity: 0)
        let source = [later, second, soldOut, first]
        XCTAssertEqual(InventoryLabelBatch.selectedIDs(mode: .all, inventory: source, store: store),
                       Set([first.id, second.id, later.id]))
        let drafts = InventoryLabelBatch.drafts(mode: .all, inventory: source, store: store)
        XCTAssertEqual(drafts.map(\.id), [later.id, second.id, first.id])
        XCTAssertEqual(drafts.map(\.copies), [101, 4, 3], "Oversized quantities must reach the existing validation unchanged")
        XCTAssertEqual(source, [later, second, soldOut, first])
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertTrue(InventoryLabelBatch.selectedIDs(mode: .custom, inventory: source, store: store).isEmpty)
        XCTAssertTrue(InventoryLabelBatch.drafts(mode: .custom, inventory: source, store: store).isEmpty)
    }

    func testPrintAllUsesOnlyTheFilteredGameAndRetainsEveryAvailableCopyAndWriteInPrice() throws {
        let store = store()
        let known = item(1, name: "English A", quantity: 2, game: "Pokemon")
        let missing = item(2, name: "English B", market: nil, quantity: 3)
        let zero = item(3, name: "English C", market: 0, quantity: 4)
        let soldOut = item(4, name: "English sold out", quantity: 0)
        let yugioh = item(5, quantity: 5, game: "Yu-Gi-Oh!")
        let magic = item(6, quantity: 6, game: "Magic: The Gathering")
        let japanese = item(7, quantity: 7, game: "Pokemon Japan")
        let source = [yugioh, zero, soldOut, japanese, known, magic, missing], original = source
        let filtered = InventoryGameFilter.filtered(source, game: "Pokemon TCG")
        XCTAssertEqual(InventoryLabelBatch.selectedIDs(mode: .all, inventory: filtered, store: store),
                       Set([known.id, missing.id, zero.id]))
        let drafts = InventoryLabelBatch.drafts(mode: .all, inventory: filtered, store: store)
        XCTAssertEqual(drafts.map(\.id), [zero.id, known.id, missing.id])
        XCTAssertEqual(drafts.map(\.copies), [4, 2, 3])
        XCTAssertEqual(drafts.reduce(0) { $0 + $1.copies }, 9)
        XCTAssertTrue(try XCTUnwrap(drafts.first { $0.id == missing.id }).isBlankPrice)
        XCTAssertTrue(try XCTUnwrap(drafts.first { $0.id == zero.id }).isBlankPrice)
        XCTAssertEqual(source, original)
        XCTAssertTrue(store.records.isEmpty)
    }

    func testPriceChangedSelectionCannotEscapeTheFilteredGameOrRepriceItsSavedStickers() throws {
        let store = store()
        let unchanged = item(1, name: "YGO A", quantity: 2, game: "Yu-Gi-Oh!")
        let unprinted = item(2, name: "YGO B", quantity: 3, game: "YuGiOh")
        let changed = item(3, name: "YGO C", quantity: 2, game: "Yu-Gi-Oh")
        let missing = item(4, name: "YGO D", market: nil, quantity: 4, game: "Yu-Gi-Oh!")
        let soldOut = item(5, quantity: 0, game: "YuGiOh")
        let pokemon = item(6, quantity: 5)
        let magic = item(7, quantity: 6, game: "MTG")
        let japanese = item(8, quantity: 7, game: "Pokémon Japan")
        try approve(unchanged, in: store)
        try approve(unprinted, in: store, labeled: false)
        try approve(changed, in: store)
        try store.approve([.init(id: changed.id, approvedTag: .individual(1_200), currentMarket: 12)])
        let records = store.records
        let source = [pokemon, changed, magic, unchanged, missing, japanese, unprinted, soldOut], original = source
        let filtered = InventoryGameFilter.filtered(source, game: "Yu-Gi-Oh!")
        XCTAssertEqual(InventoryLabelBatch.selectedIDs(mode: .priceChanged, inventory: filtered, store: store),
                       Set([unprinted.id, changed.id, missing.id]))
        let drafts = InventoryLabelBatch.drafts(mode: .priceChanged, inventory: filtered, store: store)
        XCTAssertEqual(drafts.map(\.id), [changed.id, missing.id, unprinted.id])
        XCTAssertEqual(drafts.map(\.copies), [2, 4, 3])
        XCTAssertEqual(drafts.first { $0.id == changed.id }?.tag, .individual(1_200))
        XCTAssertTrue(try XCTUnwrap(drafts.first { $0.id == missing.id }).isBlankPrice)
        XCTAssertEqual(store.records, records)
        XCTAssertEqual(source, original)
    }

    func testSplitLotKeepsIndependentPriceTagEvidenceAndCopiesAcrossBasketRescans() throws {
        var saved: Data?
        let ledger = ShowBudgetStore(read: { _ in saved }, write: { data, _ in saved = data })
        let approvals = store(), original = item(1, market: 5, quantity: 3).card, listID = UUID()
        try ledger.addOwnedInventory(listID: listID, listName: "Mixed storage",
            rows: [.init(card: original, quantity: 3)])
        let lot = try XCTUnwrap(ledger.inventory.first)
        try ledger.moveInventory(itemID: lot.id, quantity: 1, from: .topLoaders, to: .binder)
        let binderVersion = ledger.labelStockVersion(for: lot.id, location: .binder).index
        let top = (0..<2).map { _ in ShowIncomingCard(card: original) }
        try ledger.replaceWithOwnedCount(top, expectedInventory: ledger.inventory(in: .topLoaders), expectedRescanID: nil,
            tagCheck: .init(readings: Dictionary(uniqueKeysWithValues: top.map {
                ($0.id, ScannerPriceTagReading.detected(.individual(200)))
            }), approvedTags: [:]), location: .topLoaders)
        XCTAssertEqual(ledger.labelStockVersion(for: lot.id, location: .binder).index, binderVersion)
        let topID = try XCTUnwrap(ledger.lastInventoryRescanID(in: .topLoaders))
        let binder = ShowIncomingCard(card: original)
        try ledger.replaceWithOwnedCount([binder], expectedInventory: ledger.inventory(in: .binder), expectedRescanID: nil,
            tagCheck: .init(readings: [binder.id: .detected(.individual(500))], approvedTags: [:]), location: .binder)
        let binderID = try XCTUnwrap(ledger.lastInventoryRescanID(in: .binder))
        try ledger.replaceWithOwnedCount([binder], expectedInventory: ledger.inventory(in: .binder), expectedRescanID: binderID,
            location: .binder)
        ledger.reload()
        XCTAssertTrue(ledger.isLoaded)
        XCTAssertEqual(ledger.lastInventoryRescanID(in: .topLoaders), topID)
        XCTAssertEqual(ledger.inventoryTagResults(in: .topLoaders).map(\.operationID), [topID])
        XCTAssertEqual(ledger.inventoryTagResults(in: .binder).map(\.operationID), [binderID])
        XCTAssertTrue(ledger.latestInventoryTagResults(in: .binder).isEmpty)

        let topStock = ledger.availableInventory(forSource: .list(listID), location: .topLoaders)
        let binderStock = ledger.availableInventory(forSource: .list(listID), location: .binder)
        XCTAssertEqual(topStock.map(\.quantity), [2])
        XCTAssertEqual(binderStock.map(\.quantity), [1])
        let topRequirements = InventoryLabelBatch.requirements(mode: .priceChanged, inventory: topStock,
            inventoryStore: ledger, sourceID: .list(listID), inventoryLocation: .topLoaders, approvals: approvals, queueEntries: [])
        let binderRequirements = InventoryLabelBatch.requirements(mode: .priceChanged, inventory: binderStock,
            inventoryStore: ledger, sourceID: .list(listID), inventoryLocation: .binder, approvals: approvals, queueEntries: [])
        XCTAssertEqual(InventoryLabelBatch.drafts(mode: .priceChanged, inventory: topStock, store: approvals,
            scannedLabels: topRequirements.scannedLabels, changedCopies: topRequirements.changedCopies).map(\.copies), [2])
        XCTAssertTrue(InventoryLabelBatch.drafts(mode: .priceChanged, inventory: binderStock, store: approvals,
            scannedLabels: binderRequirements.scannedLabels, changedCopies: binderRequirements.changedCopies).isEmpty)
        XCTAssertEqual(InventoryLabelBatch.drafts(mode: .all, inventory: binderStock, store: approvals).map(\.copies), [1])
    }

    func testSearchRequiresVisiblePhysicalCopiesEvenWithAnEmptyResultOrRepeatedSKU() {
        let a = item(1, name: "Bulbasaur", quantity: 2)
        let b = item(2, name: "Squirtle")
        let duplicate = item(3, name: a.card.name, quantity: 3)
        let stock = [a, b, duplicate]
        let drafts = InventoryLabelBatch.drafts(mode: .all, inventory: stock, store: store())
        func selection(_ query: String, _ selected: [InventoryLabelDraft]) -> LabelBatchSelection {
            let visible = Set(stock.filter { LabelBatchSelection.matches($0.card, search: query) }.map(\.id))
            return LabelBatchSelection(drafts: selected, visibleIDs: visible, copies: { $0.copies })
        }
        XCTAssertTrue(selection("", drafts).canSubmit)
        XCTAssertEqual(selection("    ", drafts).totalCopies, 6)
        let partial = selection(" sQuIrTLE ", drafts)
        XCTAssertEqual(partial.visibleCopies, 1)
        XCTAssertEqual(partial.hiddenCopies, 5)
        XCTAssertFalse(partial.canSubmit)
        XCTAssertFalse(selection("absent", drafts).canSubmit)
        XCTAssertFalse(selection("absent", []).canSubmit)
        let onlyMatches = drafts.filter { $0.id == b.id }
        XCTAssertTrue(selection("squirtle", onlyMatches).canSubmit)
        XCTAssertEqual(selection("bulbasaur", drafts).visibleCopies, 5)
        XCTAssertTrue(selection("near mint", drafts).canSubmit)
        XCTAssertTrue(selection("NM", drafts).canSubmit)
        XCTAssertTrue(selection("42", drafts).canSubmit)
        XCTAssertTrue(selection("Pokémon", drafts).canSubmit)
    }

    func testChangedOnlyExcludesMissingEvenWhenOnlySomeCopiesHaveASticker() {
        let item = item(1, name: "Mixed", quantity: 8)
        let approvals = store()
        // Three current, two obsolete and three unprinted copies.
        let ids = [item.id: 3]
        func copies(_ mode: InventoryLabelBatchMode) -> Int {
            InventoryLabelBatch.selectedCopies(mode: mode, inventory: [item], store: approvals, scannedLabels: [:],
                unprintedCopies: ids, changedCopies: [item.id: 5])[item.id] ?? 0
        }
        XCTAssertEqual(copies(.unprinted), 3)
        XCTAssertEqual(copies(.changedOnly), 2)
        XCTAssertEqual(copies(.priceChanged), 5)
        XCTAssertEqual(copies(.all), 8)
        XCTAssertEqual(copies(.custom), 0)
        XCTAssertTrue(InventoryLabelBatch.drafts(mode: .changedOnly, inventory: [item], store: approvals).isEmpty)
    }

    func testScopedUnprintedAndPriceChangedUseDifferentCopiesWithoutChangingSavedStock() throws {
        var saved: Data?
        let ledger = ShowBudgetStore(read: { _ in saved }, write: { data, _ in saved = data })
        let approvals = store(), source = UUID(), anotherSource = UUID()
        let fresh = ShowIncomingCard(card: item(1, name: "Fresh").card, quantity: 3)
        let approvedOnly = ShowIncomingCard(card: item(2, name: "Approved only").card, quantity: 2)
        let changed = ShowIncomingCard(card: item(3, name: "Changed").card, quantity: 4)
        let unchanged = ShowIncomingCard(card: item(4, name: "Unchanged").card)
        let outside = ShowIncomingCard(card: fresh.card, quantity: 8)
        // Older owned-list receipts have no scanner source discriminator.
        try ledger.addOwnedInventory(listID: source, listName: "Older saved list", rows: [fresh, approvedOnly, changed, unchanged])
        try ledger.addOwnedInventory(listID: anotherSource, listName: "Other list", rows: [outside], source: .showScan)
        let inventory = ledger.availableInventory(forSource: .list(source))
        let freshLot = try XCTUnwrap(inventory.first { $0.card == fresh.card })
        let approvedLot = try XCTUnwrap(inventory.first { $0.card == approvedOnly.card })
        let changedLot = try XCTUnwrap(inventory.first { $0.card == changed.card })
        let unchangedLot = try XCTUnwrap(inventory.first { $0.card == unchanged.card })
        let outsideLot = try XCTUnwrap(ledger.availableInventory(forSource: .list(anotherSource)).first)
        try approve(approvedLot, in: approvals, labeled: false)
        try approve(unchangedLot, in: approvals)
        try approve(changedLot, in: approvals)
        try approvals.approve([.init(id: changedLot.id, approvedTag: .individual(1_200), currentMarket: 12)])
        let originalBook = ledger.book, originalDisk = saved, originalApprovals = approvals.records

        @MainActor func copies(_ mode: InventoryLabelBatchMode, in source: ShowInventorySource.ID?) -> [UUID: Int] {
            Dictionary(uniqueKeysWithValues: scopedDrafts(mode, ledger: ledger, source: source, approvals: approvals)
                .map { ($0.id, $0.copies) })
        }

        XCTAssertEqual(copies(.unprinted, in: .list(source)), [freshLot.id: 3, approvedLot.id: 2])
        XCTAssertEqual(copies(.priceChanged, in: .list(source)), [freshLot.id: 3, approvedLot.id: 2, changedLot.id: 4])
        XCTAssertEqual(copies(.changedOnly, in: .list(source)), [changedLot.id: 4])
        XCTAssertTrue(copies(.changedOnly, in: .list(anotherSource)).isEmpty)
        XCTAssertEqual(copies(.all, in: .list(source)), [freshLot.id: 3, approvedLot.id: 2, changedLot.id: 4, unchangedLot.id: 1])
        XCTAssertEqual(copies(.priceChanged, in: nil),
            [freshLot.id: 3, approvedLot.id: 2, changedLot.id: 4, outsideLot.id: 8])
        XCTAssertTrue(copies(.all, in: .list(UUID())).isEmpty)
        XCTAssertEqual(ledger.book, originalBook)
        XCTAssertEqual(saved, originalDisk)
        XCTAssertEqual(approvals.records, originalApprovals)
    }

    func testOrdinaryPartialPrintConfirmationLeavesUnselectedCopiesEligibleAcrossReload() throws {
        var ledgerBytes: Data?
        var approvalBytes: Data?
        let ledger = ShowBudgetStore(read: { _ in ledgerBytes }, write: { data, _ in ledgerBytes = data })
        let approvals = TagApprovalStore(read: { _ in approvalBytes }, write: { data, _ in approvalBytes = data })
        let source = UUID(), outside = UUID()
        let card = item(1, name: "Shared per-copy fixture").card
        try ledger.addOwnedInventory(listID: source, listName: "Print two", rows: [.init(card: card, quantity: 4)], source: .showScan)
        try ledger.addOwnedInventory(listID: outside, listName: "Leave alone", rows: [.init(card: card, quantity: 2)], source: .showScan)
        let scope = ShowInventorySource.ID.list(source)
        let stock = ledger.availableInventory(forSource: nil)
        let scoped = ledger.availableInventory(forSource: scope)
        let lot = try XCTUnwrap(scoped.first)
        let otherLot = try XCTUnwrap(ledger.availableInventory(forSource: .list(outside)).first)
        let originalBook = ledger.book, originalDisk = ledgerBytes
        let fullPreview = scopedDrafts(.unprinted, ledger: ledger, source: scope, approvals: approvals)
        XCTAssertEqual(fullPreview.map(\.copies), [4])
        var selected = try XCTUnwrap(fullPreview.first)
        selected.copies = 2
        let tag = try XCTUnwrap(selected.tag)
        let raster = try InventoryLabelRenderer.renderRaster(selected)
        let scopedQuantities = [lot.id: lot.quantity]
        try approvals.prepareForPrinting([.init(id: lot.id, approvedTag: tag, currentMarket: selected.marketValue)])
        let approval = try XCTUnwrap(approvals.record(for: lot.id))
        let basis = try XCTUnwrap(approvals.ordinaryPrintBases(in: ledger, scopeID: scope,
            scopedQuantities: scopedQuantities, mode: .unprinted, queueEntries: [])[lot.id])
        var batch = try (1...selected.copies).map { copy in
            try LabelQueueEntry(draft: selected, raster: raster, copyNumber: copy, pricingRevisionID: approval.priceRevisionID,
                ordinaryPrint: basis)
        }
        let empty = approvals.ordinaryLabelCoverage(in: ledger, scopeID: scope, scopedQuantities: scopedQuantities)
        XCTAssertEqual(empty[lot.id]?.printed ?? 0, 0)
        XCTAssertTrue(batch.allSatisfy { $0.inventoryID == lot.id })

        batch[0].state = .completed
        try approvals.observeCompletedQueue(batch, stock: ledger)
        let firstProof = approvalBytes
        try approvals.observeCompletedQueue(batch, stock: ledger)
        XCTAssertEqual(approvalBytes, firstProof)
        approvals.reload()
        let partial = approvals.ordinaryLabelCoverage(in: ledger, scopeID: scope, scopedQuantities: scopedQuantities)
        XCTAssertEqual(partial[lot.id]?.printed, 1)
        XCTAssertEqual(partial[lot.id]?.currentPrice, 1)
        XCTAssertEqual(scopedDrafts(.unprinted, ledger: ledger, source: scope, approvals: approvals, queue: batch).map(\.copies), [3])

        batch[1].state = .completed
        try approvals.observeCompletedQueue(batch, stock: ledger)
        approvals.reload()
        let scopedCoverage = approvals.ordinaryLabelCoverage(in: ledger, scopeID: scope, scopedQuantities: scopedQuantities)
        XCTAssertEqual(scopedCoverage[lot.id]?.printed, 2)
        XCTAssertEqual(scopedCoverage[lot.id]?.currentPrice, 2)
        XCTAssertNil(approvals.record(for: lot.id)?.lastPrintedTag, "A selected subset cannot certify an entire lot")
        let globalCoverage = approvals.ordinaryLabelCoverage(in: ledger, scopeID: nil,
            scopedQuantities: Dictionary(uniqueKeysWithValues: stock.map { ($0.id, $0.quantity) }))
        XCTAssertEqual(globalCoverage[lot.id]?.printed, 2)
        XCTAssertEqual(globalCoverage[otherLot.id]?.printed ?? 0, 0)
        XCTAssertEqual(scopedDrafts(.unprinted, ledger: ledger, source: scope, approvals: approvals).map(\.copies), [2])
        XCTAssertEqual(scopedDrafts(.priceChanged, ledger: ledger, source: scope, approvals: approvals).map(\.copies), [2])
        XCTAssertNil(approvals.record(for: otherLot.id))
        XCTAssertEqual(ledger.book, originalBook)
        XCTAssertEqual(ledgerBytes, originalDisk)

        let show = try ledger.create(name: "Copy attribution", startingCents: 30_000)
        let sale = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: lot.id, quantity: 1)], saleReceivedCents: 1_000), showID: show)
        XCTAssertEqual(scopedDrafts(.unprinted, ledger: ledger, source: scope, approvals: approvals).map(\.copies), [3])
        try ledger.undoTransaction(sale.id)
        XCTAssertEqual(scopedDrafts(.unprinted, ledger: ledger, source: scope, approvals: approvals).map(\.copies), [4])
    }

    func testPriceChangedIncludesNewUnprintedAndSavedStickerChangesWithoutMarketRepricing() throws {
        let store = store(), unchanged = item(1), new = item(2), unprinted = item(3)
        let below = item(4, market: Decimal(string: "10.99")), increase = item(5, market: 11, quantity: 3)
        let decrease = item(6, market: Decimal(string: "9.50")), changed = item(7, market: 9, quantity: 3)
        try approve(unchanged, in: store)
        try approve(unprinted, in: store, labeled: false)
        for card in [below, increase, decrease, changed] { try approve(card, in: store) }
        try store.approve([.init(id: changed.id, approvedTag: .individual(1_200), currentMarket: 12)])
        let records = store.records
        let source = [unchanged, new, unprinted, below, increase, decrease, changed], original = source
        XCTAssertEqual(InventoryLabelBatch.selectedIDs(mode: .priceChanged, inventory: source, store: store),
                       Set([new.id, unprinted.id, changed.id]))
        let drafts = InventoryLabelBatch.drafts(mode: .priceChanged, inventory: source, store: store)
        XCTAssertEqual(drafts.first { $0.id == changed.id }?.priceCents, 1_200)
        XCTAssertEqual(drafts.first { $0.id == changed.id }?.copies, 3)
        XCTAssertEqual(drafts.first { $0.id == new.id }?.priceCents, 1_000)
        XCTAssertEqual(store.records, records, "Preparing labels cannot update pricing or its baseline")
        XCTAssertEqual(source, original)
    }

    func testHigherStoredStickerDoesNotCreatePrintWorkFromMarketDifference() throws {
        let store = store(), card = item(1, market: 10)
        try approve(card, in: store, tag: .individual(1_100), baseline: 10)
        let records = store.records
        let drafts = InventoryLabelBatch.drafts(mode: .priceChanged, inventory: [card], store: store)
        XCTAssertTrue(drafts.isEmpty)
        for mode in InventoryLabelBatchMode.allCases {
            XCTAssertEqual(InventoryLabelBatch.draft(for: card, mode: mode, store: store).priceCents, 1_100)
        }
        XCTAssertEqual(store.records, records)
    }

    func testPriceChangedReplacesOnlyOutOfRangeCopiesAndUsesTheScannedMarketQuote() throws {
        let approvals = store(), kept = item(1), mixed = item(2, market: 90, quantity: 4)
        try approve(mixed, in: approvals, tag: .individual(700), manual: true)
        let scanTime = Date().addingTimeInterval(60), scanID = UUID()
        let withinOne = try XCTUnwrap(ShowMarketStickerRead(reading: .detected(.individual(400)), marketPrice: 5))
        let mismatch = try XCTUnwrap(ShowMarketStickerRead(reading: .detected(.individual(700)), marketPrice: 5))
        let keptRow = ShowRescanTagRow.marketResult(inventoryID: kept.id, quantity: 1, reads: [withinOne])
        let mixedRow = ShowRescanTagRow.marketResult(inventoryID: mixed.id, quantity: 4, reads: [withinOne, mismatch, mismatch])
        let results = [keptRow, mixedRow].map { ShowInventoryTagResult(operationID: scanID, recordedAt: scanTime, row: $0) }
        let plan = InventoryLabelBatch.scannedLabels(inventory: [kept, mixed], results: results,
            approvals: approvals, queueEntries: [])
        let drafts = InventoryLabelBatch.drafts(mode: .priceChanged, inventory: [kept, mixed], store: approvals, scannedLabels: plan)
        XCTAssertEqual(drafts.map(\.id), [mixed.id])
        XCTAssertEqual(drafts.map(\.copies), [2])
        XCTAssertEqual(drafts[0].tag, .individual(500), "Neither the old market quote nor the known inaccurate override sets the default")
        let changesOnly = InventoryLabelBatch.drafts(mode: .changedOnly, inventory: [kept, mixed], store: approvals,
            scannedLabels: plan, unprintedCopies: [mixed.id: 1])
        XCTAssertEqual(changesOnly.map(\.id), [mixed.id])
        XCTAssertEqual(changesOnly.map(\.copies), [2], "Missing copies must not be subtracted from scan mismatches")
        XCTAssertEqual(changesOnly.first?.tag, .individual(500))
        XCTAssertEqual(approvals.record(for: mixed.id)?.approvedTag, .individual(700), "Preview does not approve a price")
        XCTAssertEqual(InventoryLabelBatch.lastPrintedText(item: kept, scan: results[0], replacement: nil, approval: nil), "$4")
        XCTAssertEqual(InventoryLabelBatch.lastPrintedText(item: mixed, scan: results[1], replacement: nil, approval: nil), "$4 × 1")
        XCTAssertEqual(InventoryLabelBatch.lastPrintedText(item: mixed, scan: results[1],
            replacement: .init(tag: .individual(500), copies: 1, totalCopies: 1, stockQuantity: mixed.quantity),
            approval: nil), "$4 × 1, $5 × 1")
        XCTAssertNil(approvals.record(for: kept.id), "Sticker observations must not create synthetic approvals")
    }

    func testScopedScannedPreviewAndPhysicalConfirmationAffectOnlySelectedCopies() throws {
        var ledgerBytes: Data?
        var approvalBytes: Data?
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let ledger = ShowBudgetStore(read: { _ in ledgerBytes }, write: { data, _ in ledgerBytes = data }, now: { time })
        let approvals = TagApprovalStore(read: { _ in approvalBytes }, write: { data, _ in approvalBytes = data }, now: { time })
        let source = UUID(), otherSource = UUID(), scanID = UUID()
        let mixed = item(1, name: "Scoped stock", market: 5).card
        var outside = item(2, name: "Other stock", market: 5).card
        outside.identity.productID = "p:77"
        try ledger.addOwnedInventory(listID: source, listName: "Saturday", rows: [.init(card: mixed, quantity: 4)], source: .showScan)
        try ledger.addOwnedInventory(listID: otherSource, listName: "Sunday", rows: [.init(card: outside)], source: .showScan)
        let selectedLot = try XCTUnwrap(ledger.availableInventory(forSource: .list(source)).first)
        let otherLot = try XCTUnwrap(ledger.availableInventory(forSource: .list(otherSource)).first)
        let good = ShowIncomingCard(card: mixed), wrong1 = ShowIncomingCard(card: mixed)
        let wrong2 = ShowIncomingCard(card: mixed), uncertain = ShowIncomingCard(card: mixed)
        let unrelated = ShowIncomingCard(card: outside)
        time = time.addingTimeInterval(1)
        try ledger.replaceWithOwnedCount([good, wrong1, wrong2, uncertain, unrelated], expectedInventory: ledger.inventory,
            expectedRescanID: nil, tagCheck: .init(readings: [
                good.id: .detected(.individual(400)), wrong1.id: .detected(.individual(200)), wrong2.id: .detected(.individual(200)),
                uncertain.id: .uncertain, unrelated.id: .detected(.individual(200))
            ], approvedTags: [:]), operationID: scanID)
        let originalBook = ledger.book, originalBytes = ledgerBytes
        let scoped = ledger.availableInventory(forSource: .list(source))
        @MainActor func plan(_ rows: [ShowInventoryItem], queue: [LabelQueueEntry] = []) -> [UUID: InventoryScannedLabelPlan] {
            InventoryLabelBatch.scannedLabels(inventory: rows, results: ledger.inventoryTagResults,
                approvals: approvals, queueEntries: queue, restockedLots: ledger.restockedLotsAfterTagCheck)
        }

        let before = plan(scoped)
        XCTAssertEqual(Set(before.keys), [selectedLot.id])
        XCTAssertEqual(before[selectedLot.id]?.keepCopies, 1)
        XCTAssertEqual(before[selectedLot.id]?.reviewCopies, 1)
        XCTAssertEqual(before[selectedLot.id]?.pendingCopies, 2)
        let preview = scopedDrafts(.priceChanged, ledger: ledger, source: .list(source), approvals: approvals)
        XCTAssertEqual(preview.map(\.id), [selectedLot.id])
        XCTAssertEqual(preview.map(\.copies), [2])
        XCTAssertEqual(scopedDrafts(.unprinted, ledger: ledger, source: .list(source), approvals: approvals).map(\.copies), [1])
        XCTAssertTrue(approvals.records.isEmpty)

        var selected = try XCTUnwrap(preview.first)
        selected.copies = 1
        let tag = try XCTUnwrap(selected.tag)
        let raster = try InventoryLabelRenderer.renderRaster(selected)
        time = time.addingTimeInterval(1)
        try approvals.prepareForPrinting([.init(id: selectedLot.id, approvedTag: tag, currentMarket: selected.marketValue,
            scanOperationID: scanID)])
        let approval = try XCTUnwrap(approvals.record(for: selectedLot.id))
        var printed = try LabelQueueEntry(draft: selected, raster: raster, copyNumber: 1, pricingRevisionID: approval.priceRevisionID,
            showScanOperationID: scanID, showScanStockQuantity: selectedLot.quantity)
        try approvals.observeCompletedQueue([printed], stock: ledger)
        XCTAssertEqual(plan(scoped, queue: [printed])[selectedLot.id]?.pendingCopies, 2)
        printed.state = .completed
        try approvals.observeCompletedQueue([printed], stock: ledger)
        let firstProof = approvalBytes
        try approvals.observeCompletedQueue([printed], stock: ledger)
        XCTAssertEqual(approvalBytes, firstProof)
        approvals.reload()

        let after = plan(scoped, queue: [printed])
        XCTAssertEqual(after[selectedLot.id]?.pendingCopies, 1)
        XCTAssertEqual(after[selectedLot.id]?.keepCopies, 1)
        XCTAssertEqual(after[selectedLot.id]?.reviewCopies, 1)
        XCTAssertEqual(plan(scoped)[selectedLot.id]?.pendingCopies, 1)
        XCTAssertEqual(scopedDrafts(.priceChanged, ledger: ledger, source: .list(source), approvals: approvals).map(\.copies), [1])
        XCTAssertEqual(scopedDrafts(.unprinted, ledger: ledger, source: .list(source), approvals: approvals).map(\.copies), [1])
        XCTAssertEqual(plan(ledger.availableInventory(forSource: nil))[otherLot.id]?.pendingCopies, 1)
        XCTAssertNil(approvals.record(for: otherLot.id))
        XCTAssertEqual(ledger.book, originalBook)
        XCTAssertEqual(ledgerBytes, originalBytes)
    }

    func testAmbiguousReprintDoesNotFillMissingScannedCopyUntilUnprintedSelectionCompletes() throws {
        var ledgerBytes: Data?
        var approvalBytes: Data?
        let ledger = ShowBudgetStore(read: { _ in ledgerBytes }, write: { data, _ in ledgerBytes = data })
        let approvals = TagApprovalStore(read: { _ in approvalBytes }, write: { data, _ in approvalBytes = data })
        let source = UUID()
        let card = item(1, name: "One readable sticker", market: 5).card
        try ledger.addOwnedInventory(listID: source, listName: "Mixed stickers", rows: [.init(card: card, quantity: 2)], source: .showScan)
        let tagged = ShowIncomingCard(card: card), unread = ShowIncomingCard(card: card)
        try ledger.replaceWithOwnedCount([tagged, unread], expectedInventory: ledger.inventory, expectedRescanID: nil,
            tagCheck: .init(readings: [tagged.id: .detected(.individual(400)), unread.id: .uncertain], approvedTags: [:]))
        let scope = ShowInventorySource.ID.list(source)
        let lot = try XCTUnwrap(ledger.availableInventory(forSource: scope).first)
        let originalBook = ledger.book, originalBytes = ledgerBytes

        @MainActor func complete(_ draft: InventoryLabelDraft, mode: InventoryLabelBatchMode) throws {
            let tag = try XCTUnwrap(draft.tag)
            try approvals.prepareForPrinting([.init(id: lot.id, approvedTag: tag, currentMarket: draft.marketValue)])
            let raster = try InventoryLabelRenderer.renderRaster(draft)
            let basis = try XCTUnwrap(approvals.ordinaryPrintBases(in: ledger, scopeID: scope,
                scopedQuantities: [lot.id: lot.quantity], mode: mode, queueEntries: [])[lot.id])
            var entry = try LabelQueueEntry(draft: draft, raster: raster, copyNumber: 1,
                pricingRevisionID: approvals.record(for: lot.id)?.priceRevisionID, ordinaryPrint: basis)
            entry.state = .completed
            try approvals.observeCompletedQueue([entry], stock: ledger)
            approvals.reload()
        }

        XCTAssertEqual(scopedDrafts(.unprinted, ledger: ledger, source: scope, approvals: approvals).map(\.copies), [1])
        let custom = InventoryLabelBatch.draft(for: lot, mode: .custom, store: approvals)
        try complete(custom, mode: .custom)
        let missing = scopedDrafts(.unprinted, ledger: ledger, source: scope, approvals: approvals)
        XCTAssertEqual(missing.map(\.copies), [1], "A manual one-copy reprint may be for the already-tagged card")
        try complete(try XCTUnwrap(missing.first), mode: .unprinted)
        XCTAssertTrue(scopedDrafts(.unprinted, ledger: ledger, source: scope, approvals: approvals).isEmpty)
        XCTAssertEqual(ledger.book, originalBook)
        XCTAssertEqual(ledgerBytes, originalBytes)
    }

    func testPartialSaleKeepsUniformStickerEvidenceAndMovesAmbiguousSurvivorsToReview() throws {
        let approvals = store(), kept = item(1, market: 5, quantity: 2)
        let wrong = item(2, market: 5, quantity: 2), mixed = item(3, market: 5, quantity: 2)
        let scanTime = Date(), operationID = UUID()
        let match = try XCTUnwrap(ShowMarketStickerRead(reading: .detected(.individual(400)), marketPrice: 5))
        let mismatch = try XCTUnwrap(ShowMarketStickerRead(reading: .detected(.individual(700)), marketPrice: 5))
        let results = [
            ShowRescanTagRow.marketResult(inventoryID: kept.id, quantity: 3, reads: [match, match, match]),
            .marketResult(inventoryID: wrong.id, quantity: 3, reads: [mismatch, mismatch, mismatch]),
            .marketResult(inventoryID: mixed.id, quantity: 3, reads: [match, mismatch, mismatch])
        ].map { ShowInventoryTagResult(operationID: operationID, recordedAt: scanTime, row: $0) }
        let inventory = [kept, wrong, mixed]
        let plan = InventoryLabelBatch.scannedLabels(inventory: inventory, results: results, approvals: approvals, queueEntries: [])
        let drafts = InventoryLabelBatch.drafts(mode: .priceChanged, inventory: inventory, store: approvals, scannedLabels: plan)
        XCTAssertEqual(drafts.map(\.id), [wrong.id])
        XCTAssertEqual(drafts.map(\.copies), [2])
        XCTAssertEqual(plan[kept.id]?.keepCopies, 2)
        XCTAssertEqual(plan[mixed.id]?.reviewCopies, 2)
        XCTAssertEqual(plan[mixed.id]?.comparisonAvailable, false)
        XCTAssertEqual(InventoryLabelBatch.lastPrintedText(item: kept, scan: results[0], replacement: nil, approval: nil), "$4")
        XCTAssertNil(InventoryLabelBatch.lastPrintedText(item: mixed, scan: results[2], replacement: nil, approval: nil))
    }

    func testPartialPrinterOutputOnlyReducesPendingCopiesWhenItCoveredTheRemainingStock() throws {
        let approvals = store(), lot = item(1, market: 5, quantity: 2), operationID = UUID()
        let mismatch = try XCTUnwrap(ShowMarketStickerRead(reading: .detected(.individual(700)), marketPrice: 5))
        let result = ShowInventoryTagResult(operationID: operationID, recordedAt: Date(),
            row: .marketResult(inventoryID: lot.id, quantity: 3, reads: [mismatch, mismatch, mismatch]))
        try approvals.prepareForPrinting([.init(id: lot.id, approvedTag: .individual(500), currentMarket: 5,
            scanOperationID: operationID)])
        let revision = try XCTUnwrap(approvals.record(for: lot.id)?.priceRevisionID)
        var draft = InventoryLabelDraft(item: lot, approval: approvals.record(for: lot.id))
        draft.copies = 2
        let raster = LabelRaster(width: draft.paperSize.headDots, height: draft.paperSize.feedDots,
            data: Data(repeating: 0x80, count: 12 * draft.paperSize.feedDots))
        var beforeSale = try LabelQueueEntry(draft: draft, raster: raster, copyNumber: 1, pricingRevisionID: revision,
            showScanOperationID: operationID)
        beforeSale.state = .completed
        XCTAssertTrue(beforeSale.matchesScannedStock(result, quantity: 3))
        XCTAssertFalse(beforeSale.matchesScannedStock(result, quantity: 2))
        let ambiguous = InventoryLabelBatch.scannedLabels(inventory: [lot], results: [result], approvals: approvals,
            queueEntries: [beforeSale])
        XCTAssertEqual(ambiguous[lot.id]?.reviewCopies, 2)
        XCTAssertEqual(ambiguous[lot.id]?.pendingCopies, 0)

        var afterSale = try LabelQueueEntry(draft: draft, raster: raster, copyNumber: 1, pricingRevisionID: revision,
            showScanOperationID: operationID, showScanStockQuantity: lot.quantity)
        afterSale.state = .completed
        XCTAssertTrue(afterSale.matchesScannedStock(result, quantity: 2))
        XCTAssertFalse(afterSale.matchesScannedStock(result, quantity: 1))
        try approvals.observeCompletedQueue([afterSale])
        let partial = InventoryLabelBatch.scannedLabels(inventory: [lot], results: [result], approvals: approvals,
            queueEntries: [afterSale])
        XCTAssertEqual(partial[lot.id]?.pendingCopies, 1, "The durable receipt and live queue refer to one physical tag")
        let sameCountAfterUndo = InventoryLabelBatch.scannedLabels(inventory: [lot], results: [result], approvals: approvals,
            queueEntries: [afterSale], restockedLots: [lot.id])
        XCTAssertEqual(sameCountAfterUndo[lot.id]?.pendingCopies, 0)
        XCTAssertEqual(sameCountAfterUndo[lot.id]?.reviewCopies, 2)

        var lastCopy = try LabelQueueEntry(draft: draft, raster: raster, copyNumber: 2, pricingRevisionID: revision,
            showScanOperationID: operationID, showScanStockQuantity: lot.quantity)
        lastCopy.state = .completed
        try approvals.observeCompletedQueue([lastCopy])
        var lastSurviving = lot
        lastSurviving.quantity = 1
        let finished = InventoryLabelBatch.scannedLabels(inventory: [lastSurviving], results: [result], approvals: approvals,
            queueEntries: [])
        XCTAssertEqual(finished[lot.id]?.pendingCopies, 0)
        XCTAssertEqual(finished[lot.id]?.keepCopies, 1)
        let printed = approvals.lastScannedReplacementTags(operationIDs: [operationID], queueEntries: [])[operationID]?[lot.id]
        XCTAssertEqual(InventoryLabelBatch.lastPrintedText(item: lastSurviving, scan: result, replacement: printed,
            approval: approvals.record(for: lot.id)), "$5")
    }

    func testIndependentLaterPriceApprovalCanRetagAnOtherwiseKeptLot() throws {
        let scanTime = Date(timeIntervalSince1970: 1_700_000_000)
        let approvals = store(now: { scanTime.addingTimeInterval(60) })
        let kept = item(1, market: 5)
        let observation = try XCTUnwrap(ShowMarketStickerRead(reading: .detected(.individual(400)), marketPrice: 5))
        let result = ShowInventoryTagResult(operationID: UUID(), recordedAt: scanTime,
            row: .marketResult(inventoryID: kept.id, quantity: 1, reads: [observation]))
        try approve(kept, in: approvals, tag: .individual(400), labeled: false)
        let oldPlan = InventoryLabelBatch.scannedLabels(inventory: [kept], results: [result], approvals: approvals, queueEntries: [])
        XCTAssertTrue(InventoryLabelBatch.drafts(mode: .priceChanged, inventory: [kept], store: approvals, scannedLabels: oldPlan).isEmpty)

        try approvals.approve([.init(id: kept.id, approvedTag: .individual(600), currentMarket: 5, isManualOverride: true)])
        let newPlan = InventoryLabelBatch.scannedLabels(inventory: [kept], results: [result], approvals: approvals, queueEntries: [])
        let draft = try XCTUnwrap(InventoryLabelBatch.drafts(mode: .priceChanged, inventory: [kept], store: approvals,
            scannedLabels: newPlan).first)
        XCTAssertEqual(draft.tag, .individual(600))
        XCTAssertEqual(draft.copies, 1)
        XCTAssertEqual(InventoryLabelBatch.lastPrintedText(item: kept, scan: result, replacement: nil,
            approval: approvals.record(for: kept.id)), "$4")
    }

    func testExternalQuotesDoNotChangePrintSelectionOrFallbackFromSavedInventory() throws {
        let store = store(), current = item(1, market: 10), unavailable = item(2, market: nil)
        let unknownNew = item(3, market: nil), knownZero = item(4, market: 0)
        let unapproved = item(5, market: Decimal(string: "10.99"))
        try approve(current, in: store)
        try approve(unavailable, in: store)
        let records = store.records
        let source = [current, unavailable, unknownNew, knownZero, unapproved], original = source
        let quotes: [UUID: TagMarketQuote] = [current.id: .init(market: 11), unknownNew.id: .init(market: 99),
            knownZero.id: .init(market: 100), unapproved.id: .init(market: Decimal(string: "0.50"))]
        let drafts = InventoryLabelBatch.drafts(mode: .priceChanged,
            inventory: source, marketQuotes: quotes, store: store)
        XCTAssertEqual(Set(drafts.map(\.id)), Set([unknownNew.id, knownZero.id, unapproved.id]))
        let missing = try XCTUnwrap(drafts.first { $0.id == unknownNew.id })
        XCTAssertNil(missing.tag)
        XCTAssertNil(missing.marketValue)
        XCTAssertTrue(missing.pricing.reasons.contains(.missingMarket))
        XCTAssertTrue(missing.isBlankPrice)
        XCTAssertEqual(missing.priceText, "")
        XCTAssertTrue(InventoryLabelBatch.shouldPrint(missing, approval: nil, reprintAll: true))
        let zero = try XCTUnwrap(drafts.first { $0.id == knownZero.id })
        XCTAssertEqual(zero.tag, .individual(0))
        XCTAssertTrue(zero.isBlankPrice)
        XCTAssertTrue(InventoryLabelBatch.shouldPrint(zero, approval: nil, reprintAll: true))
        let fallback = try XCTUnwrap(drafts.first { $0.id == unapproved.id })
        XCTAssertEqual(fallback.marketValue, Decimal(string: "10.99"))
        XCTAssertEqual(fallback.priceCents, 1_000)
        XCTAssertEqual(store.records, records)
        XCTAssertEqual(source, original)
    }

    func testEverySavedTagSurvivesBulkBoundaryAndFreshQuotesInEveryPrintMode() throws {
        for manual in [false, true] {
            let store = store(), individual = item(1, market: Decimal(string: "0.50"), quantity: 2)
            let bulk = item(2, market: 10, quantity: 3), zero = item(3, market: 0, quantity: 4)
            try approve(individual, in: store, tag: .individual(700), baseline: 1, manual: manual)
            try approve(bulk, in: store, tag: .twoForOne, baseline: Decimal(string: "0.50"), manual: manual)
            try approve(zero, in: store, tag: .individual(0), baseline: 0, manual: manual)
            let records = store.records, source = [individual, bulk, zero], original = source
            let quotes: [UUID: TagMarketQuote] = [individual.id: .init(market: 100),
                bulk.id: .init(market: 0), zero.id: .init(market: 150)]
            for mode in InventoryLabelBatchMode.allCases {
                let drafts = source.map { InventoryLabelBatch.draft(for: $0, mode: mode, marketQuotes: quotes, store: store) }
                XCTAssertEqual(drafts.map(\.tag), [.individual(700), .twoForOne, .individual(0)])
                XCTAssertEqual(drafts.map(\.marketValue), source.map { $0.card.marketPrice })
                XCTAssertEqual(drafts.map(\.copies), mode == .custom ? [1, 1, 1] : [2, 3, 4])
                XCTAssertTrue(drafts.allSatisfy { $0.isManualOverride == manual })
            }
            XCTAssertEqual(store.records, records)
            XCTAssertEqual(source, original)
        }
    }

    func testUnchangedSuppressionAndExplicitReprintsUseTheSameApprovedRevision() throws {
        let store = store(), card = item(1), unprinted = item(2)
        try approve(card, in: store)
        try approve(unprinted, in: store, labeled: false)
        let saved = try XCTUnwrap(store.record(for: card.id))
        var draft = try XCTUnwrap(InventoryLabelBatch.drafts(mode: .all, inventory: [card], store: store).first)
        XCTAssertFalse(InventoryLabelBatch.shouldPrint(draft, approval: saved, reprintAll: false))
        XCTAssertTrue(InventoryLabelBatch.shouldPrint(draft, approval: saved, reprintAll: true))
        XCTAssertFalse(InventoryLabelBatch.shouldPrint(draft, approval: saved, reprintAll: true, keepExisting: true))
        XCTAssertTrue(InventoryLabelBatch.shouldPrint(draft, approval: nil, reprintAll: false))
        XCTAssertTrue(InventoryLabelBatch.shouldPrint(draft, approval: store.record(for: unprinted.id), reprintAll: false))
        draft.askingPriceText = "11"
        XCTAssertTrue(InventoryLabelBatch.shouldPrint(draft, approval: saved, reprintAll: false))
        draft.askingPriceText = "0"
        XCTAssertTrue(InventoryLabelBatch.shouldPrint(draft, approval: saved, reprintAll: true), "Known zero is a valid individual override")
        XCTAssertEqual(store.record(for: card.id), saved)
    }

    func testLargeBatchNeedsNoIndividualSelectionsAndKeepsEveryPhysicalCopy() {
        let store = store()
        let source = (1...137).map { item($0, name: "Card \($0)", quantity: $0 % 3 == 0 ? 2 : 1) }
        let drafts = InventoryLabelBatch.drafts(mode: .all, inventory: source, store: store)
        XCTAssertEqual(drafts.count, 137)
        XCTAssertEqual(Set(drafts.map(\.id)), Set(source.map(\.id)))
        XCTAssertEqual(drafts.reduce(0) { $0 + $1.copies }, source.reduce(0) { $0 + $1.quantity })
        XCTAssertTrue(store.records.isEmpty)
    }

    func testExplicitlyChosenAlreadyLabeledCardsReprintWhilePriceChangedSkipsThem() throws {
        let store = store(), card = item(1, quantity: 4)
        try approve(card, in: store)
        let saved = try XCTUnwrap(store.record(for: card.id))
        var chosen = InventoryLabelBatch.draft(for: card, mode: .custom, store: store)
        XCTAssertEqual(chosen.copies, 1)
        chosen.copies = 4
        XCTAssertTrue(InventoryLabelBatch.shouldPrint(chosen, approval: saved, mode: .custom),
                      "Choosing a card is an explicit request to print its requested copies again")
        XCTAssertTrue(InventoryLabelBatch.shouldPrint(chosen, approval: saved, mode: .all))
        XCTAssertFalse(InventoryLabelBatch.shouldPrint(chosen, approval: saved, mode: .priceChanged))
        XCTAssertEqual(chosen.copies, 4)
        XCTAssertEqual(store.record(for: card.id), saved, "Selecting replacements cannot change approval history")
    }

    func testEveryModeHonorsExplicitStickerRetentionAndIncludesDealAndWriteInLabels() throws {
        let store = store(), card = item(1), bulk = item(2, market: 0.5), missing = item(3, market: nil)
        try approve(card, in: store)
        let saved = try XCTUnwrap(store.record(for: card.id))
        let individual = InventoryLabelBatch.draft(for: card, mode: .custom, store: store)
        let bulkDraft = InventoryLabelBatch.draft(for: bulk, mode: .custom, store: store)
        let missingDraft = InventoryLabelBatch.draft(for: missing, mode: .custom, store: store)
        for mode in InventoryLabelBatchMode.allCases {
            XCTAssertFalse(InventoryLabelBatch.shouldPrint(individual, approval: saved, mode: mode, keepExisting: true))
            XCTAssertFalse(InventoryLabelBatch.shouldPrint(individual, approval: nil, mode: mode, keepExisting: true))
            XCTAssertTrue(InventoryLabelBatch.shouldPrint(bulkDraft, approval: nil, mode: mode))
            XCTAssertTrue(InventoryLabelBatch.shouldPrint(missingDraft, approval: nil, mode: mode))
        }
    }

    func testModeBasedReprintsPreserveRequestedCopiesAndDoNotBypassCopyValidation() throws {
        let store = store(), card = item(1, quantity: 7)
        try approve(card, in: store)
        let saved = try XCTUnwrap(store.record(for: card.id))
        for mode in InventoryLabelBatchMode.allCases {
            var draft = InventoryLabelBatch.draft(for: card, mode: mode, store: store)
            draft.askingPriceText = "11"
            draft.copies = 7
            XCTAssertTrue(InventoryLabelBatch.shouldPrint(draft, approval: saved, mode: mode))
            XCTAssertEqual(draft.copies, 7)
            XCTAssertNoThrow(try draft.validate())
            draft.copies = InventoryLabelDraft.maximumCopies + 1
            XCTAssertTrue(InventoryLabelBatch.shouldPrint(draft, approval: saved, mode: mode))
            XCTAssertEqual(draft.copies, 101, "The existing validation must see an oversized request without clamping")
            XCTAssertThrowsError(try draft.validate()) {
                XCTAssertEqual($0 as? InventoryLabelFailure, .invalidCopies)
            }
        }
    }

    func testAddingASelectionAfterBackNavigationUsesModeDefaultsAndPreservesManualCategory() throws {
        let store = store(), card = item(1, market: 12, quantity: 3)
        try approve(card, in: store, tag: .twoForOne, baseline: 1, manual: true)
        for mode in [InventoryLabelBatchMode.all, .priceChanged, .custom] {
            let draft = InventoryLabelBatch.draft(for: card, mode: mode, store: store)
            XCTAssertEqual(draft.copies, mode == .custom ? 1 : 3)
            XCTAssertEqual(draft.tag, .twoForOne)
            XCTAssertTrue(draft.isManualOverride)
        }
    }

    func testStoredPriceRemainsPrintableWhenCostPolicyWouldSuggestADifferentAmount() throws {
        let store = store()
        var preferences = store.preferences
        preferences.minimumDesiredProfitCents = 100
        try store.updatePreferences(preferences)
        var card = item(1, market: 9)
        card.remainingCostCents = 1_000
        try approve(card, in: store)
        let records = store.records
        let draft = InventoryLabelBatch.draft(for: card, mode: .all, store: store)
        XCTAssertEqual(draft.priceCents, 1_000)
        XCTAssertEqual(draft.pricing.tag, .individual(900))
        XCTAssertTrue(draft.pricingWarnings.contains(TagPricingReason.belowPreferredProfit.message))
        XCTAssertNoThrow(try draft.validate())
        XCTAssertEqual(store.record(for: card.id)?.approvedTag, .individual(1_000))
        XCTAssertEqual(store.records, records)
    }
}
