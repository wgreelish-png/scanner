import XCTest
@testable import CardShowScanner

final class ShowInventorySortTests: XCTestCase {
    private func item(_ index: Int, name: String = "Same card", set: String = "Set A", number: String = "1",
                      price: Decimal? = 10, quantity: Int = 1, date: TimeInterval = 100,
                      game: String = "Pokémon") -> ShowInventoryItem {
        let card = CardCandidate(identity: .init(game: game, productID: "p:42", printing: "Normal"),
            name: name, set: set, number: number, marketPrice: price, confidence: 100, printings: ["Normal"])
        return ShowInventoryItem(id: UUID(uuidString: String(format: "10000000-0000-0000-0000-%012d", index))!,
            card: card, quantity: quantity, acquiredAt: Date(timeIntervalSince1970: date))
    }

    func testSelectionMarketUsesCopiesAcrossLocationsAndSkipsUnusableQuotes() {
        var split = item(1, price: 35, quantity: 3)
        split.setAllocation([.topLoaders: 2, .binder: 1])
        let top = ShowInventorySelectionKey(lotID: split.id, location: .topLoaders)
        let binder = ShowInventorySelectionKey(lotID: split.id, location: .binder)
        let other = item(2, price: 5)
        let second = ShowInventorySelectionKey(lotID: other.id, location: .topLoaders)
        let inventory = [split, other]
        XCTAssertEqual(ShowInventorySelection.marketValue([top: 1, second: 1], inventory: inventory), 40)
        XCTAssertEqual(ShowInventorySelection.marketValue([top: 2, binder: 1], inventory: inventory), 105)
        XCTAssertNil(ShowInventorySelection.marketValue([top: 3], inventory: inventory))
        XCTAssertNil(ShowInventorySelection.marketValue([second: 1], inventory: [split]))
        XCTAssertNil(ShowInventorySelection.marketValue([top: 1, second: 1], inventory: [split, item(2, price: nil)]))
        XCTAssertEqual(ShowInventorySelection.marketValue([second: 1], inventory: [item(2, price: 0)]), 0)
        XCTAssertNil(ShowInventorySelection.marketValue([:], inventory: inventory))
    }

    func testInventoryCopyLabels() {
        XCTAssertEqual(ShowInventorySelection.copyCount(0), "0 copies")
        XCTAssertEqual(ShowInventorySelection.copyCount(1), "1 copy")
        XCTAssertEqual(ShowInventorySelection.copyCount(2), "2 copies")
    }

    func testMarketSortUsesPerCardDecimalPriceAndKeepsUnknownLastInBothDirections() {
        let missing = item(1, price: nil), zero = item(2, price: 0, quantity: 100)
        let high = item(3, price: Decimal(string: "10.000002"))
        let low = item(4, price: Decimal(string: "10.000001"), quantity: 50)
        let source = [missing, high, zero, low]
        XCTAssertEqual(ShowInventorySort.marketAscending.sorted(source).map(\.id), [zero, low, high, missing].map(\.id))
        XCTAssertEqual(ShowInventorySort.marketDescending.sorted(source).map(\.id), [high, low, zero, missing].map(\.id))
        XCTAssertEqual(source, [missing, high, zero, low])
    }

    func testNamesAndSetNumbersUseNaturalOrder() {
        let first = item(1, name: "Card 2", number: "10")
        let second = item(2, name: "Card 10", number: "2")
        let otherSet = item(3, name: "Card 1", set: "Set B")
        let source = [second, otherSet, first]
        XCTAssertEqual(ShowInventorySort.nameAscending.sorted(source).map(\.id), [otherSet, first, second].map(\.id))
        XCTAssertEqual(ShowInventorySort.nameDescending.sorted(source).map(\.id), [second, first, otherSet].map(\.id))
        XCTAssertEqual(ShowInventorySort.setAndNumber.sorted(source).map(\.id), [second, first, otherSet].map(\.id))
    }

    func testQuantityAndAcquisitionDateOrders() {
        let first = item(1, quantity: 2, date: 10)
        let second = item(2, quantity: 1, date: 30)
        let third = item(3, quantity: 4, date: 20)
        let source = [first, second, third]
        XCTAssertEqual(ShowInventorySort.quantityDescending.sorted(source).map(\.id), [third, first, second].map(\.id))
        XCTAssertEqual(ShowInventorySort.newestFirst.sorted(source).map(\.id), [second, third, first].map(\.id))
        XCTAssertEqual(ShowInventorySort.oldestFirst.sorted(source).map(\.id), [first, third, second].map(\.id))
    }

