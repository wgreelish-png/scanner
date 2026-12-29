import XCTest
import SwiftData
@testable import CardShowScanner

@MainActor final class ManualCardSearchTests: XCTestCase {
    private func cache() throws -> (ScannerDatabaseCache, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return (ScannerDatabaseCache(directory: directory), directory)
    }
    private func tagged(_ value: Any) throws -> Data {
        var data = Data([0]); data.append(try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])); return data
    }
    private func row(_ id: Int, _ name: String, _ number: String = "1/102", _ set: String = "Triumphant", _ printing: String = "Normal") -> [Any] {
        ["p:\(id)", name, number, "TM", set, "", "https://cdn.tcgtracking.com/product/\(id)_400w.jpg",
         [["label": printing, "primary": true, "id": 777, "nm": 999]]]
    }
    private func install(_ rows: [[Any]], in cache: ScannerDatabaseCache, game: String = "tcgp:3", version: String = "first") async throws {
        let path = game.replacingOccurrences(of: ":", with: "-") + "/" + version + ".json"
        let directory = String(path.prefix(through: path.lastIndex(of: "/")!))
        try await cache.write("cur:" + game, data: tagged(path))
        try await cache.write("M:" + path, data: tagged(["v": 2, "shards": [["meta": version + "-meta", "n": rows.count]]]))
        try await cache.write("m:" + directory + version + "-meta", data: tagged(["k": 1, "refs": rows]))
    }
    func testNameSearchReturnsFiveDistinctPreviewCardsAndNeverCachedPrices() async throws {
        let (cache, directory) = try cache(); defer { try? FileManager.default.removeItem(at: directory) }
        var rows = (1...8).map { row($0, "Darkrai", "\($0)/102", "Set \($0)") }
        rows += [row(1, "Darkrai", "1/102", "Set 1", "Reverse Holofoil"), row(99, "Pikachu")]
        try await install(rows, in: cache)
        let results = try await CachedCardCatalog(cache: cache).search("darkrai", game: "Pokémon", limit: 100)
        XCTAssertEqual(results.count, 5); XCTAssertEqual(Set(results.map { $0.identity.productID }).count, 5)
        XCTAssertTrue(results.allSatisfy { $0.name == "Darkrai" && $0.imageURL != nil })
        XCTAssertTrue(results.allSatisfy { $0.marketPrice == nil && $0.identity.skuID == nil })
        XCTAssertEqual(results.first?.printings, ["Normal", "Reverse Holofoil"])
    }
    func testHostedLookupUsesExactProductIDsAndOnlyLocalFinishMetadata() async throws {
        let (cache, directory) = try cache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = CachedCardCatalog(cache: cache)
        let unavailable = await catalog.hostedProducts(game: "Pokémon", ids: [8])
        XCTAssertTrue(unavailable.isEmpty)

        var rows = (1...8).map { row($0, "Same art", "\($0)/102") }
        rows.append(row(8, "Same art", "8/102", "Triumphant", "Reverse Holofoil"))
        rows.append(["p:9", "No known finish", "9/102", "TM", "Triumphant"])
        rows.append(["t:10", "Another namespace", "10/102", "TM", "Triumphant"])
        try await install(rows, in: cache)
        let resolved = await catalog.hostedProducts(game: "Pokémon", ids: [1, 2, 3, 4, 5, 6, 8, 9, 10, 11])
        XCTAssertEqual(Set(resolved.keys), [1, 2, 3, 4, 5, 6, 8, 9])
        let exact = try XCTUnwrap(resolved[8])
        XCTAssertEqual(exact.identity.productID, "p:8")
        XCTAssertEqual(exact.number, "8/102")
        XCTAssertEqual(exact.printings, ["Normal", "Reverse Holofoil"])
        XCTAssertEqual(resolved[9]?.printings, [])
        XCTAssertTrue(resolved.values.allSatisfy { $0.identity.printing.isEmpty && $0.requiresPrintingSelection == true })
        XCTAssertTrue(resolved.values.allSatisfy { $0.marketPrice == nil && $0.identity.skuID == nil })
        let missingPack = await catalog.hostedProducts(game: "Magic: The Gathering", ids: [8])
        XCTAssertTrue(missingPack.isEmpty)

        // Clearing the default for hosted review must not alter ordinary search.
        let search = try await catalog.search("Same art", game: "Pokémon", filters: CardCatalogFilters(number: "8"))
        XCTAssertEqual(search.first?.identity.printing, "Normal")
        try await install([row(8, "Updated", "8/102", "New set", "Holofoil")], in: cache, version: "second")
        let updated = await catalog.hostedProducts(game: "Pokémon", ids: [8, 9])
        XCTAssertEqual(updated[8]?.printings, ["Holofoil"])
        XCTAssertNil(updated[9])
    }

    func testWhiteFlareMienfooBallPatternsKeepTheirOwnProductsAndPrintings() async throws {
        let (cache, directory) = try cache()
        defer { try? FileManager.default.removeItem(at: directory) }
        func whiteFlare(_ id: Int, _ name: String, _ print: String, number: String = "052/086") -> [Any] {
            ["p:\(id)", name, number, "WHT", "SV: White Flare", "", "", [["label": print, "primary": true]]]
        }
        var rows = (1...6).map { row($0, "Mienfoo", "052/086", "Another Pokémon Set") }
        rows += [
            whiteFlare(642164, "Mienfoo", "Normal"),
            whiteFlare(642164, "Mienfoo", "Reverse Holofoil"),
            whiteFlare(642334, "Mienfoo (Master Ball Pattern)", "Holofoil"),
            whiteFlare(642406, "Mienfoo (Poke Ball Pattern)", "Holofoil"),
            whiteFlare(642246, "Mienfoo - 133/086", "Holofoil", number: "133/086"),
            row(7, "Mienfoo (Master Ball Pattern)", "052/086", "Another Pokémon Set", "Holofoil")
        ]
        try await install(rows, in: cache)
        let catalog = CachedCardCatalog(cache: cache)
        for query in ["mienfoo pokeball", "Mienfoo Poké Ball Pattern", "Mienfoo Poke-Ball WHT", "mienfoo pokéball 52 white flare"] {
            let matches = try await catalog.search(query, game: "Pokémon")
            XCTAssertEqual(matches.map(\.identity.productID), ["p:642406"], query)
            XCTAssertEqual(matches.first?.name, "Mienfoo (Poke Ball Pattern)")
            XCTAssertEqual(matches.first?.identity.printing, "Holofoil")
            XCTAssertNil(matches.first?.identity.skuID)
        }
        let filters = CardCatalogFilters(set: "WHT", number: "52")
        let siblings = try await catalog.search("Mienfoo", game: "Pokémon", filters: filters)
        XCTAssertEqual(Set(siblings.map(\.identity.productID)), ["p:642164", "p:642334", "p:642406"])
        XCTAssertEqual(siblings.first { $0.identity.productID == "p:642164" }?.printings, ["Normal", "Reverse Holofoil"])
        let master = try await catalog.search("Mienfoo Masterball", game: "Pokémon", filters: filters)
        XCTAssertEqual(master.map(\.identity.productID), ["p:642334"])
    }
    func testWhiteFlarePatternSearchCanFillGapsOnlyForEnglishPokemon() async throws {
        let (cache, directory) = try cache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let regular = row(642164, "Mienfoo", "052/086", "SV: White Flare")
        let catalog = CachedCardCatalog(cache: cache)
        let packs = [
            [regular],
            [row(642246, "Mienfoo - 133/086", "133/086", "SV: White Flare", "Holofoil")],
            [row(642406, "Mienfoo", "052/086", "SV: White Flare", "Holofoil")]
        ]
        for (index, rows) in packs.enumerated() {
            try await install(rows, in: cache, version: "pack-\(index)")
            let matches = try await catalog.search("Mienfoo pokeball WHT", game: "Pokémon")
            XCTAssertEqual(matches.map(\.identity.productID), ["p:642406"])
            let match = try XCTUnwrap(matches.first)
            XCTAssertEqual(match.name, "Mienfoo (Poke Ball Pattern)")
            XCTAssertEqual(match.number, "052/086")
            XCTAssertEqual(match.printings, ["Holofoil"])
            XCTAssertNil(match.identity.skuID)
            XCTAssertNil(match.marketPrice)
        }
        try await install([regular], in: cache, game: "tcgp:1")
        let unrelated = try await catalog.search("Mienfoo pokeball", game: "Magic: The Gathering")
        XCTAssertTrue(unrelated.isEmpty)
    }

    func testWhiteFlareCatalogHasOnlyVerifiedVersionsAndNoDuplicateProducts() {
        let groups = PokemonPatternCatalog.families
        XCTAssertEqual(groups.count, 80)
        XCTAssertEqual(groups.filter { $0.count == 2 }.count, 8)
        let products = groups.flatMap { $0 }
        XCTAssertEqual(products.count, 232)
        XCTAssertEqual(Set(products.map(\.ref)).count, products.count)
        XCTAssertFalse(products.contains { $0.ref == "p:642246" })
    }

    func testNumberSetAndPartialNameNarrowLegendTopInsteadOfOtherDarkraiCards() async throws {
        let (cache, directory) = try cache(); defer { try? FileManager.default.removeItem(at: directory) }
        try await install([row(7001, "Darkrai & Cresselia LEGEND (Top)", "99/102"),
            row(7002, "Darkrai & Cresselia LEGEND (Bottom)", "100/102"), row(7003, "Darkrai", "199/200"),
            row(7004, "Darkrai", "099/102", "Other Set"), row(7005, "Pikachu", "99/102")], in: cache)
        let catalog = CachedCardCatalog(cache: cache)
        let refined = try await catalog.search("DÁRKRAI 99 triumphant", game: "Pokémon", limit: 5)
        XCTAssertEqual(refined.map { $0.identity.productID }, ["p:7001"])
        let exact = try await catalog.search("darkra top 99/102 TM", game: "Pokémon", limit: 5)
        XCTAssertEqual(exact.map { $0.identity.productID }, ["p:7001"])
        let bottom = try await catalog.search("darkrai 100", game: "Pokémon", limit: 5)
        XCTAssertEqual(bottom.map { $0.identity.productID }, ["p:7002"])
    }
    func testGameIsolationManifestUpdateAndCacheClearInvalidateResults() async throws {
        let (cache, directory) = try cache(); defer { try? FileManager.default.removeItem(at: directory) }
        try await install([row(1, "Darkrai")], in: cache)
        try await install([row(2, "Dark Ritual")], in: cache, game: "tcgp:1")
        let catalog = CachedCardCatalog(cache: cache)
        let magic = try await catalog.search("dark", game: "Magic: The Gathering", limit: 5)
        XCTAssertEqual(magic.map { $0.identity.productID }, ["p:2"])
        let pokemon = try await catalog.search("dark", game: "Pokémon", limit: 5)
        XCTAssertEqual(pokemon.map { $0.identity.productID }, ["p:1"])
        try await install([row(3, "Darkrai ex")], in: cache, version: "second")
        let updated = try await catalog.search("dark", game: "Pokémon", limit: 5)
        XCTAssertEqual(updated.map { $0.identity.productID }, ["p:3"])
        try await cache.clear()
        do { _ = try await catalog.search("dark", game: "Pokémon", limit: 5); XCTFail("Cleared data must not be served from memory") }
        catch { XCTAssertTrue(error is CardCatalogFailure) }
    }
    func testPrefixedCardNumbersCanRefineNamesWithoutBreakingNamesContainingDigits() async throws {
        let (cache, directory) = try cache(); defer { try? FileManager.default.removeItem(at: directory) }
        try await install([row(1, "Mimikyu", "TG01/TG30"), row(2, "Mimikyu", "TG02/TG30"), row(3, "Porygon2", "147/200")], in: cache)
        let catalog = CachedCardCatalog(cache: cache)
        let trainer = try await catalog.search("mimikyu tg1", game: "Pokémon", limit: 5)
        XCTAssertEqual(trainer.map { $0.identity.productID }, ["p:1"])
        let named = try await catalog.search("porygon2", game: "Pokémon", limit: 5)
        XCTAssertEqual(named.map { $0.identity.productID }, ["p:3"])
    }
    func testIncompleteMetadataDoesNotPretendToBeTheCompleteCatalog() async throws {
        let (cache, directory) = try cache(); defer { try? FileManager.default.removeItem(at: directory) }
        try await cache.write("cur:tcgp:3", data: tagged("pokemon/first.json"))
        try await cache.write("M:pokemon/first.json", data: tagged(["v": 2, "shards": [["meta": "missing"]]]))
        do { _ = try await CachedCardCatalog(cache: cache).search("darkrai", game: "Pokémon", limit: 5); XCTFail("Missing metadata must be visible") }
        catch { XCTAssertTrue(error is CardCatalogFailure) }
    }
    func testLegacyNativeMetadataCanBeSearchedWithoutStartingHashEngine() async throws {
        let (cache, directory) = try cache(); defer { try? FileManager.default.removeItem(at: directory) }
        try await cache.write("index", data: tagged(["games": ["tcgp:3": ["ver": "old"]]]))
        let refs = try JSONSerialization.data(withJSONObject: [row(9, "Darkrai", "9/102")])
        let count = refs.count
        var native = Data([2, UInt8((count >> 24) & 255), UInt8((count >> 16) & 255), UInt8((count >> 8) & 255), UInt8(count & 255)])
        native.append(refs); native.append(Data([1, 2, 3]))
        try await cache.write("tcgp:3@old", data: native)
        let cards = try await CachedCardCatalog(cache: cache).search("darkrai", game: "Pokémon", limit: 5)
        XCTAssertEqual(cards.map { $0.identity.productID }, ["p:9"])
    }
    func testMalformedRowsAreSkippedAndUnsafeImagesDoNotBecomePreviewURLs() async throws {
        let (cache, directory) = try cache(); defer { try? FileManager.default.removeItem(at: directory) }
        var unsafe = row(3, "Darkrai"); unsafe[6] = "javascript:alert(1)"
        var thumbnail = row(4, "Darkrai"); thumbnail[6] = "https://cdn.tcgtracking.com/product/4_200w.jpg"
        try await install([["bad", "Darkrai"], row(2, ""), unsafe, thumbnail], in: cache)
        let cards = try await CachedCardCatalog(cache: cache).search("darkrai", game: "Pokémon", limit: 5)
        XCTAssertEqual(cards.count, 2); XCTAssertEqual(cards[0].imageURL?.scheme, "https")
        XCTAssertEqual(cards[0].imageURL?.host, "cdn.tcgtracking.com")
        XCTAssertEqual(cards.first { $0.identity.productID == "p:4" }?.imageURL?.lastPathComponent, "4_400w.jpg")
    }
    func testLatestTypedQueryWinsWhenOlderSearchFinishesLater() async throws {
        let catalog = ControlledCardCatalog(), model = ManualCardSearchModel(game: "Pokémon", catalog: catalog, debounce: .zero)
        model.updateQuery("darkrai"); try await requests(1, catalog)
        model.updateQuery("darkrai 99"); try await requests(2, catalog)
        let chosen = card(99)
        await catalog.resolve(1, with: [chosen]); await idle(model)
        await catalog.resolve(0, with: [card(1)])
        for _ in 0..<15 { await Task.yield() }
        XCTAssertEqual(model.results.map { $0.identity.productID }, [chosen.identity.productID])
        XCTAssertEqual(model.query, "darkrai 99"); XCTAssertNil(model.error)
        model.cancel()
    }
    func testCancelledSearchCannotChangeItsResultsOnReturn() async throws {
        let catalog = ControlledCardCatalog(), model = ManualCardSearchModel(game: "Pokémon", catalog: catalog, debounce: .zero)
        model.updateQuery("darkrai"); try await requests(1, catalog); model.cancel()
        await catalog.resolve(0, with: [card(1)])
        for _ in 0..<15 { await Task.yield() }
        XCTAssertTrue(model.results.isEmpty); XCTAssertFalse(model.isSearching)
    }
    func testChoosingCardCancelsInFlightTypeaheadAndLateResultsUntilBack() async throws {
        let catalog = ControlledCardCatalog(), model = ManualCardSearchModel(game: "Pokémon", catalog: catalog, debounce: .zero)
        model.updateQuery("darkrai"); try await requests(1, catalog)
        await catalog.resolve(0, with: [card(1)]); await idle(model)
        model.updateQuery("darkrai 99"); try await requests(2, catalog)
        model.suspendForSelection()
        XCTAssertTrue(model.isSuspendedForSelection); XCTAssertFalse(model.isSearching)
        await catalog.resolve(1, with: [card(99)])
        for _ in 0..<15 { await Task.yield() }
        XCTAssertEqual(model.results.map { $0.identity.productID }, ["p:1"], "Late search cannot replace the selection snapshot")
        model.updateQuery("darkrai 100")
        for _ in 0..<15 { await Task.yield() }
        let pausedCount = await catalog.count
        XCTAssertEqual(pausedCount, 2, "Editing/notifications behind confirmation must not start searches")
        model.resumeAfterSelection(); try await requests(3, catalog)
        await catalog.resolve(2, with: [card(100)]); await idle(model)
        XCTAssertEqual(model.query, "darkrai 100")
        XCTAssertEqual(model.results.map { $0.identity.productID }, ["p:100"])
    }

    func testBackPreservesCompletedResultsQueryAndFiltersWithoutRepeatingSearch() async throws {
        let catalog = RecordingFilteredManualCatalog(card: card(99))
        let model = ManualCardSearchModel(game: "Pokémon", catalog: catalog, debounce: .zero)
        model.updateQuery("darkrai"); await idle(model)
        model.updateSetFilter("Triumphant"); await idle(model)
        model.updateNumberFilter("99/102"); await idle(model)
        let before = await catalog.requests
        XCTAssertEqual(before.last?.query, "darkrai")
        XCTAssertEqual(before.last?.filters, CardCatalogFilters(set: "Triumphant", number: "99/102"))
        model.suspendForSelection()
        model.updateQuery("darkrai"); model.updateSetFilter("Triumphant"); model.updateNumberFilter("99/102")
        model.resumeAfterSelection()
        for _ in 0..<15 { await Task.yield() }
        let after = await catalog.requests
        XCTAssertEqual(after.count, before.count)
        XCTAssertEqual(model.query, "darkrai")
        XCTAssertEqual(model.filters, CardCatalogFilters(set: "Triumphant", number: "99/102"))
        XCTAssertEqual(model.results.map { $0.identity.productID }, ["p:99"])
        XCTAssertFalse(model.isSearching)
        model.clearFilters(); await idle(model)
        XCTAssertTrue(model.filters.isEmpty)
        let cleared = await catalog.requests
        XCTAssertEqual(cleared.last?.filters, CardCatalogFilters())
    }

    func testManualSelectionDefaultsToNMAndOnlyExplicitAddPersistsExactZeroQuote() async throws {
        let container = try store(), context = container.mainContext, list = CardList(name: "Manual")
        context.insert(list); try context.save()
        var candidate = card(99); candidate.identity.condition = "Damaged"; candidate.marketPrice = 999; candidate.identity.skuID = "999"
        let model = ManualCardAddModel(card: candidate, pricing: ExactManualPricing())
        XCTAssertEqual(model.pricing.card.identity.condition, "Near Mint"); XCTAssertNil(model.pricing.card.marketPrice)
        XCTAssertEqual(list.quantity, 0)
        model.pricing.changeIdentity { $0.condition = "Lightly Played" }
        await priceIdle(model.pricing)
        XCTAssertEqual(model.pricing.card.marketPrice, 0); XCTAssertEqual(model.pricing.card.identity.skuID, "222")
        XCTAssertEqual(list.quantity, 0)
        XCTAssertTrue(model.add(to: list, context: context)); XCTAssertFalse(model.add(to: list, context: context))
        XCTAssertEqual(list.quantity, 1); XCTAssertEqual(list.orderedCards[0].snapshot.marketPrice, 0)
        XCTAssertEqual(list.orderedCards[0].snapshot.identity.condition, "Lightly Played")
        XCTAssertEqual(list.orderedCards[0].snapshot.identity.skuID, "222"); XCTAssertEqual(list.unpricedQuantity, 0)
        let next = ManualCardAddModel(card: candidate, pricing: ExactManualPricing())
        XCTAssertTrue(next.add(to: list, context: context)); XCTAssertEqual(list.cards.count, 2)
        XCTAssertEqual(list.orderedCards.map(\.quantity), [1, 1]); XCTAssertNotEqual(list.orderedCards[0].id, list.orderedCards[1].id)
        XCTAssertEqual(next.pricing.card.identity.condition, "Near Mint")
    }
    func testCameraSearchUsesItsConditionForEachCardAndSavesReviewOverride() async throws {
        let container = try store(), context = container.mainContext, list = CardList(name: "Camera")
        context.insert(list); try context.save()
        var candidate = card(99)
        candidate.marketPrice = 99; candidate.identity.skuID = "999"
        candidate.printingQuotes = [.init(label: "Normal", skuID: "999", marketPrice: 99)]
        let first = ManualCardAddModel(card: candidate, pricing: ExactManualPricing(), initialCondition: "Lightly Played")
        XCTAssertEqual(first.pricing.card.identity.condition, "Lightly Played")
        XCTAssertNil(first.pricing.card.marketPrice)
        XCTAssertNil(first.pricing.card.identity.skuID)
        XCTAssertNil(first.pricing.card.printingQuotes)
        first.pricing.loadInitialPrice(); await priceIdle(first.pricing)
        XCTAssertEqual(first.pricing.card.marketPrice, 0)
        XCTAssertEqual(first.pricing.card.identity.skuID, "222")
        first.pricing.changeIdentity { $0.condition = "Near Mint" }
        await priceIdle(first.pricing)
        XCTAssertTrue(first.add(to: list, context: context))
        let second = ManualCardAddModel(card: candidate, pricing: ExactManualPricing(), initialCondition: "Lightly Played")
        second.pricing.loadInitialPrice(); await priceIdle(second.pricing)
        XCTAssertTrue(second.add(to: list, context: context))
        let saved = list.orderedCards.map(\.snapshot)
        XCTAssertEqual(saved.map(\.identity.condition), ["Near Mint", "Lightly Played"])
        XCTAssertEqual(saved.map(\.identity.skuID), ["111", "222"])
        XCTAssertEqual(saved.map(\.marketPrice), [10, 0])
    }

    func testManualCameraSearchRetainsConditionWithoutATCGplayerProduct() async throws {
        let container = try store(), context = container.mainContext, list = CardList(name: "Unpriced")
        context.insert(list); try context.save()
        var candidate = card(99)
        candidate.identity.productID = "t:99"
        candidate.identity.skuID = "999"; candidate.marketPrice = 99
        let add = ManualCardAddModel(card: candidate, initialCondition: "Heavily Played")
        add.pricing.loadInitialPrice(); await priceIdle(add.pricing)
        XCTAssertTrue(add.add(to: list, context: context))
        let saved = try XCTUnwrap(list.orderedCards.first?.snapshot)
        XCTAssertEqual(saved.identity.productID, "t:99")
        XCTAssertEqual(saved.identity.condition, "Heavily Played")
        XCTAssertNil(saved.marketPrice); XCTAssertNil(saved.identity.skuID)
    }

    func testManualRescanUsesTheSavedConditionAndAllowsAnOverrideBeforeAdding() async throws {
        let container = try store(), context = container.mainContext
        let draft = try SessionService.prepareDraft(game: "Pokémon", rememberGame: false)
        var candidate = card(99)
        candidate.identity.skuID = "111"
        candidate.marketPrice = 10
        candidate.printingQuotes = [.init(label: "Normal", skuID: "111", marketPrice: 10)]
        let model = ManualCardAddModel(card: candidate, pricing: ExactManualPricing(), rescanConditions: { _ in
            [.init(condition: "Lightly Played", quantity: 3)]
        })
        XCTAssertEqual(model.pricing.card.identity.condition, "Lightly Played")
        XCTAssertNil(model.pricing.card.identity.skuID)
        XCTAssertNil(model.pricing.card.printingQuotes)
        XCTAssertFalse(model.needsConditionChoice)
        model.loadInitialPrice()
        await priceIdle(model.pricing)
        XCTAssertEqual(model.pricing.card.identity.skuID, "222")
        model.chooseCondition("Near Mint")
        await priceIdle(model.pricing)
        XCTAssertTrue(model.add(to: draft.list, context: context, draft: draft, usesIsolatedDraft: true))
        let added = try XCTUnwrap(draft.list.orderedCards.first?.snapshot)
        XCTAssertEqual(added.identity.condition, "Near Mint")
        XCTAssertEqual(added.identity.skuID, "111")
        XCTAssertEqual(added.marketPrice, 10)
    }

    func testManualRescanRechecksPrintingAndRequiresExplicitChoiceEvenForDefaultCondition() async throws {
        let container = try store(), context = container.mainContext
        let draft = try SessionService.prepareDraft(game: "Pokémon", rememberGame: false)
        var candidate = card(99)
        candidate.printings = ["Normal", "Reverse Holofoil", "Holofoil"]
        var holo = candidate
        holo.identity.printing = "Holofoil"
        let stock = RescanConditionIndex(inventory: [
            ShowInventoryItem(card: candidate.withCondition("Lightly Played"), quantity: 1),
            ShowInventoryItem(card: holo.withCondition("Lightly Played"), quantity: 1),
            ShowInventoryItem(card: holo, quantity: 1)
        ], location: .topLoaders)
        let model = ManualCardAddModel(card: candidate, pricing: ExactManualPricing(), rescanConditions: stock.options(for:))
        model.loadInitialPrice()
        await priceIdle(model.pricing)
        XCTAssertEqual(model.pricing.card.identity.skuID, "222")
        model.changePrinting("Reverse Holofoil")
        await priceIdle(model.pricing)
        XCTAssertEqual(model.pricing.card.identity.condition, "Near Mint")
        XCTAssertEqual(model.pricing.card.identity.skuID, "111")
        model.changePrinting("Holofoil")
        model.loadInitialPrice()
        XCTAssertTrue(model.needsConditionChoice)
        XCTAssertFalse(model.pricing.priceLoading)
        XCTAssertNil(model.pricing.card.identity.skuID)
        XCTAssertNil(model.pricing.card.marketPrice)
        XCTAssertFalse(model.add(to: draft.list, context: context, draft: draft, usesIsolatedDraft: true))
        XCTAssertFalse(draft.isCommitted)
        model.chooseCondition("Near Mint")
        await priceIdle(model.pricing)
        XCTAssertFalse(model.needsConditionChoice)
        XCTAssertTrue(model.add(to: draft.list, context: context, draft: draft, usesIsolatedDraft: true))
        let added = try XCTUnwrap(draft.list.orderedCards.first?.snapshot)
        XCTAssertEqual(added.identity.printing, "Holofoil")
        XCTAssertEqual(added.identity.condition, "Near Mint")
        XCTAssertEqual(added.identity.skuID, "111")
        XCTAssertEqual(added.marketPrice, 10)
        stock.refresh(from: draft.list)
        let next = ManualCardAddModel(card: holo, pricing: ExactManualPricing(), rescanConditions: stock.options(for:))
        XCTAssertFalse(next.needsConditionChoice)
        XCTAssertEqual(next.pricing.card.identity.condition, "Lightly Played")
    }

    func testManualPrintingEditOutsideRescanKeepsOwnersChoice() async {
        var candidate = card(99)
        candidate.printings = ["Normal", "Holofoil"]
        let model = ManualCardAddModel(card: candidate, pricing: ExactManualPricing())
        model.chooseCondition("Moderately Played")
        model.changePrinting("Holofoil")
        await priceIdle(model.pricing)
        XCTAssertEqual(model.pricing.card.identity.condition, "Moderately Played")
        XCTAssertFalse(model.needsConditionChoice)
    }

    func testSearchingAndReviewingForAnUncommittedScanDoNotCreateSavedModels() async throws {
        let container = try store(), context = container.mainContext
        let draft = try SessionService.prepareDraft(game: "Pokémon")
        let catalog = ControlledCardCatalog()
        let search = ManualCardSearchModel(game: "Pokémon", catalog: catalog, debounce: .zero)
        search.updateQuery("darkrai"); try await requests(1, catalog)
        await catalog.resolve(0, with: [card(99)]); await idle(search)
        let selection = ManualCardAddModel(card: try XCTUnwrap(search.results.first), pricing: ExactManualPricing())
        selection.pricing.refreshPrice(); await priceIdle(selection.pricing)
        search.cancel()
        try context.save()

        XCTAssertFalse(draft.isCommitted)
        XCTAssertEqual(draft.list.quantity, 0)
        XCTAssertFalse(selection.isSaved)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<CardList>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ScanSession>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<InventoryCard>()), 0)
    }
    func testFirstManualAddCommitsDraftAndLaterAddsUseTheSameSavedList() async throws {
        let container = try store(), context = container.mainContext
        let draft = try SessionService.prepareDraft(game: "Pokémon")
        let openedList = draft.list, listID = draft.list.id, sessionID = draft.session.id
        let first = ManualCardAddModel(card: card(99), pricing: ExactManualPricing())
        first.pricing.changeIdentity { $0.condition = "Lightly Played" }; await priceIdle(first.pricing)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CardList>()), 0)

        XCTAssertTrue(first.add(to: openedList, context: context, draft: draft))
        XCTAssertFalse(first.add(to: openedList, context: context, draft: draft), "A repeated confirmation must not add twice")
        XCTAssertTrue(draft.isCommitted)
        XCTAssertEqual(draft.list.id, listID); XCTAssertEqual(draft.session.id, sessionID)
        XCTAssertEqual(draft.list.orderedCards.first?.snapshot.marketPrice, 0)
        XCTAssertEqual(draft.list.orderedCards.first?.snapshot.identity.condition, "Lightly Played")
        XCTAssertNil(draft.list.orderedCards.first?.inventoryLocation)

        // The sheet may still hold its original, uninserted list argument.
        // Its shared draft must resolve the promoted list for a later Add.
        let next = ManualCardAddModel(card: card(100), pricing: ExactManualPricing())
        XCTAssertTrue(next.add(to: openedList, context: context, draft: draft))
        XCTAssertEqual(draft.list.orderedCards.map { $0.snapshot.identity.productID }, ["p:99", "p:100"])
        XCTAssertEqual(draft.list.orderedCards.map(\.quantity), [1, 1])
        XCTAssertEqual(draft.session.addedQuantity, 2)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<CardList>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ScanSession>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<InventoryCard>()), 2)
    }
    func testManualAddUsesTheCurrentGameOfACommittedIsolatedDraft() throws {
        let stagedContainer = try store(), regularContainer = try store()
        let context = stagedContainer.mainContext
        let draft = try SessionService.prepareDraft(game: "Pokémon", rememberGame: false)
        try SessionService.commitDraft(draft, card: card(99), context: context)
        let game = "Magic: The Gathering"
        draft.session.game = game
        try context.save()

        var magic = card(100)
        magic.identity.game = game
        let ordinary = ManualCardAddModel(card: magic, pricing: ExactManualPricing())
        XCTAssertFalse(ordinary.add(to: draft.list, context: context, draft: draft))
        XCTAssertEqual(draft.list.quantity, 1)

        let staged = ManualCardAddModel(card: magic, pricing: ExactManualPricing())
        XCTAssertFalse(staged.add(to: draft.list, context: regularContainer.mainContext,
            draft: draft, usesIsolatedDraft: true))
        XCTAssertTrue(staged.add(to: draft.list, context: context, draft: draft, usesIsolatedDraft: true))
        XCTAssertEqual(draft.list.orderedCards.map { $0.snapshot.identity.game }, ["Pokémon", game])
        XCTAssertEqual(draft.session.addedQuantity, 2)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CardList>()), 1)
        XCTAssertEqual(try regularContainer.mainContext.fetchCount(FetchDescriptor<CardList>()), 0)
    }

    func testFailedFirstManualAddKeepsDraftUnsavedAndSelectionRetryable() async throws {
        let container = try store(), context = container.mainContext
        let draft = try SessionService.prepareDraft(game: "Pokémon")
        let openedList = draft.list, listID = draft.list.id, sessionID = draft.session.id
        var calls = 0
        let model = ManualCardAddModel(card: card(99), pricing: ExactManualPricing(), saveCard: { card, session, list, context, ref, location in
            calls += 1
            if calls == 1 {
                try CardListService.add(card, to: list, context: context, inventoryLocation: location); session.record(card)
                throw URLError(.cannotWriteToFile)
            }
            try SessionService.add(card, session: session, list: list, context: context, recognitionRef: ref, inventoryLocation: location)
        })
        model.pricing.changeIdentity { $0.condition = "Lightly Played" }; await priceIdle(model.pricing)

        XCTAssertFalse(model.add(to: openedList, context: context, draft: draft, inventoryLocation: .binder))
        XCTAssertFalse(draft.isCommitted); XCTAssertFalse(model.isSaved); XCTAssertNotNil(model.error)
        XCTAssertEqual(draft.list.id, listID); XCTAssertEqual(draft.session.id, sessionID)
        XCTAssertEqual(draft.list.quantity, 0); XCTAssertEqual(draft.session.addedQuantity, 0)
        XCTAssertEqual(model.pricing.card.identity.condition, "Lightly Played")
        XCTAssertEqual(model.pricing.card.identity.skuID, "222")
        try context.save()
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<CardList>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ScanSession>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<InventoryCard>()), 0)

        XCTAssertTrue(model.add(to: openedList, context: context, draft: draft, inventoryLocation: .binder))
        XCTAssertTrue(draft.isCommitted); XCTAssertTrue(model.isSaved); XCTAssertNil(model.error)
        XCTAssertEqual(calls, 2); XCTAssertEqual(draft.list.quantity, 1)
        XCTAssertEqual(draft.list.orderedCards.first?.inventoryLocation, .binder)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<CardList>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ScanSession>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<InventoryCard>()), 1)
    }
    func testManualAddConfirmsSessionSwitchAndPreservesExistingListAndOffers() async throws {
        let container = try store(), context = container.mainContext
        let session = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: session, context: context))
        try SessionService.add(card(1), session: session, list: list, context: context)
        try SessionService.saveOffer(session, list: list, context: context)
        let offers = session.savedOffersData, identity = session.id
        try SessionService.finish(session, context: context)
        let other = try SessionService.start(game: "Pokémon", context: context)
        let model = ManualCardAddModel(card: card(99), pricing: ExactManualPricing())
        XCTAssertFalse(model.add(to: list, context: context)); XCTAssertTrue(model.needsSessionSwitch)
        XCTAssertTrue(other.isActive); XCTAssertFalse(session.isActive); XCTAssertEqual(list.quantity, 1)
        XCTAssertTrue(model.add(to: list, context: context, finishingOtherSession: true))
        XCTAssertEqual(session.id, identity); XCTAssertTrue(session.isActive); XCTAssertFalse(other.isActive)
        XCTAssertEqual(session.savedOffersData, offers); XCTAssertEqual(list.quantity, 2)
        XCTAssertEqual(list.orderedCards.map { $0.snapshot.identity.productID }, ["p:1", "p:99"])
    }
    func testUnavailableOnlineQuoteCanOnlyBeSavedAsExplicitlyUnpriced() async throws {
        let container = try store(), context = container.mainContext, list = CardList(name: "Offline")
        context.insert(list); try context.save()
        var candidate = card(99); candidate.marketPrice = 999; candidate.identity.skuID = "999"
        let model = ManualCardAddModel(card: candidate, pricing: UnavailableManualPricing())
        model.pricing.refreshPrice(); await priceIdle(model.pricing)
        XCTAssertNil(model.pricing.card.marketPrice); XCTAssertNil(model.pricing.card.identity.skuID)
        XCTAssertTrue(model.pricing.priceMessage?.contains("without a market value") == true)
        XCTAssertEqual(list.quantity, 0)
        XCTAssertTrue(model.add(to: list, context: context)); XCTAssertEqual(list.quantity, 1)
        XCTAssertNil(list.orderedCards[0].snapshot.marketPrice); XCTAssertEqual(list.unpricedQuantity, 1)
    }
    func testManualAddFailureRetainsSelectionsAndRetryAddsOnlyOneRow() async throws {
        let container = try store(), context = container.mainContext, list = CardList(name: "Retry")
        context.insert(list); try context.save()
        var calls = 0
        let model = ManualCardAddModel(card: card(99), pricing: ExactManualPricing(), saveCard: { card, session, list, context, ref, location in
            calls += 1
            if calls == 1 {
                try CardListService.add(card, to: list, context: context, inventoryLocation: location); session.record(card)
                throw URLError(.cannotWriteToFile)
            }
            try SessionService.add(card, session: session, list: list, context: context, recognitionRef: ref, inventoryLocation: location)
        })
        model.pricing.changeIdentity { $0.condition = "Lightly Played" }; await priceIdle(model.pricing)
        XCTAssertFalse(model.add(to: list, context: context)); XCTAssertFalse(model.isSaved); XCTAssertNotNil(model.error)
        XCTAssertEqual(list.quantity, 0); XCTAssertEqual(try context.fetchCount(FetchDescriptor<InventoryCard>()), 0)
        XCTAssertEqual(model.pricing.card.identity.condition, "Lightly Played"); XCTAssertEqual(model.pricing.card.identity.skuID, "222")
        XCTAssertTrue(model.add(to: list, context: context)); XCTAssertTrue(model.isSaved); XCTAssertNil(model.error)
        XCTAssertEqual(list.quantity, 1); XCTAssertEqual(calls, 2)
    }

    private func card(_ id: Int) -> CardCandidate {
        CardCandidate(identity: CardIdentity(game: "Pokémon", productID: "p:\(id)", printing: "Normal"),
            name: "Darkrai", set: "Triumphant", number: "\(id)/102", confidence: 0, printings: ["Normal"])
    }
    private func store() throws -> ModelContainer {
        try ModelContainer(for: CardList.self, InventoryCard.self, ScanSession.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }
    private func requests(_ count: Int, _ catalog: ControlledCardCatalog) async throws {
        for _ in 0..<100 {
            let value = await catalog.count
            if value >= count { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Search did not start"); throw URLError(.timedOut)
    }
    private func idle(_ model: ManualCardSearchModel) async {
        for _ in 0..<100 { if !model.isSearching { return }; try? await Task.sleep(for: .milliseconds(10)) }
        XCTFail("Search did not finish")
    }
    private func priceIdle(_ model: CardEditorPricingModel) async {
        for _ in 0..<100 { if !model.priceLoading { return }; try? await Task.sleep(for: .milliseconds(10)) }
        XCTFail("Price did not finish")
    }
}

private actor ControlledCardCatalog: CardCatalogSearching {
    var count: Int { pending.count }
    private var pending: [CheckedContinuation<[CardCandidate], Error>?] = []
    func search(_ query: String, game: String, limit: Int) async throws -> [CardCandidate] {
        try await withCheckedThrowingContinuation { pending.append($0) }
    }
    func resolve(_ index: Int, with value: [CardCandidate]) { let item = pending[index]; pending[index] = nil; item?.resume(returning: value) }
}
private struct ExactManualPricing: MarketPricing {
    func quote(for card: CardCandidate) async throws -> MarketQuote? {
        MarketQuote(marketPrice: card.identity.condition == "Near Mint" ? 10 : 0, skuID: card.identity.condition == "Near Mint" ? "111" : "222")
    }
}
private struct UnavailableManualPricing: MarketPricing {
    func quote(for card: CardCandidate) async throws -> MarketQuote? { throw URLError(.notConnectedToInternet) }
}

private actor RecordingFilteredManualCatalog: CardCatalogSearching {
    struct Request: Sendable { let query: String; let filters: CardCatalogFilters }
    let card: CardCandidate
    private(set) var requests: [Request] = []
    init(card: CardCandidate) { self.card = card }
    func search(_ query: String, game: String, limit: Int) async throws -> [CardCandidate] {
        try await search(query, game: game, limit: limit, filters: .init())
    }
    func search(_ query: String, game: String, limit: Int, filters: CardCatalogFilters) async throws -> [CardCandidate] {
        try Task.checkCancellation(); requests.append(.init(query: query, filters: filters)); return [card]
    }
}
