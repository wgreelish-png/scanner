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

    func testAllUsesAvailableStockQuantitiesInDeterministicOrderWithoutChangingSource() {
        let store = store(), first = item(1, quantity: 3), second = item(2, quantity: 4)
        let later = item(3, name: "Zubat", quantity: 101), soldOut = item(4, quantity: 0)
        let source = [later, second, soldOut, first]
        XCTAssertEqual(InventoryLabelBatch.selectedIDs(mode: .all, inventory: source, store: store),
                       Set([first.id, second.id, later.id]))
        let drafts = InventoryLabelBatch.drafts(mode: .all, inventory: source, store: store)
        XCTAssertEqual(drafts.map(\.id), [first.id, second.id, later.id])
        XCTAssertEqual(drafts.map(\.copies), [3, 4, 101], "Oversized quantities must reach the existing validation unchanged")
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
        XCTAssertEqual(drafts.map(\.id), [known.id, missing.id, zero.id])
        XCTAssertEqual(drafts.map(\.copies), [2, 3, 4])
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
        XCTAssertEqual(drafts.map(\.id), [unprinted.id, changed.id, missing.id])
        XCTAssertEqual(drafts.map(\.copies), [3, 2, 4])
        XCTAssertEqual(drafts.first { $0.id == changed.id }?.tag, .individual(1_200))
        XCTAssertTrue(try XCTUnwrap(drafts.first { $0.id == missing.id }).isBlankPrice)
        XCTAssertEqual(store.records, records)
        XCTAssertEqual(source, original)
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
        XCTAssertEqual(approvals.record(for: mixed.id)?.approvedTag, .individual(700), "Preview does not approve a price")
        XCTAssertEqual(InventoryLabelBatch.lastPrintedText(item: kept, scan: results[0], replacement: nil, approval: nil), "$4")
        XCTAssertEqual(InventoryLabelBatch.lastPrintedText(item: mixed, scan: results[1], replacement: nil, approval: nil), "$4 × 1")
        XCTAssertEqual(InventoryLabelBatch.lastPrintedText(item: mixed, scan: results[1],
            replacement: .init(tag: .individual(500), copies: 1, totalCopies: 1, stockQuantity: mixed.quantity),
            approval: nil), "$4 × 1, $5 × 1")
        XCTAssertNil(approvals.record(for: kept.id), "Sticker observations must not create synthetic approvals")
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