    func testEqualCardsRemainSeparateWithDeterministicIdentityTiesWithoutChangingSource() {
        let first = item(1), second = item(2)
        let source = [second, first]
        for sort in ShowInventorySort.allCases {
            let result = sort.sorted(source)
            XCTAssertEqual(result.map(\.id), [first.id, second.id])
            XCTAssertEqual(result.map(\.quantity), [1, 1])
        }
        XCTAssertEqual(source, [second, first])
    }

    func testConfirmedSKUGroupsSumScopedCopiesAndPreserveDistinctLotsAndCosts() throws {
        var older = item(1, name: "Earlier catalog title", price: 5, quantity: 2, date: 10, game: "Pokemon")
        older.card.identity.skuID = "00142"
        older.remainingCostCents = 120
        var newer = item(2, price: 9, quantity: 1, date: 30)
        newer.card.identity.productID = "42"
        newer.card.identity.skuID = "142"
        newer.remainingCostCents = 275
        var other = item(3, quantity: 2, date: 20)
        other.card.identity.skuID = "143"
        let stock = [newer, other, older]
        let groups = ShowInventorySort.quantityDescending.groups(stock)
        XCTAssertEqual(groups.map(\.quantity), [3, 2])
        let group = try XCTUnwrap(groups.first)
        XCTAssertEqual(group.sku, "142")
        XCTAssertEqual(group.lots, [older, newer])
        XCTAssertEqual(group.representative, newer)
        XCTAssertEqual(ShowInventorySort.oldestFirst.groups(stock).first?.id, group.id)
        XCTAssertEqual(ShowInventorySort.newestFirst.groups(stock).first?.id, group.id)
        XCTAssertEqual(ShowInventorySort.nameAscending.groups(stock, search: "earlier").first?.quantity, 3)
        XCTAssertEqual(ShowInventorySort.nameAscending.groups(stock, search: "SKU 142").map(\.id), [group.id])
        XCTAssertEqual(ShowInventorySort.nameAscending.groups([newer]).first?.quantity, 1)

        older.setBinderQuantity(1)
        let splitStock = [older, newer]
        let top = ShowInventorySort.nameAscending.groups(splitStock.compactMap { $0.projected(in: .topLoaders) })
        let binder = ShowInventorySort.nameAscending.groups(splitStock.compactMap { $0.projected(in: .binder) })
        XCTAssertEqual(top.map(\.quantity), [2])
        XCTAssertEqual(binder.map(\.quantity), [1])
        XCTAssertEqual(binder.first?.lots.map(\.id), [older.id])
    }

    func testGroupingKeepsMissingUntrustedAndConflictingVariantsDistinct() {
        var base = item(1)
        base.card.identity.skuID = "300"
        var copies = [base]
        for index in 2...11 {
            var row = item(index)
            row.card.identity.skuID = "300"
            switch index {
            case 2: row.card.identity.condition = "Lightly Played"
            case 3: row.card.identity.language = "Japanese"
            case 4: row.card.identity.productID = "p:99"
            case 5: row.card.identity.printing = "Foil"
            case 6: row.card.identity.game = "Magic"
            case 7, 8: row.card.identity.skuID = nil
            case 9, 10: row.card.identity.productID = "t:42"
            default: row.card.requiresPrintingSelection = true
            }
            copies.append(row)
        }
        let groups = ShowInventorySort.nameAscending.groups(copies)
        XCTAssertEqual(groups.count, copies.count)
        XCTAssertTrue(groups.allSatisfy { $0.quantity == 1 && $0.lots.count == 1 })
        XCTAssertEqual(Set(groups.map(\.id)).count, copies.count)
        XCTAssertTrue(groups.filter { $0.sku == "300" }.allSatisfy(\.hasConflictingSKU))
    }

    func testAuditedRecountSKUJoinsConfirmedGroupAndUnresolvedSiblingStaysIndependent() throws {
        let unresolved = item(1)
        var counted = item(2, quantity: 2)
        counted.recountedSKU = "300"
        var catalog = item(3)
        catalog.card.identity.skuID = "300"
        let groups = ShowInventorySort.nameAscending.groups([unresolved, counted, catalog])
        XCTAssertEqual(groups.count, 2)
        let confirmed = try XCTUnwrap(groups.first { $0.sku == "300" })
        XCTAssertEqual(confirmed.quantity, 3)
        XCTAssertTrue(confirmed.lots.contains(counted))
        XCTAssertNil(counted.card.identity.skuID)
        XCTAssertEqual(groups.first { $0.sku == nil }?.lots, [unresolved])
    }

