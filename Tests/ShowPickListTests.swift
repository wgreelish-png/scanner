import XCTest
@testable import CardShowScanner

final class ShowPickListTests: XCTestCase {
    private func row(_ id: Int, game: String = "Pokémon", set: String = "Shared Set", price: String? = "2.50",
                     quantity: Int = 1, printing: String = "Normal", condition: String = "Near Mint") -> CardShowInventoryRow {
        let identity = CardIdentity(game: game, productID: "p:123", skuID: "456", printing: printing, condition: condition)
        return .init(inventoryID: id, card: .init(identity: identity, name: "Example Card", set: set, number: "6",
            marketPrice: price.flatMap { Decimal(string: $0, locale: Locale(identifier: "en_US_POSIX")) },
            confidence: 0, printings: [printing]), quantity: quantity)
    }

    private func snapshot(_ id: Int, name: String = "Card Show", rows: [CardShowInventoryRow], date: TimeInterval = 100)
        -> CardShowInventorySnapshot {
        .init(location: .init(id: id, name: name), rows: rows, fetchedAt: Date(timeIntervalSince1970: date))
    }

    func testMarketBoundsAreInclusiveAndUseExactPerCopyDecimalPrices() throws {
        let stock = ShowPickListCatalog(snapshots: [snapshot(12, rows: [
            row(1, price: "1.9999999"), row(2, price: "2.00", quantity: 25), row(3, price: "3.50"),
            row(4, price: "3.5000001"), row(5, price: nil), row(6, price: "0.00"), row(7, price: "2.05", quantity: 0)
        ])])
        let between = stock.rows(matching: try .init(minimumPrice: " 2 ", maximumPrice: "3.50"))
        XCTAssertEqual(between.map(\.inventoryID), [2, 3])
        XCTAssertEqual(between.map(\.quantity), [25, 1])
        XCTAssertEqual(stock.rows(matching: try .init(minimumPrice: "3.50")).map(\.inventoryID), [3, 4])
        XCTAssertEqual(stock.rows(matching: try .init(maximumPrice: "0")).map(\.inventoryID), [6])
        XCTAssertEqual(stock.rows(matching: try .init(minimumPrice: "2.00", maximumPrice: "2.00")).map(\.inventoryID), [2])
        XCTAssertEqual(stock.rows(matching: try .init(game: "Pokemon")).map(\.inventoryID), [1, 2, 3, 4, 5, 6])
    }

    func testMalformedUserAmountsAndContradictoryFiltersFailWithoutBroadening() throws {
        for input in ["-0.01", "1.2x", "NaN", "2.005", "2,00", "5 USD", "1e3", "1000000000"] {
            XCTAssertThrowsError(try ShowPickListFilters(minimumPrice: input)) {
                XCTAssertEqual($0 as? ShowPickListFailure, .invalidMinimumPrice)
            }
        }
        XCTAssertThrowsError(try ShowPickListFilters(maximumPrice: "$10")) {
            XCTAssertEqual($0 as? ShowPickListFailure, .invalidMaximumPrice)
        }
        XCTAssertThrowsError(try ShowPickListFilters(minimumPrice: "12", maximumPrice: "11.99")) {
            XCTAssertEqual($0 as? ShowPickListFailure, .reversedPriceRange)
        }
        XCTAssertThrowsError(try ShowPickListFilters(game: "Pokemon", set: .init(game: "MTG", name: "Shared Set"))) {
            XCTAssertEqual($0 as? ShowPickListFailure, .conflictingGameAndSet)
        }
        XCTAssertNoThrow(try ShowPickListFilters(minimumPrice: " \n "))
    }

    func testSetChoicesUseGameIdentityAcrossLocationsAndExcludeUnavailableRows() throws {
        let first = snapshot(3, name: "A", rows: [row(1, game: "Pokemon TCG"), row(2, game: "MTG"),
            row(3, game: "Pokémon Japan"), row(4, game: "Pokémon", set: "Out of stock", quantity: 0)])
        let second = snapshot(5, name: "B", rows: [row(5, game: "Pokémon", set: "Other Set"), row(6, game: "Local Game")])
        let stock = ShowPickListCatalog(snapshots: [first, second])
        let shared = stock.sets().filter { $0.name == "Shared Set" }
        XCTAssertEqual(Set(shared.map(\.game)), ["Pokémon", "Magic: The Gathering", "Pokemon Japan", "Local Game"])
        XCTAssertEqual(Set(shared.map(\.id)).count, 4)
        XCTAssertEqual(Set(stock.sets().filter { $0.belongs(to: "pokemon") }.map(\.name)), ["Shared Set", "Other Set"])
        XCTAssertEqual(Set(stock.games()), ["Local Game", "Magic: The Gathering", "Pokémon", "Pokemon Japan"])
        XCTAssertEqual(stock.rows(matching: try .init(set: .init(game: "MTG", name: "Shared Set"))).map(\.inventoryID), [2])
        XCTAssertEqual(stock.rows(matching: try .init(game: "Pokémon", minimumPrice: "2.50")).map(\.inventoryID), [1, 5])
        XCTAssertTrue(stock.rows(matching: try .init(game: "Gundam")).isEmpty)
    }

