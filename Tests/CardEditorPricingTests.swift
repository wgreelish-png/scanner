import XCTest
import SwiftData
@testable import CardShowScanner

@MainActor final class CardEditorPricingTests: XCTestCase {
    func testInitialConfirmationUsesCacheAndExplicitRefreshRequestsFreshData() async throws {
        let service = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: card(), pricing: service)
        model.loadInitialPrice()
        try await waitForRequests(1, pricing: service)
        let initialFlags = await service.forceRefreshes
        XCTAssertEqual(initialFlags, [false])
        await service.resolve(0, with: MarketQuote(marketPrice: 0, skuID: "initial-zero"))
        await waitForIdle(model)
        XCTAssertEqual(model.card.marketPrice, 0); XCTAssertEqual(model.card.identity.skuID, "initial-zero")
        XCTAssertNil(model.priceMessage, "A cached known zero remains a quote")

        model.refreshPrice()
        try await waitForRequests(2, pricing: service)
        let retryFlags = await service.forceRefreshes
        XCTAssertEqual(retryFlags, [false, true])
        await service.resolve(1, with: MarketQuote(marketPrice: 12, skuID: "refreshed"))
        await waitForIdle(model)
        XCTAssertEqual(model.card.marketPrice, 12); XCTAssertEqual(model.card.identity.skuID, "refreshed")
    }

    func testLateInitialQuoteCannotOverwriteAnExplicitManualCorrection() async throws {
        let service = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: card(), pricing: service)
        model.loadInitialPrice()
        try await waitForRequests(1, pricing: service)
        model.setPrice("7.25"); model.setSKU("manual-exact")
        await service.resolve(0, with: MarketQuote(marketPrice: 99, skuID: "obsolete"))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(model.card.marketPrice, Decimal(string: "7.25"))
        XCTAssertEqual(model.card.identity.skuID, "manual-exact"); XCTAssertEqual(model.price, "7.25")
        XCTAssertFalse(model.priceLoading)
    }

    private func card() -> CardCandidate {
        var card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]
        card.marketPrice = 10; card.identity.skuID = "100"
        return card
    }

    func testOpeningAndUnchangedIdentityRetainSavedQuoteWithoutRequest() async {
        let pricing = ControlledEditorPricing()
        let saved = card(), model = CardEditorPricingModel(card: card(), pricing: pricing)
        model.changeIdentity { $0.condition = saved.identity.condition }
        for _ in 0..<10 { await Task.yield() }
        let requests = await pricing.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(model.card, saved); XCTAssertEqual(model.price, "10")
        XCTAssertFalse(model.priceLoading)
    }

    func testConditionChangeClearsOldQuoteThenAcceptsKnownZeroAndExactSKU() async throws {
        let pricing = ControlledEditorPricing()
        let edited = CardEditorPricingModel(card: card(), pricing: pricing)
        edited.changeIdentity { $0.condition = "Damaged" }
        XCTAssertNil(edited.card.marketPrice); XCTAssertNil(edited.card.identity.skuID)
        XCTAssertEqual(edited.price, ""); XCTAssertTrue(edited.priceLoading)
        try await waitForRequests(1, pricing: pricing)
        let requests = await pricing.requests
        XCTAssertEqual(requests[0].identity.condition, "Damaged")
        await pricing.resolve(0, with: MarketQuote(marketPrice: 0, skuID: "101"))
        await waitForIdle(edited)
        XCTAssertEqual(edited.card.marketPrice, 0); XCTAssertEqual(edited.card.identity.skuID, "101")
        XCTAssertEqual(edited.price, "0"); XCTAssertNil(edited.priceMessage)
    }

    func testUnavailableConditionDoesNotRetainPreviousPriceOrSKU() async throws {
        let pricing = ControlledEditorPricing()
        let edited = CardEditorPricingModel(card: card(), pricing: pricing)
        edited.changeIdentity { $0.condition = "Lightly Played" }
        try await waitForRequests(1, pricing: pricing)
        await pricing.resolve(0, with: nil); await waitForIdle(edited)
        XCTAssertNil(edited.card.marketPrice); XCTAssertNil(edited.card.identity.skuID)
        XCTAssertEqual(edited.price, ""); XCTAssertNotNil(edited.priceMessage)
        edited.refreshPrice(); try await waitForRequests(2, pricing: pricing)
        await pricing.resolve(1, with: MarketQuote(marketPrice: nil, skuID: "202"))
        await waitForIdle(edited)
        XCTAssertNil(edited.card.marketPrice); XCTAssertEqual(edited.card.identity.skuID, "202")
        XCTAssertEqual(edited.price, ""); XCTAssertNotNil(edited.priceMessage)
    }

    func testRapidConditionChangesRejectLateResponse() async throws {
        let pricing = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: card(), pricing: pricing)
        model.changeIdentity { $0.condition = "Lightly Played" }
        try await waitForRequests(1, pricing: pricing)
        model.changeIdentity { $0.condition = "Damaged" }
        try await waitForRequests(2, pricing: pricing)
        await pricing.resolve(1, with: MarketQuote(marketPrice: 1, skuID: "300")); await waitForIdle(model)
        await pricing.resolve(0, with: MarketQuote(marketPrice: 8, skuID: "200"))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(model.card.identity.condition, "Damaged")
        XCTAssertEqual(model.card.marketPrice, 1); XCTAssertEqual(model.card.identity.skuID, "300")
        XCTAssertEqual(model.price, "1")
    }

    func testManualPriceAndSKUInvalidatePendingLookup() async throws {
        let pricing = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: card(), pricing: pricing)
        model.setPrice("12.25")
        XCTAssertEqual(model.card.marketPrice, Decimal(string: "12.25"))
        XCTAssertEqual(model.card.identity.skuID, "100", "A manual price retains the current exact SKU")
        model.refreshPrice(); try await waitForRequests(1, pricing: pricing)
        model.setPrice("7.50"); model.setSKU("999")
        await pricing.resolve(0, with: MarketQuote(marketPrice: 3, skuID: "333"))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(model.priceLoading); XCTAssertEqual(model.price, "7.50")
        XCTAssertEqual(model.card.marketPrice, Decimal(string: "7.50")); XCTAssertEqual(model.card.identity.skuID, "999")
        model.refreshPrice(); try await waitForRequests(2, pricing: pricing)
        model.setSKU("888")
        await pricing.resolve(1, with: MarketQuote(marketPrice: 4, skuID: "444"))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(model.card.identity.skuID, "888"); XCTAssertNil(model.card.marketPrice)
        model.setSKU(""); XCTAssertNil(model.card.identity.skuID)
        model.setPrice(""); XCTAssertEqual(model.price, ""); XCTAssertNil(model.card.marketPrice)
    }

    func testEveryPricingIdentityFieldTriggersNewLookup() async throws {
        let pricing = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: card(), pricing: pricing)
        let changes: [(inout CardIdentity) -> Void] = [
            { $0.language = "Japanese" }, { $0.printing = "Reverse Holofoil" },
            { $0.productID = "p:999" }, { $0.game = "Magic: The Gathering" }
        ]
        for (index, change) in changes.enumerated() {
            model.changeIdentity(change)
            XCTAssertNil(model.card.marketPrice); XCTAssertNil(model.card.identity.skuID)
            try await waitForRequests(index + 1, pricing: pricing)
            let requests = await pricing.requests
            XCTAssertEqual(requests[index].identity, model.card.identity)
            await pricing.resolve(index, with: MarketQuote(marketPrice: Decimal(index), skuID: String(index + 1)))
            await waitForIdle(model)
        }
    }

    func testSelectionUsesCachedCatalogAndExplicitRetryRequestsRefresh() async throws {
        let pricing = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: card(), pricing: pricing)
        model.changeIdentity { $0.condition = "Lightly Played" }
        try await waitForRequests(1, pricing: pricing)
        await pricing.resolve(0, with: nil); await waitForIdle(model)
        model.refreshPrice(); try await waitForRequests(2, pricing: pricing)
        await pricing.resolve(1, with: MarketQuote(marketPrice: 3, skuID: "333")); await waitForIdle(model)
        let refreshes = await pricing.forceRefreshes
        XCTAssertEqual(refreshes, [false, true])
    }

    func testRejectedAccessCanRetryWithoutLosingSelectedCondition() async throws {
        let pricing = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: card(), pricing: pricing)
        model.changeIdentity { $0.condition = "Moderately Played" }
        try await waitForRequests(1, pricing: pricing)
        await pricing.reject(0, with: MarketPricingFailure.accessRejected(401)); await waitForIdle(model)
        XCTAssertTrue(model.priceConnectionRequired); XCTAssertNotNil(model.priceMessage)
        XCTAssertEqual(model.card.identity.condition, "Moderately Played"); XCTAssertNil(model.card.marketPrice)
        model.refreshPrice(); XCTAssertFalse(model.priceConnectionRequired)
        try await waitForRequests(2, pricing: pricing)
        let requests = await pricing.requests
        XCTAssertEqual(requests[1].identity.condition, "Moderately Played")
        await pricing.resolve(1, with: MarketQuote(marketPrice: 2, skuID: "222")); await waitForIdle(model)
        XCTAssertEqual(model.card.marketPrice, 2); XCTAssertEqual(model.card.identity.skuID, "222")
        XCTAssertNil(model.priceMessage); XCTAssertFalse(model.priceConnectionRequired)
    }

    func testClosingEditorInvalidatesLateLookup() async throws {
        let pricing = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: card(), pricing: pricing)
        model.refreshPrice(); try await waitForRequests(1, pricing: pricing)
        model.cancelLookup()
        await pricing.resolve(0, with: MarketQuote(marketPrice: 99, skuID: "999"))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(model.card.marketPrice); XCTAssertNil(model.card.identity.skuID)
        XCTAssertEqual(model.price, ""); XCTAssertFalse(model.priceLoading)
    }

    func testListEditorUsesResearchQuoteWithoutReplacingSavedOrManualPrice() async throws {
        let provider = ControlledEditorPricing()
        let prices = ListMarketPrices()
        var saved = card()
        saved.marketPrice = Decimal(53) / 100
        saved.marketPriceMetadata = nil
        let editor = CardEditorPricingModel(card: saved, pricing: provider, listMarket: prices)
        editor.loadPrintingOptions()
        try await waitForRequests(1, pricing: provider)
        let metadata = MarketPriceMetadata(source: .openAPI, fetchedAt: Date())
        await provider.resolve(0, with: MarketQuote(marketPrice: Decimal(66) / 100, skuID: "100"),
                               printings: ["Holofoil"], metadata: metadata)
        for _ in 0..<100 {
            if editor.displayedMarket.price == Decimal(66) / 100 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(editor.displayedMarket.price, Decimal(66) / 100)
        XCTAssertEqual(editor.price, "0.53")
        editor.setPrice("0.75")
        XCTAssertEqual(editor.card.marketPrice, Decimal(75) / 100)
        XCTAssertEqual(editor.displayedMarket.price, Decimal(66) / 100)
        editor.loadPrintingOptions(forceRefresh: true)
        try await waitForRequests(2, pricing: provider)
        await provider.reject(1, with: URLError(.notConnectedToInternet))
        for _ in 0..<500 where editor.refreshingMarket { await Task.yield() }
        XCTAssertFalse(editor.refreshingMarket)
        XCTAssertEqual(editor.price, "0.75")
        XCTAssertEqual(editor.displayedMarket.price, Decimal(66) / 100)
        let flags = await provider.forceRefreshes
        XCTAssertEqual(flags, [false, true])
    }

    func testOpeningCatalogRefreshAddsPrintingsWithoutReplacingSavedQuote() async throws {
        let pricing = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: card(), pricing: pricing)
        model.loadPrintingOptions(); try await waitForRequests(1, pricing: pricing)
        XCTAssertEqual(model.price, "10"); XCTAssertEqual(model.card.identity.skuID, "100")
        XCTAssertFalse(model.priceLoading)
        await pricing.resolve(0, with: MarketQuote(marketPrice: 99, skuID: "999"), printings: ["Normal", "Reverse Holofoil"])
        await waitForPrintings(["Normal", "Reverse Holofoil"], model: model)
        XCTAssertEqual(model.card.printings, ["Normal", "Reverse Holofoil"])
        XCTAssertEqual(model.card.marketPrice, 10); XCTAssertEqual(model.price, "10")
        XCTAssertEqual(model.card.identity.skuID, "100")
    }

    func testLanguageOptionsRequireReturnedPriceEvidenceWithoutChangingSavedLanguageOrQuote() async throws {
        let service = ControlledEditorPricing()
        var saved = card(); saved.identity.language = "German"
        let model = CardEditorPricingModel(card: saved, pricing: service)
        XCTAssertTrue(model.languages.isEmpty)
        model.loadPrintingOptions(); try await waitForRequests(1, pricing: service)
        await service.resolve(0, with: nil, languages: ["JP"])
        await waitForLanguages(["Japanese"], model: model)
        XCTAssertEqual(model.card.identity.language, "German")
        XCTAssertEqual(model.card.marketPrice, 10); XCTAssertEqual(model.price, "10")
        XCTAssertEqual(model.card.identity.skuID, "100")
        let requests = await service.requests
        XCTAssertEqual(requests.count, 1, "One existing details response supplies all priced language choices")
    }

    func testChangingPrintingAndConditionClearsLanguagesAndRejectsLateAvailability() async throws {
        let service = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: card(), pricing: service)
        model.loadPrintingOptions(); try await waitForRequests(1, pricing: service)
        await service.resolve(0, with: MarketQuote(marketPrice: 0, skuID: "100"), languages: ["Japanese"])
        await waitForLanguages(["English", "Japanese"], model: model)
        model.changeIdentity { $0.printing = "Holofoil" }
        XCTAssertTrue(model.languages.isEmpty)
        try await waitForRequests(2, pricing: service)
        model.changeIdentity { $0.condition = "Damaged" }
        XCTAssertTrue(model.languages.isEmpty)
        try await waitForRequests(3, pricing: service)
        await service.resolve(2, with: MarketQuote(marketPrice: nil, skuID: "300"), languages: ["French"])
        await waitForIdle(model)
        await service.resolve(1, with: MarketQuote(marketPrice: 99, skuID: "200"), languages: ["German"])
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(model.languages, ["French"])
        XCTAssertEqual(model.card.identity.language, "English")
        XCTAssertEqual(model.card.identity.printing, "Holofoil")
        XCTAssertEqual(model.card.identity.condition, "Damaged")
        XCTAssertNil(model.card.marketPrice)
    }

    func testManualPriceDoesNotInventLanguageAvailabilityAndCancelledReplyCannotAddChoices() async throws {
        let service = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: card(), pricing: service)
        model.refreshPrice(); try await waitForRequests(1, pricing: service)
        await service.resolve(0, with: MarketQuote(marketPrice: nil, skuID: "100"), languages: ["Japanese"])
        await waitForIdle(model)
        XCTAssertEqual(model.languages, ["Japanese"])
        model.setPrice("50")
        XCTAssertEqual(model.languages, ["Japanese"], "A user-entered value does not prove an online language price")
        model.loadPrintingOptions(); try await waitForRequests(2, pricing: service)
        XCTAssertTrue(model.languages.isEmpty)
        model.cancelLookup()
        await service.resolve(1, with: MarketQuote(marketPrice: 99, skuID: "999"), languages: ["German"])
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(model.languages.isEmpty)
        XCTAssertEqual(model.card.identity.language, "English")
        XCTAssertEqual(model.card.marketPrice, 50)
    }

    func testCorrectedCardCannotKeepPreviousProductsLanguageChoicesAfterFailure() async throws {
        let service = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: card(), pricing: service)
        model.loadPrintingOptions(); try await waitForRequests(1, pricing: service)
        await service.resolve(0, with: MarketQuote(marketPrice: 0, skuID: "100"))
        await waitForLanguages(["English"], model: model)
        var replacement = card(); replacement.identity.productID = "p:999"
        model.replaceCard(with: replacement)
        XCTAssertTrue(model.languages.isEmpty)
        try await waitForRequests(2, pricing: service)
        await service.reject(1, with: URLError(.notConnectedToInternet)); await waitForIdle(model)
        XCTAssertTrue(model.languages.isEmpty)
        XCTAssertEqual(model.card.identity.productID, "p:999")
        XCTAssertEqual(model.card.identity.language, "English")
    }

    func testLateOpeningCatalogCannotReplaceNewConditionPrintingOptions() async throws {
        let pricing = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: card(), pricing: pricing)
        model.loadPrintingOptions(); try await waitForRequests(1, pricing: pricing)
        model.changeIdentity { $0.condition = "Damaged" }; try await waitForRequests(2, pricing: pricing)
        await pricing.resolve(1, with: MarketQuote(marketPrice: 2, skuID: "222"), printings: ["Normal", "Holofoil"])
        await waitForIdle(model)
        await pricing.resolve(0, with: MarketQuote(marketPrice: 99, skuID: "999"), printings: ["Old metadata"])
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(model.card.printings, ["Normal", "Holofoil"])
        XCTAssertEqual(model.card.marketPrice, 2); XCTAssertEqual(model.card.identity.skuID, "222")
        XCTAssertEqual(model.card.identity.condition, "Damaged")
    }

    func testOpeningCatalogAuthFailureKeepsSavedQuoteAndSuccessfulRetryClearsMessage() async throws {
        let pricing = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: card(), pricing: pricing)
        model.loadPrintingOptions(); try await waitForRequests(1, pricing: pricing)
        await pricing.reject(0, with: MarketPricingFailure.accessRejected(401))
        for _ in 0..<100 {
            if model.priceConnectionRequired { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.priceConnectionRequired); XCTAssertNotNil(model.priceMessage)
        XCTAssertEqual(model.price, "10"); XCTAssertEqual(model.card.marketPrice, 10)
        XCTAssertEqual(model.card.identity.skuID, "100")
        model.loadPrintingOptions(); try await waitForRequests(2, pricing: pricing)
        await pricing.resolve(1, with: MarketQuote(marketPrice: 99, skuID: "999"), printings: ["Normal", "Holofoil"])
        await waitForPrintings(["Normal", "Holofoil"], model: model)
        XCTAssertFalse(model.priceConnectionRequired); XCTAssertNil(model.priceMessage)
        XCTAssertEqual(model.price, "10"); XCTAssertEqual(model.card.marketPrice, 10)
        XCTAssertEqual(model.card.identity.skuID, "100")
    }

    func testLookupOnlyChangesDraftUntilExplicitInventorySave() async throws {
        let container = try ModelContainer(for: CardList.self, InventoryCard.self, ScanSession.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext, list = CardList(name: "Existing list")
        context.insert(list)
        try CardListService.add(card(), to: list, context: context); try context.save()
        let item = try XCTUnwrap(list.orderedCards.first), saved = item.snapshot
        let pricing = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: saved, pricing: pricing)
        model.changeIdentity { $0.condition = "Lightly Played" }
        try await waitForRequests(1, pricing: pricing)
        await pricing.resolve(0, with: MarketQuote(marketPrice: 5, skuID: "555")); await waitForIdle(model)
        XCTAssertEqual(item.snapshot, saved, "A fetched quote must not persist before Save")
        let id = item.id, addedAt = item.addedAt
        try CardListService.edit(item, card: model.card, quantity: item.quantity,
                                 cashOverride: nil, tradeOverride: nil, maximumOverride: nil, context: context)
        XCTAssertEqual(item.id, id); XCTAssertEqual(item.addedAt, addedAt)
        XCTAssertEqual(item.snapshot.identity.condition, "Lightly Played")
        XCTAssertEqual(item.snapshot.marketPrice, 5); XCTAssertEqual(item.snapshot.identity.skuID, "555")
    }

    func testCatalogCorrectionKeepsInventoryAndOffersUntilExplicitSaveWithoutMergingRows() async throws {
        let container = try ModelContainer(for: CardList.self, InventoryCard.self, ScanSession.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext, list = CardList(name: "Correct a saved match")
        context.insert(list)
        var saved = card()
        saved.identity.condition = "Lightly Played"; saved.identity.language = "Japanese"
        saved.identity.printing = "Holofoil"
        var replacement = saved
        replacement.identity.productID = "p:999"; replacement.identity.skuID = "999"
        replacement.identity.printing = "Normal"; replacement.identity.condition = "Near Mint"
        replacement.identity.language = "English"; replacement.name = "Correct catalog card"
        replacement.printings = ["Normal", "Holofoil"]; replacement.marketPrice = 999
        replacement.marketPriceMetadata = .init(source: .openAPI, fetchedAt: .now)
        try CardListService.add(saved, to: list, context: context)
        let item = try XCTUnwrap(list.orderedCards.first)
        item.quantity = 2; item.cashOverrideText = "6.5"; item.tradeOverrideText = "7"; item.maximumOverrideText = "8"
        var matchingRow = replacement
        matchingRow.identity.condition = saved.identity.condition
        matchingRow.identity.language = saved.identity.language
        matchingRow.identity.printing = saved.identity.printing
        matchingRow.identity.skuID = "555"
        try CardListService.add(matchingRow, to: list, context: context); try context.save()
        let rowIDs = list.orderedCards.map(\.id), addedAt = item.addedAt, listID = list.id

        let service = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: saved, pricing: service)
        model.replaceCard(with: replacement)
        XCTAssertEqual(item.snapshot, saved)
        XCTAssertNil(model.card.marketPrice); XCTAssertNil(model.card.identity.skuID)
        XCTAssertNil(model.card.marketPriceMetadata); XCTAssertEqual(model.price, "")
        try await waitForRequests(1, pricing: service)
        let requests = await service.requests
        XCTAssertEqual(requests[0].identity.productID, "p:999")
        XCTAssertEqual(requests[0].identity.condition, "Lightly Played")
        XCTAssertEqual(requests[0].identity.language, "Japanese")
        XCTAssertEqual(requests[0].identity.printing, "Holofoil")
        await service.resolve(0, with: MarketQuote(marketPrice: 5, skuID: "555")); await waitForIdle(model)
        XCTAssertEqual(item.snapshot, saved, "Correcting and pricing a draft must not save it")
        try CardListService.edit(item, card: model.card, quantity: item.quantity,
                                 cashOverride: item.cashOverrideText, tradeOverride: item.tradeOverrideText,
                                 maximumOverride: item.maximumOverrideText, context: context)
        XCTAssertEqual(list.id, listID); XCTAssertEqual(list.orderedCards.map(\.id), rowIDs)
        XCTAssertEqual(list.cards.count, 2); XCTAssertEqual(item.addedAt, addedAt)
        XCTAssertEqual(item.quantity, 2); XCTAssertEqual(item.cashOverrideText, "6.5")
        XCTAssertEqual(item.tradeOverrideText, "7"); XCTAssertEqual(item.maximumOverrideText, "8")
        XCTAssertEqual(item.snapshot.name, replacement.name); XCTAssertEqual(item.snapshot.marketPrice, 5)
        XCTAssertEqual(item.snapshot.identity.skuID, "555")
    }

    func testCatalogCorrectionUsesSupportedPrintingAndRejectsPreviousCardsLateQuote() async throws {
        let service = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: card(), pricing: service)
        model.refreshPrice(); try await waitForRequests(1, pricing: service)
        var replacement = card()
        replacement.identity.productID = "p:777"; replacement.name = "New match"
        replacement.identity.printing = "Holofoil"; replacement.printings = ["Holofoil"]
        model.replaceCard(with: replacement)
        try await waitForRequests(2, pricing: service)
        await service.resolve(1, with: MarketQuote(marketPrice: 7, skuID: "777"), printings: ["Holofoil"])
        await waitForIdle(model)
        await service.resolve(0, with: MarketQuote(marketPrice: 99, skuID: "999"), printings: ["Old printing"])
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(model.card.identity.productID, "p:777"); XCTAssertEqual(model.card.name, "New match")
        XCTAssertEqual(model.card.identity.printing, "Holofoil"); XCTAssertEqual(model.card.printings, ["Holofoil"])
        XCTAssertEqual(model.card.identity.skuID, "777"); XCTAssertEqual(model.card.marketPrice, 7)
        XCTAssertEqual(model.price, "7")
    }

    func testNavigationSuspendsAndResumesExactConditionQuoteWithoutSavingInventory() async throws {
        let container = try ModelContainer(for: CardList.self, InventoryCard.self, ScanSession.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext, list = CardList(name: "Retained navigation draft")
        context.insert(list)
        try CardListService.add(card(), to: list, context: context); try context.save()
        let item = try XCTUnwrap(list.orderedCards.first), saved = item.snapshot
        let service = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: saved, pricing: service)
        model.changeIdentity { $0.condition = "Lightly Played" }
        try await waitForRequests(1, pricing: service)

        model.suspendForNavigation()
        model.suspendForNavigation()
        XCTAssertFalse(model.priceLoading)
        XCTAssertEqual(model.card.identity.condition, "Lightly Played")
        await service.resolve(0, with: MarketQuote(marketPrice: 99, skuID: "stale"))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(model.card.marketPrice); XCTAssertNil(model.card.identity.skuID)
        let suspendedRequests = await service.requests
        XCTAssertEqual(suspendedRequests.count, 1, "Suspension must not request prices off screen")

        model.resumeAfterNavigation()
        try await waitForRequests(2, pricing: service)
        let requests = await service.requests, refreshes = await service.forceRefreshes
        XCTAssertEqual(requests[1].identity.condition, "Lightly Played")
        XCTAssertEqual(refreshes, [false, false])
        await service.resolve(1, with: MarketQuote(marketPrice: 7, skuID: "700"))
        await waitForIdle(model)
        XCTAssertEqual(model.card.marketPrice, 7); XCTAssertEqual(model.price, "7")
        XCTAssertEqual(model.card.identity.skuID, "700")
        XCTAssertEqual(item.snapshot, saved, "Returning to a retained draft must never save it")
        XCTAssertEqual(item.quantity, 1)
        XCTAssertFalse(context.hasChanges)
    }

    func testNavigationRetainsManualPriceAndSKUWhileRefreshingPrintingChoices() async throws {
        let service = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: card(), pricing: service)
        model.setPrice("7.50"); model.setSKU("manual-sku")
        model.suspendForNavigation()
        model.resumeAfterNavigation()
        try await waitForRequests(1, pricing: service)
        XCTAssertFalse(model.priceLoading)
        await service.resolve(0, with: MarketQuote(marketPrice: 99, skuID: "999"),
                              printings: ["Normal", "Reverse Holofoil"])
        await waitForPrintings(["Normal", "Reverse Holofoil"], model: model)
        XCTAssertEqual(model.price, "7.50")
        XCTAssertEqual(model.card.marketPrice, Decimal(string: "7.50"))
        XCTAssertEqual(model.card.identity.skuID, "manual-sku")
        let refreshes = await service.forceRefreshes
        XCTAssertEqual(refreshes, [false])
    }

    func testManualCorrectionAfterSuspensionCancelsRememberedQuoteRetry() async throws {
        let service = ControlledEditorPricing()
        let model = CardEditorPricingModel(card: card(), pricing: service)
        model.changeIdentity { $0.condition = "Damaged" }
        try await waitForRequests(1, pricing: service)
        model.suspendForNavigation()
        model.setPrice("3.25"); model.setSKU("corrected-sku")
        model.resumeAfterNavigation()
        try await waitForRequests(2, pricing: service)
        XCTAssertFalse(model.priceLoading, "A deliberate manual correction cancels the remembered exact-quote retry")
        await service.resolve(1, with: MarketQuote(marketPrice: 99, skuID: "999"), printings: ["Holofoil"])
        await waitForPrintings(["Holofoil"], model: model)
        await service.resolve(0, with: MarketQuote(marketPrice: 88, skuID: "888"))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(model.card.identity.condition, "Damaged")
        XCTAssertEqual(model.price, "3.25")
        XCTAssertEqual(model.card.marketPrice, Decimal(string: "3.25"))
        XCTAssertEqual(model.card.identity.skuID, "corrected-sku")
    }

    private func waitForRequests(_ count: Int, pricing: ControlledEditorPricing) async throws {
        for _ in 0..<100 {
            let received = await pricing.requests.count
            if received >= count { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Editor pricing request did not start"); throw URLError(.timedOut)
    }

    private func waitForIdle(_ model: CardEditorPricingModel) async {
        for _ in 0..<100 {
            if !model.priceLoading { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Editor pricing did not finish")
    }

    private func waitForPrintings(_ expected: [String], model: CardEditorPricingModel) async {
        for _ in 0..<100 {
            if model.card.printings == expected { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Editor printing options did not finish loading")
    }

    private func waitForLanguages(_ expected: [String], model: CardEditorPricingModel) async {
        for _ in 0..<100 {
            if model.languages == expected { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Editor language options did not finish loading")
    }
}

private actor ControlledEditorPricing: MarketPricing {
    private(set) var requests: [CardCandidate] = []
    private(set) var forceRefreshes: [Bool] = []
    private var pending: [CheckedContinuation<MarketDetails, Error>?] = []
    func quote(for card: CardCandidate) async throws -> MarketQuote? {
        try await details(for: card, candidates: [card], forceRefresh: false).quote
    }
    func details(for card: CardCandidate, candidates: [CardCandidate], forceRefresh: Bool) async throws -> MarketDetails {
        requests.append(card)
        forceRefreshes.append(forceRefresh)
        return try await withCheckedThrowingContinuation { pending.append($0) }
    }
    func resolve(_ index: Int, with quote: MarketQuote?, printings: [String] = [], languages: [String] = [], metadata: MarketPriceMetadata? = nil) {
        let continuation = pending[index]; pending[index] = nil
        continuation?.resume(returning: MarketDetails(quote: quote, printings: printings, metadata: metadata, pricedLanguages: languages))
    }
    func reject(_ index: Int, with error: Error) {
        let continuation = pending[index]; pending[index] = nil; continuation?.resume(throwing: error)
    }
}