    func testSelectionRowsSplitTheSameLotIntoExactLocationCountsInDisplayOrder() {
        let shelf = ShowInventoryLocation.website(72)
        var split = item(1, quantity: 6)
        split.setAllocation([.topLoaders: 2, .binder: 1, shelf: 3])
        let other = item(2, quantity: 2)
        let stock = [split, other]
        let rows = ShowInventorySelection.rows(for: stock, locationOrder: [shelf: 0, .topLoaders: 1])
        XCTAssertEqual(rows.map(\.id), [
            .init(lotID: split.id, location: shelf), .init(lotID: split.id, location: .topLoaders),
            .init(lotID: other.id, location: .topLoaders)
        ])
        XCTAssertEqual(rows.map(\.item.quantity), [3, 2, 2])
        XCTAssertEqual(rows.map { $0.item.allocatedLocations }, [Set([shelf]), [.topLoaders], [.topLoaders]])
        XCTAssertEqual(split.quantity(in: .binder), 1)
    }

    @MainActor func testSelectionValidationEnforcesSourceLocationAndLiveStockCaps() throws {
        let shelf = ShowInventoryLocation.website(72)
        let store = ShowBudgetStore(read: { _ in nil }, write: { _, _ in })
        let source = UUID()
        try store.addOwnedInventory(listID: source, listName: "Stock A", rows: [.init(card: item(1).card, quantity: 4)])
        let lot = try XCTUnwrap(store.inventory.first?.id)
        try store.moveInventory(itemID: lot, quantity: 2, from: .topLoaders, to: .binder)
        let topKey = ShowInventorySelectionKey(lotID: lot, location: .topLoaders)
        let binderKey = ShowInventorySelectionKey(lotID: lot, location: .binder)
        let shelfKey = ShowInventorySelectionKey(lotID: lot, location: shelf)
        let allowed: Set<ShowInventoryLocation> = [.topLoaders, .binder, shelf]
        let selected = [topKey: 2, binderKey: 2]
        XCTAssertTrue(ShowInventorySelection.isAvailable(selected, in: store, source: .list(source), locations: allowed))
        XCTAssertFalse(ShowInventorySelection.isAvailable(selected, in: store, source: .list(UUID()), locations: allowed))
        XCTAssertFalse(ShowInventorySelection.isAvailable(selected, in: store, locations: [.topLoaders]))
        XCTAssertFalse(ShowInventorySelection.isAvailable([topKey: 0], in: store, locations: allowed))
        XCTAssertEqual(ShowInventorySelection.availableQuantities(for: [topKey, binderKey, shelfKey], in: store),
                       [topKey: 2, binderKey: 2, shelfKey: 0])

        try store.moveInventory(itemID: lot, quantity: 1, from: .binder, to: shelf)
        XCTAssertFalse(ShowInventorySelection.isAvailable(selected, in: store, source: .list(source), locations: allowed))
        XCTAssertTrue(ShowInventorySelection.isAvailable([topKey: 2, binderKey: 1, shelfKey: 1],
            in: store, source: .list(source), locations: allowed))
    }

    func testUnsupportedSavedPreferenceFallsBackToTheExistingNameOrder() {
        XCTAssertEqual(ShowInventorySort(preference: "unknown-future-option"), .nameAscending)
        XCTAssertEqual(ShowInventorySort(preference: ShowInventorySort.marketDescending.rawValue), .marketDescending)
    }

    func testGameFilterCanonicalizesRegistryAliasesWithoutCombiningJapaneseOrCustomGames() {
        let pokemon = item(1, game: "Pokemon TCG"), japanese = item(2, game: "Pokémon Japan")
        let yugioh = item(3, game: "YuGiOh"), magic = item(4, game: "MTG")
        XCTAssertEqual(InventoryGameFilter.canonicalGame("  Poke\u{301}mon  "), "Pokémon")
        XCTAssertEqual(InventoryGameFilter.canonicalGame("yu-gi-oh"), "Yu-Gi-Oh!")
        XCTAssertEqual(InventoryGameFilter.canonicalGame("Magic"), "Magic: The Gathering")
        XCTAssertEqual(InventoryGameFilter.canonicalGame("  Local TCG  "), "Local TCG")
        XCTAssertEqual(InventoryGameFilter.canonicalGame(" \n "), "Unknown Game")
        XCTAssertTrue(InventoryGameFilter.matches(pokemon, game: "POKEMON"))
        XCTAssertFalse(InventoryGameFilter.matches(japanese, game: "Pokémon"))
        XCTAssertTrue(InventoryGameFilter.matches(japanese, game: "Pokemon Japan"))
        XCTAssertTrue(InventoryGameFilter.matches(yugioh, game: "Yu-Gi-Oh!"))
        XCTAssertTrue(InventoryGameFilter.matches(magic, game: "Magic: The Gathering"))
        XCTAssertTrue(InventoryGameFilter.matches(item(5, game: "local tcg"), game: "Local TCG"))
        XCTAssertTrue(InventoryGameFilter.matches(item(6, game: ""), game: "Unknown Game"))
        XCTAssertEqual(InventoryGameFilter.title(for: ""), "All Games")
    }