    func testExactSetNamesDoNotMergeDistinctWebsiteSetLabels() throws {
        let catalog = ShowPickListCatalog(snapshots: [snapshot(2, rows: [row(1, set: "Cafe"), row(2, set: "Café")])])
        XCTAssertEqual(Set(catalog.sets().map(\.name)), ["Cafe", "Café"])
        XCTAssertEqual(catalog.rows(matching: try .init(set: .init(game: "Pokemon", name: "Café"))).map(\.inventoryID), [2])
    }

    func testAllActiveLocationsRetainTheirIdentityAcrossIdenticalNamesAndEmptySnapshots() throws {
        let snapshots = [snapshot(3, name: "Same Name", rows: [row(77)]),
            snapshot(5, name: "Same Name", rows: [row(77, printing: "Foil", condition: "Lightly Played")]),
            snapshot(8, name: "Empty", rows: [])]
        let catalog = ShowPickListCatalog(snapshots: snapshots)
        XCTAssertEqual(catalog.locations.map(\.id), [8, 3, 5])
        let rows = catalog.rows(matching: try .init())
        XCTAssertEqual(rows.map(\.id), [.init(locationID: 3, inventoryID: 77), .init(locationID: 5, inventoryID: 77)])
        XCTAssertEqual(rows.map(\.card.identity.printing), ["Normal", "Foil"])
        XCTAssertEqual(rows.map(\.card.identity.condition), ["Near Mint", "Lightly Played"])
        XCTAssertFalse(rows.contains { $0.location.id == 8 })

        let reloaded = ShowPickListCatalog(snapshots: snapshots + [
            snapshot(3, name: "Renamed", rows: [row(77, quantity: 2)], date: 200),
            snapshot(3, name: "Old", rows: [row(78)], date: 150)
        ])
        XCTAssertEqual(reloaded.locations.map(\.name), ["Empty", "Renamed", "Same Name"])
        let renamed = try XCTUnwrap(reloaded.rows(matching: try .init()).first { $0.location.id == 3 })
        XCTAssertEqual(renamed.id, rows[0].id)
        XCTAssertEqual(renamed.quantity, 2)
        XCTAssertEqual(rows[0].location.name, "Same Name")
    }

