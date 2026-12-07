import XCTest
import SwiftData
@testable import CardShowScanner

@MainActor final class TagPricingContextTests: XCTestCase {
    private func card(_ product: String = "p:42", market: Decimal? = 10.49, condition: String = "Near Mint", sku: String? = nil) -> CardCandidate {
        CardCandidate(identity: .init(game: "Pokémon", productID: product, skuID: sku, printing: "Normal", condition: condition),
            name: "Pricing fixture", set: "Set", number: "42", marketPrice: market, confidence: 100, printings: ["Normal"])
    }
    private func item(_ product: String = "p:42", market: Decimal? = 10.49, quantity: Int = 2,
                      cost: Int64? = 700) -> ShowInventoryItem {
        ShowInventoryItem(card: card(product, market: market), quantity: quantity, remainingCostCents: cost)
    }
    private func approvals() -> TagApprovalStore {
        var data: Data?
        return TagApprovalStore(read: { _ in data }, write: { value, _ in data = value })
    }

    func testLatestQuoteDoesNotMutateAcquisitionSnapshotAndManualStickerIsRetainedUntilSuggestedPriceChosen() throws {
        let item = item(), original = item, store = approvals()
        try store.approve([.init(id: item.id, approvedTag: .individual(1_100), currentMarket: 10.49, isManualOverride: true)])
        var draft = TagPricingContext.draft(for: item,
            marketQuotes: [item.id: .init(market: 18)], store: store)
        XCTAssertEqual(draft.marketValue, 18)
        XCTAssertEqual(draft.tag, .individual(1_100))
        XCTAssertEqual(draft.pricing.tag, .individual(1_800))
        XCTAssertTrue(draft.isManualOverride)
        XCTAssertEqual(draft.profitInputs.acquisitionCost, Decimal(string: "3.50"))
        XCTAssertTrue(TagPricingContext.review(for: draft, store: store).reasons.contains(.marketIncrease))
        draft.useSuggestedPrice()
        XCTAssertEqual(draft.tag, .individual(1_800))
        XCTAssertFalse(draft.isManualOverride)
        XCTAssertEqual(item, original)
        XCTAssertEqual(store.record(for: item.id)?.marketAtLastApproval, 10.49, "Loading and editing never approve")
    }

    func testUnavailableOrZeroMarketRetainsTheExistingStickerWithoutRepricing() throws {
        let item = item(), store = approvals()
        try store.approve([.init(id: item.id, approvedTag: .individual(1_000), currentMarket: 10.49)])
        let unknown = TagPricingContext.draft(for: item, marketQuotes: [item.id: .init(market: nil)], store: store)
        XCTAssertNil(unknown.marketValue)
        XCTAssertEqual(unknown.tag, .individual(1_000), "Previously approved sticker remains until explicit approval")
        XCTAssertTrue(TagPricingContext.review(for: unknown, store: store).reasons.contains(.marketUnavailable))
        let zero = TagPricingContext.draft(for: item, marketQuotes: [item.id: .init(market: 0)], store: store)
        XCTAssertEqual(zero.marketValue, 0)
        XCTAssertFalse(zero.isBulk)
        XCTAssertEqual(zero.priceCents, 1_000)
        XCTAssertEqual(zero.tag, .individual(1_000))
        XCTAssertEqual(zero.pricing.tag, .twoForOne, "Market analysis remains separate from the saved printable price")
        XCTAssertNoThrow(try InventoryLabelRenderer.render(zero))
    }

    func testOlderImportCannotReplaceANewerSavedQuoteButNewerUnavailableQuoteIsRespected() {
        var stock = item()
        let store = approvals()
        let fetched = Date(timeIntervalSince1970: 1_800_000_000)
        stock.card.marketPriceMetadata = MarketPriceMetadata(source: .openAPI, fetchedAt: fetched)
        let older = [stock.id: TagMarketQuote(market: 8, observedAt: fetched.addingTimeInterval(-1))]
        XCTAssertEqual(TagPricingContext.draft(for: stock, marketQuotes: older, store: store).marketValue, 10.49)
        let newer = [stock.id: TagMarketQuote(market: 12, observedAt: fetched.addingTimeInterval(1))]
        XCTAssertEqual(TagPricingContext.draft(for: stock, marketQuotes: newer, store: store).marketValue, 12)
        let unavailable = [stock.id: TagMarketQuote(market: nil, observedAt: fetched.addingTimeInterval(1))]
        XCTAssertNil(TagPricingContext.draft(for: stock, marketQuotes: unavailable, store: store).marketValue)
        XCTAssertEqual(stock.card.marketPrice, 10.49)
    }