    func testGameFilteringPreservesOrderZeroStockAndEveryInventorySnapshotUntilTheCallerSelectsAvailableStock() {
        var imported = item(1, price: nil, quantity: 3, game: "Pokemon")
        imported.sourceInventoryID = 47; imported.sourceLocationID = 8; imported.remainingCostCents = 777
        var local = item(2, quantity: 2, game: "Pokémon")
        local.acquiredByTransactionID = UUID()
        let soldOut = item(3, quantity: 0, game: "Pokemon TCG")
        let other = item(4, quantity: 9, game: "Yu-Gi-Oh!")
        let source = [other, soldOut, imported, local], original = source
        let filtered = InventoryGameFilter.filtered(source, game: "Pokémon")
        XCTAssertEqual(filtered, [soldOut, imported, local])
        XCTAssertEqual(filtered.filter { $0.quantity > 0 }, [imported, local])
        XCTAssertEqual(InventoryGameFilter.filtered(source, game: " \t"), original)
        XCTAssertEqual(source, original)
        XCTAssertEqual(filtered[1].originTitle, "TCGTracking")
        XCTAssertEqual(filtered[2].originTitle, "Acquired locally")
    }

    func testGameOptionsUseOnlyPositiveStockDeduplicateAliasesAndKeepAnAbsentSelection() {
        let source = [item(1, game: "Pokemon"), item(2, game: "Pokémon"),
                      item(3, game: "YuGiOh"), item(4, game: "Pokémon Japan"),
                      item(5, quantity: 0, game: "Magic"), item(6, game: ""), item(7, game: "Local TCG")]
        let games = InventoryGameFilter.games(in: source)
        XCTAssertEqual(Set(games), Set(["Pokémon", "Yu-Gi-Oh!", "Pokemon Japan", "Unknown Game", "Local TCG"]))
        XCTAssertEqual(games.count, 5)
        XCTAssertFalse(games.contains(""), "All Games is the explicit empty selection rather than a stock category")
        XCTAssertEqual(games, games.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        XCTAssertEqual(InventoryGameFilter.games(in: source, including: ""), games)
        let retained = InventoryGameFilter.games(in: source, including: "Lorcana")
        XCTAssertEqual(Set(retained), Set(games + ["Disney Lorcana"]))
        let customSelection = InventoryGameFilter.games(in: source, including: "local tcg")
        XCTAssertTrue(customSelection.contains("local tcg"))
        XCTAssertFalse(customSelection.contains("Local TCG"), "A custom picker option must retain the exact saved selection spelling")
        XCTAssertEqual(customSelection.count, games.count)
        XCTAssertEqual(InventoryGameFilter.games(in: [], including: "MTG"), ["Magic: The Gathering"])
        XCTAssertTrue(InventoryGameFilter.games(in: [], including: "").isEmpty)
    }

    @MainActor func testGamePreferencePersistsOnlyItsSelectionAndPreservesPaperPriceOrderAndInventorySettings() throws {
        let suite = "InventoryGamePreferencesTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "isolated.inventoryGameFilter"
        defaults.set("large50x14", forKey: "niimbotLabelSize")
        defaults.set("left", forKey: "niimbotLabelPricePosition")
        defaults.set("priceDescending", forKey: "labelPrintOrder")
        defaults.set(Data([1, 2, 3]), forKey: "inventory.fixture")
        let preferences = InventoryGamePreferences(defaults: defaults, key: key)
        XCTAssertEqual(preferences.selectedGame, "")
        XCTAssertNil(defaults.object(forKey: key))
        preferences.selectedGame = "  Pokemon TCG  "
        XCTAssertEqual(preferences.selectedGame, "Pokémon")
        XCTAssertEqual(InventoryGamePreferences(defaults: defaults, key: key).selectedGame, "Pokémon")
        preferences.selectedGame = "  Local TCG  "
        XCTAssertEqual(InventoryGamePreferences(defaults: defaults, key: key).selectedGame, "Local TCG")
        preferences.selectedGame = ""
        XCTAssertEqual(InventoryGamePreferences(defaults: defaults, key: key).selectedGame, "")
        XCTAssertEqual(defaults.string(forKey: "niimbotLabelSize"), "large50x14")
        XCTAssertEqual(defaults.string(forKey: "niimbotLabelPricePosition"), "left")
        XCTAssertEqual(defaults.string(forKey: "labelPrintOrder"), "priceDescending")
        XCTAssertEqual(defaults.data(forKey: "inventory.fixture"), Data([1, 2, 3]))
        XCTAssertNil(defaults.object(forKey: "inventoryGameFilter"), "Injected test preferences never write the app's normal selection")
    }
}