    func testCatalogIncludesOverSixHundredLocationsWithoutMergingRepeatedInventoryIDs() throws {
        let catalog = ShowPickListCatalog(snapshots: (1...601).map { snapshot($0, rows: [row(1, quantity: 2)]) })
        let rows = catalog.rows(matching: try .init())
        XCTAssertEqual(catalog.locations.count, 601)
        XCTAssertEqual(Set(rows.map(\.id)).count, 601)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.quantity }, 1_202)
    }

    func testCancellationDoesNotPublishPartialFilterResults() throws {
        let stock = ShowPickListCatalog(snapshots: [snapshot(1, rows: (1...601).map { row($0) })])
        var checks = 0
        let matches = stock.rows(matching: try .init(), isCancelled: {
            checks += 1
            return checks == 3
        })
        XCTAssertEqual(checks, 3)
        XCTAssertTrue(matches.isEmpty)
    }

    func testExactWebsiteConditionCombinesWithGameSetAndPriceWithoutLosingUnknownLabels() throws {
        let stock = ShowPickListCatalog(snapshots: [snapshot(1, rows: [
            row(1, condition: "Near Mint"), row(2, condition: "Lightly Played"),
            row(3, price: "2.00", condition: "Excellent (Vintage)"), row(4, price: "1.90", condition: "Excellent (Vintage)"),
            row(5, game: "MTG", condition: "Excellent (Vintage)"), row(6, set: "Other Set", condition: "Excellent (Vintage)"),
            row(7, quantity: 0, condition: "Damaged"), row(8, price: nil, condition: "Excellent (Vintage)"),
            row(9, condition: "Excellent")
        ])])
        XCTAssertEqual(Set(stock.conditions()), ["Excellent", "Excellent (Vintage)", "Lightly Played", "Near Mint"])
        let filter = try ShowPickListFilters(game: "Pokemon", set: .init(game: "Pokémon", name: "Shared Set"),
            condition: "Excellent (Vintage)", minimumPrice: "2.00")
        XCTAssertEqual(stock.rows(matching: filter).map(\.inventoryID), [3])
        XCTAssertEqual(stock.rows(matching: try .init(condition: "Excellent (Vintage)")).map(\.inventoryID), [3, 4, 5, 6, 8])
        XCTAssertEqual(stock.rows(matching: try .init(condition: "Excellent")).map(\.inventoryID), [9])
    }

    func testBothGlobalPriceOrdersCompareExactDecimalsAndPutUnpricedLast() throws {
        let stock = ShowPickListCatalog(snapshots: [
            snapshot(9, name: "B", rows: [row(1, price: "5.0000001"), row(2, price: nil), row(3, price: "5.00")]),
            snapshot(3, name: "A", rows: [row(5, price: "4.9999999"), row(6, price: nil), row(7, price: "5.00"), row(8, price: "0")])
        ])
        let filter = try ShowPickListFilters()
        XCTAssertEqual(stock.rows(matching: filter, sort: .priceAscending).map(\.inventoryID), [8, 5, 7, 3, 1, 6, 2])
        XCTAssertEqual(stock.rows(matching: filter, sort: .priceDescending).map(\.inventoryID), [1, 7, 3, 5, 8, 6, 2])
        XCTAssertEqual(stock.rows(matching: filter).map(\.inventoryID), [5, 6, 7, 8, 1, 2, 3])
    }

    func testSortCancellationKeepsPartialWorkOutOfTheResult() throws {
        let stock = ShowPickListCatalog(snapshots: [snapshot(1, rows: (1...601).map { row($0) })])
        var checks = 0
        let sorted = stock.rows(matching: try .init(), sort: .priceDescending, isCancelled: {
            checks += 1
            return checks >= 6
        })
        XCTAssertEqual(checks, 6)
        XCTAssertTrue(sorted.isEmpty)
    }

    func testSelectedRowsCanBeRecoveredAcrossFiltersWithExactPhysicalKeys() {
        let stock = ShowPickListCatalog(snapshots: [
            snapshot(1, name: "A", rows: [row(17, price: nil), row(18, quantity: 0)]),
            snapshot(2, name: "B", rows: [row(17, price: "9.00")]),
            snapshot(3, name: "C", rows: [row(17)])
        ])
        let rows = stock.rows(identifiedBy: [
            .init(locationID: 1, inventoryID: 17), .init(locationID: 2, inventoryID: 17),
            .init(locationID: 1, inventoryID: 18), .init(locationID: 99, inventoryID: 17)
        ])
        XCTAssertEqual(rows.map(\.location.id), [1, 2])
        XCTAssertEqual(rows.map(\.inventoryID), [17, 17])
        XCTAssertEqual(rows.map(\.card.marketPrice), [nil, 9])
    }

    func testSavedProgressRoundTripsExactCopiesWithoutChangingThePlannedSnapshot() throws {
        let catalog = ShowPickListCatalog(snapshots: [snapshot(3, rows: [row(42, price: "2.1234567", quantity: 5)]),
            snapshot(5, rows: [row(42, price: nil, quantity: 2, printing: "Foil", condition: "Heavily Played")])])
        let rows = catalog.rows(matching: try .init())
        var pick = try ShowPickList(name: "  Saturday Show  ", targets: [.init(stock: rows[0], plannedQuantity: 3), .init(stock: rows[1])])
        XCTAssertEqual(pick.name, "Saturday Show")
        XCTAssertEqual(pick.plannedQuantity, 5)
        try pick.setProgress(.init(pickedQuantity: 2), for: rows[0].id)
        XCTAssertEqual(pick.target(for: rows[0].id)?.pickedQuantity, 2)
        XCTAssertEqual(pick.targets.map(\.remainingQuantity), [1, 2])

        let stored = try JSONDecoder().decode(ShowPickList.self, from: JSONEncoder().encode(pick))
        XCTAssertEqual(stored, pick)
        XCTAssertEqual(stored.targets.map(\.stock), rows)
        XCTAssertEqual(stored.targets.map(\.plannedQuantity), [3, 2])
        XCTAssertEqual(stored.targets.map(\.pickedQuantity), [2, 0])
        try pick.restoreProgress([rows[0].id: .init(pickedQuantity: 3), rows[1].id: .init(pickedQuantity: 2)])
        XCTAssertEqual(pick.targets.map(\.remainingQuantity), [0, 0])
        try pick.restoreProgress([rows[1].id: .init(pickedQuantity: 1)])
        XCTAssertEqual(pick.targets.map(\.pickedQuantity), [0, 1])
        XCTAssertEqual(stored.targets.map(\.pickedQuantity), [2, 0])
        XCTAssertThrowsError(try pick.restoreProgress([rows[0].id: .init(pickedQuantity: 2), rows[1].id: .init(pickedQuantity: 3)]))
        XCTAssertThrowsError(try pick.restoreProgress([.init(locationID: 88, inventoryID: 42): .init(pickedQuantity: 1)]))
        XCTAssertThrowsError(try pick.setProgress(.init(pickedQuantity: -1), for: rows[0].id))
        XCTAssertEqual(pick.targets.map(\.pickedQuantity), [0, 1])
    }

    func testPickedCountUpdatesAcrossChunksUsingStableCompositeLookup() throws {
        let location = CardShowInventoryLocation(id: 17, name: "Shelf")
        let targets = (1...513).map { ShowPickListTarget(stock: .init(location: location, row: row($0, quantity: 3))) }
        let original = try ShowPickList(name: "Street Show", targets: targets)
        var picked = original
        for id in [256, 257, 513] {
            try picked.setProgress(.init(pickedQuantity: 1), for: .init(locationID: 17, inventoryID: id))
        }
        XCTAssertEqual(picked.targets.map(\.pickedQuantity).filter { $0 > 0 }.count, 3)
        XCTAssertEqual(picked.targets[255].pickedQuantity, 1)
        XCTAssertEqual(picked.targets[256].pickedQuantity, 1)
        XCTAssertEqual(picked.targets[512].pickedQuantity, 1)
        XCTAssertEqual(picked.targets.offset(for: .init(locationID: 17, inventoryID: 257)), 256)
        XCTAssertNil(picked.target(for: .init(locationID: 4, inventoryID: 257)))
        XCTAssertEqual(Array(original.targets), targets)
    }

    func testSavedListRejectsMissingTargetsOverplanningAndDuplicatePhysicalRows() throws {
        let stock = ShowPickListStockRow(location: .init(id: 2, name: "A"), row: row(1, quantity: 3))
        let target = ShowPickListTarget(stock: stock)
        XCTAssertThrowsError(try ShowPickList(name: "Empty", targets: [])) {
            XCTAssertEqual($0 as? ShowPickListFailure, .emptyList)
        }
        XCTAssertThrowsError(try ShowPickList(name: "Duplicate", targets: [target, target])) {
            XCTAssertEqual($0 as? ShowPickListFailure, .duplicateTarget)
        }
        XCTAssertThrowsError(try ShowPickList(name: "Unavailable copies", targets: [.init(stock: stock, plannedQuantity: 4)])) {
            XCTAssertEqual($0 as? ShowPickListFailure, .invalidTarget)
        }
        XCTAssertThrowsError(try ShowPickList(name: "Bad progress", targets: [.init(stock: stock, pickedQuantity: 4)])) {
            XCTAssertEqual($0 as? ShowPickListFailure, .invalidPickedQuantity)
        }
        XCTAssertThrowsError(try ShowPickList(name: "  ", targets: [target])) {
            XCTAssertEqual($0 as? ShowPickListFailure, .invalidName)
        }
    }

    func testSkippedAndMissingApplyOnlyToUnpickedCopiesAndSurviveReopening() throws {
        let location = CardShowInventoryLocation(id: 21, name: "Binder")
        let targets = [ShowPickListTarget(stock: .init(location: location, row: row(1, quantity: 5))),
            ShowPickListTarget(stock: .init(location: location, row: row(2, quantity: 3)))]
        var list = try ShowPickList(name: "Show Pull", targets: targets)
        try list.setProgress(.init(pickedQuantity: 2), for: targets[0].id)
        try list.setProgress(.init(pickedQuantity: 2, disposition: .missing), for: targets[0].id)
        try list.setProgress(.init(disposition: .skipped), for: targets[1].id)
        XCTAssertEqual(list.pickedQuantity, 2)
        XCTAssertEqual(list.missingQuantity, 3)
        XCTAssertEqual(list.skippedQuantity, 3)
        XCTAssertEqual(list.pendingQuantity, 0)
        XCTAssertEqual(list.targets.map(\.remainingQuantity), [3, 3])
        XCTAssertEqual(list.targets.map(\.pendingQuantity), [0, 0])
        XCTAssertEqual(list.targets.map(\.missingQuantity), [3, 0])
        XCTAssertEqual(list.targets.map(\.skippedQuantity), [0, 3])

        let reopened = try JSONDecoder().decode(ShowPickList.self, from: JSONEncoder().encode(list))
        XCTAssertEqual(reopened, list)
        try list.setProgress(.init(pickedQuantity: 2), for: targets[0].id)
        XCTAssertEqual(list.pendingQuantity, 3)
        XCTAssertEqual(list.missingQuantity, 0)
        XCTAssertEqual(reopened.missingQuantity, 3)
        XCTAssertThrowsError(try list.setProgress(.init(pickedQuantity: 5, disposition: .missing), for: targets[0].id)) {
            XCTAssertEqual($0 as? ShowPickListFailure, .invalidDisposition)
        }
        XCTAssertEqual(list.target(for: targets[0].id)?.progress, .init(pickedQuantity: 2))

        XCTAssertThrowsError(try list.restoreProgress([targets[0].id: .init(disposition: .missing),
            targets[1].id: .init(pickedQuantity: 10)]))
        XCTAssertEqual(list.pickedQuantity, 2)
        XCTAssertEqual(list.skippedQuantity, 3)
        try list.restoreProgress([targets[0].id: .init(pickedQuantity: 1, disposition: .skipped)])
        XCTAssertEqual(list.pickedQuantity, 1)
        XCTAssertEqual(list.skippedQuantity, 4)
        XCTAssertEqual(list.pendingQuantity, 3)
    }

    func testListWithoutDispositionOrDestinationDecodesAsOriginalPendingCopies() throws {
        struct LegacyTarget: Encodable {
            let stock: ShowPickListStockRow
            let plannedQuantity: Int
            let pickedQuantity: Int
        }
        struct LegacyList: Encodable {
            let id: UUID
            let createdAt: Date
            let name: String
            let targets: [LegacyTarget]
        }
        let location = CardShowInventoryLocation(id: 42, name: "Old Drawer")
        let target = LegacyTarget(stock: .init(location: location, row: row(1, quantity: 5)), plannedQuantity: 4, pickedQuantity: 1)
        let legacy = LegacyList(id: UUID(), createdAt: Date(timeIntervalSince1970: 42), name: "Legacy", targets: [target])
        let saved = try JSONDecoder().decode(ShowPickList.self, from: JSONEncoder().encode(legacy))
        XCTAssertEqual(saved.id, legacy.id)
        XCTAssertEqual(saved.createdAt, legacy.createdAt)
        XCTAssertNil(saved.destination)
        XCTAssertEqual(saved.targets.first?.disposition, .pending)
        XCTAssertEqual(saved.pickedQuantity, 1)
        XCTAssertEqual(saved.pendingQuantity, 3)
        XCTAssertEqual(saved.missingQuantity, 0)
        XCTAssertEqual(saved.skippedQuantity, 0)
    }

    func testUnstartedPlanCanBeReconfirmedAndProgressBlocksReplacement() throws {
        let source = CardShowInventoryLocation(id: 42, name: "Stock")
        let destination = CardShowInventoryLocation(id: 84, name: "Show · Binder")
        let target = ShowPickListTarget(stock: .init(location: source, row: row(1, quantity: 5)))
        var list = try ShowPickList(name: "Original", targets: [target])
        XCTAssertThrowsError(try list.setDestination(.init(id: 0, name: "Invalid"))) {
            XCTAssertEqual($0 as? ShowPickListFailure, .invalidDestination)
        }
        XCTAssertNil(list.destination)
        let updated = try list.replacingUnstartedPlan(name: "Updated", targets: [.init(stock: target.stock, plannedQuantity: 2)],
            destination: destination)
        XCTAssertEqual(updated.id, list.id)
        XCTAssertEqual(updated.createdAt, list.createdAt)
        XCTAssertEqual(updated.destination, destination)
        XCTAssertEqual(updated.name, "Updated")
        XCTAssertEqual(updated.plannedQuantity, 2)
        XCTAssertEqual(updated.targets.first?.id, target.id)
        let reopened = try JSONDecoder().decode(ShowPickList.self, from: JSONEncoder().encode(updated))
        XCTAssertEqual(reopened.destination, destination)

        try list.setProgress(.init(disposition: .skipped), for: target.id)
        XCTAssertThrowsError(try list.replacingUnstartedPlan(name: "Updated", targets: [target], destination: destination)) {
            XCTAssertEqual($0 as? ShowPickListFailure, .planStarted)
        }
        XCTAssertEqual(list.targets.first?.disposition, .skipped)
    }
}