    private func budget() -> ShowBudgetStore {
        var data: Data?
        return ShowBudgetStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            read: { _ in data }, write: { bytes, _ in data = bytes })
    }

    func testWebsiteQuotesAndPriceTagSourcesUseTheBoundDrawerAndExactWebsiteRow() throws {
        let container = try ModelContainer(for: CardList.self, InventoryCard.self, ScanSession.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext, ledger = budget()
        context.autosaveEnabled = false
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        func save(_ id: Int, _ location: ShowInventoryLocation?, _ price: Decimal) throws -> CardList {
            let snapshot = CardShowInventorySnapshot(location: .init(id: id, name: location?.fixtureWebsiteName ?? "Card Show"),
                rows: [.init(inventoryID: 1, card: card(market: price, sku: "77"), quantity: 1),
                       .init(inventoryID: 2, card: card(market: price + 1, sku: "78"), quantity: 1)],
                fetchedAt: date)
            let list = try CardShowInventoryService.apply(snapshot, context: context, websiteLocation: location)
            _ = try ShowInventoryBridge.synchronizeImportedList(list, context: context, store: ledger)
            return list
        }
        let historical = try save(9, nil, 7)
        let topList = try save(9, .topLoaders, 12)
        let binderList = try save(11, .binder, 21)
        XCTAssertEqual(SavedListLabelSource.forList(historical, store: ledger), .inventory(.website(9)))
        XCTAssertEqual(SavedListLabelSource.forList(topList, store: ledger), .inventory(.namedWebsite(.topLoaders, 9)))
        XCTAssertEqual(SavedListLabelSource.forList(binderList, store: ledger), .inventory(.namedWebsite(.binder, 11)))
        func websiteItem(_ source: Int, _ location: ShowInventoryLocation?, row: Int = 1) -> ShowInventoryItem {
            var stock = item()
            stock.card.identity.skuID = row == 2 ? "78" : "77"
            stock.sourceInventoryID = row
            stock.sourceLocationID = source
            stock.acquiredByReconciliationID = ledger.inventoryReconciliations.first { $0.scope == location }?.id
            return stock
        }
        let top = websiteItem(9, .topLoaders), binder = websiteItem(11, .binder), second = websiteItem(11, .binder, row: 2)
        let legacy = websiteItem(9, nil), local = item(), absent = websiteItem(11, .binder, row: 999)
        let items = [top, binder, second, legacy, local, absent]
        func quotes(_ location: ShowInventoryLocation) -> [UUID: TagMarketQuote] {
            TagPricingContext.currentQuotes(inventory: items, context: context, location: location, store: ledger)
        }
        let topQuotes = quotes(.topLoaders), binderQuotes = quotes(.binder)
        XCTAssertEqual(Set(topQuotes.keys), [top.id, legacy.id])
        XCTAssertEqual(Set(binderQuotes.keys), [binder.id, second.id, legacy.id])
        XCTAssertEqual(topQuotes[top.id], .init(market: 12, observedAt: date))
        XCTAssertEqual(binderQuotes[binder.id], .init(market: 21, observedAt: date))
        XCTAssertEqual(binderQuotes[second.id], .init(market: 22, observedAt: date))
        XCTAssertEqual(binderQuotes[legacy.id]?.market, 7)
        XCTAssertEqual(binder.card.marketPrice, 10.49)
        let tags = approvals()
        try tags.approve([.init(id: binder.id, approvedTag: .individual(1_500), currentMarket: 10.49)])
        let draft = InventoryLabelBatch.draft(for: binder, mode: .all, marketQuotes: binderQuotes, store: tags)
        XCTAssertEqual(draft.marketValue, 21)
        XCTAssertEqual(draft.tag, .individual(1_500))
        XCTAssertEqual(InventoryLabelBatch.draft(for: local, mode: .all,
            marketQuotes: binderQuotes, store: tags).marketValue, 10.49)
        XCTAssertNil(SavedListLabelSource.forList(binderList, store: budget()))
        let duplicate = CardShowInventorySnapshot(location: .init(id: 11, name: ShowInventoryLocation.binder.fixtureWebsiteName),
            rows: [.init(inventoryID: 1, card: card(market: 21, sku: "77"), quantity: 1),
                   .init(inventoryID: 2, card: card(market: 22, sku: "77"), quantity: 1)], fetchedAt: date)
        let changedList = try CardShowInventoryService.apply(duplicate, context: context, websiteLocation: .binder)
        _ = try ShowInventoryBridge.synchronizeImportedList(changedList, context: context, store: ledger)
        let conflict = try XCTUnwrap(quotes(.binder)[binder.id])
        XCTAssertNil(conflict.market)
        XCTAssertFalse(context.hasChanges)
    }

    func testRecountedSkuRejectsChangedRowsPartialEvidenceAndAnUncommittedWebsiteRefresh() throws {
        let container = try ModelContainer(for: CardList.self, InventoryCard.self, ScanSession.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext, ledger = budget()
        context.autosaveEnabled = false
        var stock = item("0042")
        stock.sourceLocationID = 9
        stock.sourceInventoryID = 2
        stock.recountedSKU = "80"
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let location = CardShowInventoryLocation(id: 9, name: ShowInventoryLocation.binder.fixtureWebsiteName)
        let other = CardShowInventoryRow(inventoryID: 1, card: card(market: 18, sku: "77"), quantity: 1)
        let exact = CardShowInventoryRow(inventoryID: 2, card: card(market: 24, sku: "00080"), quantity: 1)
        let mirror = try CardShowInventoryService.apply(.init(location: location, rows: [other, exact], fetchedAt: date),
            context: context, websiteLocation: .binder)
        func quote() -> TagMarketQuote? {
            TagPricingContext.currentQuotes(inventory: [stock], context: context, location: .binder, store: ledger)[stock.id]
        }
        XCTAssertNil(quote())
        _ = try ShowInventoryBridge.synchronizeImportedList(mirror, context: context, store: ledger)
        stock.acquiredByReconciliationID = ledger.inventoryReconciliations.last?.id
        XCTAssertEqual(quote(), .init(market: 24, observedAt: date))
        stock.sourceInventoryID = 1
        XCTAssertNil(quote())
        stock.sourceInventoryID = 2
        stock.card.identity.condition = "Lightly Played"
        XCTAssertNil(quote())
        stock.card.identity.condition = "Near Mint"
        stock.observedRescanSKU = stock.recountedSKU
        stock.recountedSKU = nil
        XCTAssertNil(quote())
        stock.recountedSKU = "80"
        stock.observedRescanSKU = nil
        _ = try CardShowInventoryService.apply(.init(location: location, rows: [other, exact], fetchedAt: date.addingTimeInterval(1)),
            context: context, websiteLocation: .binder)
        XCTAssertNil(quote())
        XCTAssertNil(stock.card.identity.skuID)
        XCTAssertEqual(stock.card.marketPrice, 10.49)
        XCTAssertFalse(context.hasChanges)
    }

    func testApprovedStickersBecomeCheckoutSuggestionsImmediatelyWithExactPerRowProceeds() throws {
        let first = item(), second = item("p:43", market: 5, quantity: 1, cost: nil)
        let store = approvals()
        try store.approve([.init(id: first.id, approvedTag: .individual(1_100), currentMarket: 10.49)])
        let lines = [ShowTransactionCardLine(inventoryID: first.id, card: first.card, quantity: 1),
                     .init(inventoryID: second.id, card: second.card, quantity: 1)]
        let suggestion = try XCTUnwrap(TagPricingContext.saleSuggestion(lines: lines, inventory: [first, second], store: store))
        XCTAssertEqual(suggestion.totalCents, 1_600)
        XCTAssertEqual(suggestion.allocations.map(\.receivedCents), [1_100, 500])
        XCTAssertTrue(suggestion.usesApprovedPrices)
        XCTAssertEqual(ShowSaleMath.suggestedTotal(lines), 1_500, "Historical reference math remains stable")
        XCTAssertTrue(try XCTUnwrap(store.record(for: first.id)).needsLabels, "Checkout does not wait for printing")
    }

    func testAdoptedLotWithPriorStickerRequiresItsOwnApprovalBeforeAutomaticCheckout() throws {
        let original = item(quantity: 1, cost: 350), store = approvals()
        var adopted = item(market: 20, quantity: 1, cost: 350)
        adopted.sourceInventoryID = 77; adopted.sourceLocationID = 9
        adopted.acquiredByReconciliationID = UUID(); adopted.adoptedFromInventoryID = original.id
        try store.approve([.init(id: original.id, approvedTag: .individual(1_100), currentMarket: 10.49)])
        let line = ShowTransactionCardLine(inventoryID: adopted.id, card: adopted.card, quantity: 1)
        let inventory = [original, adopted]
        XCTAssertNil(TagPricingContext.saleSuggestion(lines: [line], inventory: inventory, store: store),
                     "Adoption must not silently replace the existing physical sticker with market rounding")
        XCTAssertNil(store.record(for: adopted.id), "Reading checkout suggestions cannot create an approval")

        try store.approve([.init(id: original.id, approvedTag: .individual(3_000), currentMarket: 30)])
        XCTAssertNil(TagPricingContext.saleSuggestion(lines: [line], inventory: inventory, store: store),
                     "Repricing remaining local copies must not reprice adopted copies")
        try store.approve([.init(id: adopted.id, approvedTag: .individual(1_500), currentMarket: 20)])
        let suggestion = try XCTUnwrap(TagPricingContext.saleSuggestion(lines: [line], inventory: inventory, store: store))
        XCTAssertEqual(suggestion.totalCents, 1_500)
        XCTAssertEqual(suggestion.allocations.map(\.inventoryID), [adopted.id])
        XCTAssertTrue(suggestion.usesApprovedPrices)
        XCTAssertEqual(store.record(for: original.id)?.approvedTag, .individual(3_000))
    }

    func testAdoptedLotWithoutPriorStickerRetainsNormalMarketSuggestion() throws {
        let original = item(), store = approvals()
        var adopted = item(quantity: 1)
        adopted.adoptedFromInventoryID = original.id
        let line = ShowTransactionCardLine(inventoryID: adopted.id, card: adopted.card, quantity: 1)
        let suggestion = try XCTUnwrap(TagPricingContext.saleSuggestion(lines: [line], inventory: [original, adopted], store: store))
        XCTAssertEqual(suggestion.totalCents, 1_000)
        XCTAssertFalse(suggestion.usesApprovedPrices)
        XCTAssertNil(store.record(for: original.id)); XCTAssertNil(store.record(for: adopted.id))
    }

    func testBulkCheckoutRequiresCompleteProfitablePairsAndDoesNotAssumeUnknownCostsAreFree() throws {
        let stock = item(market: Decimal(string: "0.50"), quantity: 2, cost: 80), store = approvals()
        var preferences = store.preferences
        preferences.minimumDesiredProfitCents = 0
        try store.updatePreferences(preferences)
        try store.approve([.init(id: stock.id, approvedTag: .twoForOne, currentMarket: Decimal(string: "0.50"))])
        let pair = ShowTransactionCardLine(inventoryID: stock.id, card: stock.card, quantity: 2)
        XCTAssertEqual(TagPricingContext.saleSuggestion(lines: [pair], inventory: [stock], store: store)?.totalCents, 100)
        let single = ShowTransactionCardLine(inventoryID: stock.id, card: stock.card, quantity: 1)
        XCTAssertNil(TagPricingContext.saleSuggestion(lines: [single], inventory: [stock], store: store))
        preferences.fixedPaymentFeeCents = 30
        try store.updatePreferences(preferences)
        XCTAssertNil(TagPricingContext.saleSuggestion(lines: [pair], inventory: [stock], store: store), "Pair costs $0.80 plus $0.30 fee")
        preferences.fixedPaymentFeeCents = 0
        try store.updatePreferences(preferences)
        var unknown = stock; unknown.remainingCostCents = nil
        XCTAssertNil(TagPricingContext.saleSuggestion(lines: [pair], inventory: [unknown], store: store))
    }

    func testSplitLotCheckoutKeepsStickerAllocationsAndLimitsEachLocation() throws {
        var stock = item(market: Decimal(string: "0.50"), quantity: 2, cost: 80)
        let approvals = approvals()
        stock.changeQuantity(by: -1, in: .topLoaders)
        stock.changeQuantity(by: 1, in: .binder)
        var preferences = approvals.preferences
        preferences.minimumDesiredProfitCents = 0
        try approvals.updatePreferences(preferences)
        try approvals.approve([.init(id: stock.id, approvedTag: .twoForOne, currentMarket: Decimal(string: "0.50"))])
        let lines: [ShowTransactionCardLine] = [
            .init(inventoryID: stock.id, card: stock.card, quantity: 1, inventoryLocation: .topLoaders),
            .init(inventoryID: stock.id, card: stock.card, quantity: 1, inventoryLocation: .binder)
        ]
        let suggestion = try XCTUnwrap(TagPricingContext.saleSuggestion(lines: lines, inventory: [stock], store: approvals))
        XCTAssertEqual(suggestion.totalCents, 100)
        XCTAssertEqual(suggestion.allocations.map(\.receivedCents), [50, 50])
        XCTAssertEqual(suggestion.allocations.map(\.inventoryLocation), [.topLoaders, .binder])
        XCTAssertEqual(Set(suggestion.allocations.map(\.id)).count, 2)
        var excessive = lines
        excessive[0].quantity = 2
        XCTAssertNil(TagPricingContext.saleSuggestion(lines: excessive, inventory: [stock], store: approvals))
    }

    func testRepricingLeavesSavedSaleAccountingAndUndoValid() throws {
        var financialData: Data?
        let ledger = ShowBudgetStore(read: { _ in financialData }, write: { data, _ in financialData = data })
        try ledger.seedInventory([.init(sourceInventoryID: 1, card: card(), quantity: 2)], sourceLocationID: 9)
        let stock = try XCTUnwrap(ledger.inventory.first)
        try ledger.setInventoryCost(itemID: stock.id, totalCostCents: 700)
        let showID = try ledger.create(name: "Pricing test", startingCents: 30_000)
        let store = approvals()
        try store.approve([.init(id: stock.id, approvedTag: .individual(1_100), currentMarket: 10.49)])
        let line = ShowTransactionCardLine(inventoryID: stock.id, card: stock.card, quantity: 1)
        let offer = try XCTUnwrap(TagPricingContext.saleSuggestion(lines: [line], inventory: ledger.inventory, store: store))
        let receipt = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: stock.id, quantity: 1, allocatedProceedsCents: offer.totalCents)],
            saleReceivedCents: offer.totalCents), showID: showID)
        XCTAssertEqual(receipt.totalCostCents, 350)
        XCTAssertEqual(receipt.profitCents, 750)
        let original = ledger.book, bytes = financialData
        try store.approve([.init(id: stock.id, approvedTag: .individual(1_800), currentMarket: 18)])
        try ledger.book.validate()
        XCTAssertEqual(ledger.book, original)
        XCTAssertEqual(financialData, bytes)
        try ledger.undoTransaction(receipt.id)
        XCTAssertEqual(ledger.inventory.first?.quantity, 2)
        XCTAssertEqual(ledger.inventory.first?.remainingCostCents, 700)
        XCTAssertEqual(ledger.inventory.first?.card.marketPrice, 10.49)
    }

    func testStaleQueuedPriceIsRejectedBeforeSendingAndUnchangedApprovalStillPrints() async throws {
        let stock = item(), store = approvals()
        try store.approve([.init(id: stock.id, approvedTag: .individual(1_000), currentMarket: 10.49)])
        let draft = TagPricingContext.draft(for: stock, store: store)
        let raster = LabelRaster(width: 96, height: 240, data: Data(repeating: 0x80, count: 2_880))
        let revision = try XCTUnwrap(store.record(for: stock.id)?.priceRevisionID)
        let entry = try LabelQueueEntry(draft: draft, raster: raster, copyNumber: 1, pricingRevisionID: revision)
        XCTAssertNil(TagPricingContext.printingIssue(for: entry, store: store))
        try store.approve([.init(id: stock.id, approvedTag: .individual(1_000), currentMarket: 12)])
        XCTAssertNil(TagPricingContext.printingIssue(for: entry, store: store), "Retained sticker remains valid despite baseline reset")
        try store.approve([.init(id: stock.id, approvedTag: .individual(1_200), currentMarket: 12)])
        XCTAssertNotNil(TagPricingContext.printingIssue(for: entry, store: store))
        var bytes: Data?
        let queue = LabelPrintQueue(read: { _ in bytes }, write: { data, _ in bytes = data },
            approvalIssue: { TagPricingContext.printingIssue(for: $0, store: store) })
        try queue.replace(with: [entry])
        let printer = TagContextPrinter()
        await queue.start(using: printer)
        XCTAssertEqual(printer.calls, 0)
        XCTAssertEqual(queue.entries.first?.state, .failed)
        XCTAssertNotNil(queue.error)
        try store.approve([.init(id: stock.id, approvedTag: .individual(1_000), currentMarket: 10)])
        XCTAssertNotNil(TagPricingContext.printingIssue(for: entry, store: store), "Returning to an old price does not revive its stale revision")
    }
}

@MainActor private final class TagContextPrinter: LabelPrinterSending {
    var calls = 0
    func printLabel(_ raster: LabelRaster) async -> LabelSendOutcome { calls += 1; return .completed }
    func cancelPrinting() {}
}
