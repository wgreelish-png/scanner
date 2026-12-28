import XCTest
@testable import CardShowScanner

@MainActor final class InventoryCheckTests: XCTestCase {
    private func draftURL() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("check.json")
    }

    private func item(_ name: String, _ product: Int, quantity: Int = 1, price: Decimal? = 10,
                      game: String = "Pokémon", number: String = "1") -> ShowIncomingCard {
        let card = CardCandidate(identity: .init(game: game, productID: "p:\(product)",
            skuID: String(1000 + product), printing: "Holofoil"), name: name, set: "Base Set", number: number,
            marketPrice: price, confidence: 100, printings: ["Holofoil"])
        return .init(card: card, quantity: quantity)
    }

    private func stock(_ rows: [ShowIncomingCard]) throws -> ShowBudgetStore {
        let store = ShowBudgetStore(url: draftURL(), read: { _ in nil }, write: { _, _ in })
        try store.addOwnedInventory(listID: UUID(), listName: "Show stock", rows: rows)
        return store
    }

    private func check(_ store: ShowBudgetStore, url: URL? = nil,
                       locations: [ShowInventoryLocation] = [.topLoaders, .binder]) -> InventoryCheckModel {
        InventoryCheckModel(store: store, url: url ?? draftURL(), locations: { locations })
    }

    func testExactCountsSkipsRevisitAndUndoOnlyEditTheDraft() throws {
        let store = try stock([item("A", 1, quantity: 3), item("B", 2)])
        let original = store.book
        let model = check(store)
        XCTAssertTrue(model.start(location: nil, order: .name))
        let first = try XCTUnwrap(model.current)
        XCTAssertEqual(first.card.name, "A")
        XCTAssertEqual(model.totals.unreviewed, 4)
        model.setCount(-1, for: first.id)
        model.setCount(4, for: first.id)
        XCTAssertFalse(model.canUndo)
        model.setCount(2, for: first.id)
        model.decide(.sold)
        let second = try XCTUnwrap(model.current)
        XCTAssertEqual(second.card.name, "B")
        model.setCount(nil, for: second.id)
        XCTAssertNil(model.current)
        XCTAssertEqual(model.totals.kept, 2)
        XCTAssertEqual(model.totals.skipped, 1)
        XCTAssertEqual(model.totals.missing, 1)
        XCTAssertEqual(model.totals.sold, 1)
        XCTAssertEqual(model.savedReviewed, 1)
        model.revisitSkipped()
        XCTAssertEqual(model.current?.id, second.id)
        model.undo()
        XCTAssertEqual(model.totals.skipped, 1)
        model.undo()
        XCTAssertEqual(model.current?.id, second.id)
        model.setCount(3, for: first.id)
        XCTAssertEqual(model.totals.sold, 0)
        model.undo()
        XCTAssertEqual(model.totals.sold, 1)
        XCTAssertEqual(store.book, original)
        model.setCount(3, for: first.id)
        model.setCount(1, for: second.id)
        XCTAssertTrue(model.apply(showID: nil, saleCents: nil))
        XCTAssertNil(model.savedDate)
        XCTAssertEqual(store.book, original)
    }

    func testExactSKUCopiesGroupByLocationWithoutMergingConditionPrintingOrLanguage() throws {
        var played = item("Same", 1), foil = item("Same", 1), japanese = item("Same", 1)
        played.card.identity.condition = "Lightly Played"
        foil.card.identity.printing = "Reverse Holofoil"
        japanese.card.identity.language = "Japanese"
        let store = try stock([item("Same", 1, quantity: 3), item("Same", 1, quantity: 2), played, foil, japanese])
        let first = try XCTUnwrap(store.inventory.first)
        try store.moveInventory(itemID: first.id, quantity: 1, from: .topLoaders, to: .binder)
        try store.moveInventory(itemID: first.id, quantity: 1, from: .topLoaders, to: .website(91))
        let model = InventoryCheckModel(store: store, url: draftURL(), locations: { [.binder, .topLoaders] },
            printedTags: { location, _ in [first.id: location == .binder ? "$10" : "$12"] })
        XCTAssertTrue(model.start(location: nil, order: .name))
        XCTAssertEqual(model.totals.expected, 7)
        XCTAssertEqual(model.rows.count, 5)
        let binder = try XCTUnwrap(model.rows.first)
        XCTAssertEqual(binder.location, .binder)
        XCTAssertEqual(binder.expected, 1)
        XCTAssertEqual(binder.lastPrinted, "$10")
        let combined = try XCTUnwrap(model.rows.first(where: \.hasMultipleLots))
        XCTAssertEqual(combined.location, .topLoaders)
        XCTAssertEqual(combined.expected, 3)
        XCTAssertEqual(combined.lastPrinted, "$12")
        XCTAssertEqual(combined.card.identity, first.card.identity)
        for variant in [played, foil, japanese] {
            XCTAssertTrue(model.rows.contains { $0.card.identity == variant.card.identity && $0.expected == 1 })
        }
        let single = check(store)
        XCTAssertTrue(single.start(location: .binder, order: .name))
        XCTAssertEqual(single.rows.map(\.expected), [1])
        XCTAssertFalse(check(store).start(location: .website(91), order: .name))
    }

    func testEveryOrderResumesWithoutRearrangingInventory() throws {
        let store = try stock([item("Beta", 1, price: 1, number: "10"),
                               item("Gamma", 2, price: nil, game: "Magic", number: "1"),
                               item("Alpha", 3, price: 3, number: "2")])
        let orders: [(InventoryCheckOrder, [String])] = [
            (.scan, ["Beta", "Gamma", "Alpha"]), (.name, ["Alpha", "Beta", "Gamma"]),
            (.low, ["Beta", "Alpha", "Gamma"]), (.high, ["Alpha", "Beta", "Gamma"]),
            (.set, ["Gamma", "Alpha", "Beta"]), (.game, ["Gamma", "Alpha", "Beta"])
        ]
        for (order, expected) in orders {
            let url = draftURL(), model = check(store, url: url)
            XCTAssertTrue(model.start(location: .topLoaders, order: order))
            XCTAssertEqual(model.rows.map(\.card.name), expected, order.rawValue)
            let reopened = check(store, url: url)
            XCTAssertTrue(reopened.resume())
            XCTAssertEqual(reopened.rows.map(\.card.name), expected, order.rawValue)
            XCTAssertEqual(reopened.savedDate, model.savedDate)
        }
        XCTAssertEqual(store.inventory.map(\.card.name), ["Beta", "Gamma", "Alpha"])
    }

    func testAlreadyRecordedSalesAreExcludedAndSaleUndoRequiresOnlyAffectedCardsToBeRechecked() throws {
        let store = try stock([item("A", 1, quantity: 4), item("B", 2)])
        let show = try store.create(name: "Weekend", startingCents: 0)
        let lot = try XCTUnwrap(store.inventory.first)
        func sell() throws -> ShowTransactionReceipt {
            try store.recordTransaction(.init(kind: .sale, outgoing: [.init(inventoryID: lot.id, quantity: 1)],
                                              saleReceivedCents: 500), showID: show)
        }
        _ = try sell()
        let url = draftURL(), model = check(store, url: url)
        XCTAssertTrue(model.start(location: nil, order: .name))
        XCTAssertEqual(model.rows.map(\.expected), [3, 1])
        for row in model.rows { model.setCount(1, for: row.id) }
        model.decide(.sold)
        let later = try sell()
        try store.undoTransaction(later.id)
        let before = store.book
        XCTAssertFalse(model.apply(showID: show, saleCents: 800))
        XCTAssertEqual(store.book, before)
        let reopened = check(store, url: url)
        XCTAssertTrue(reopened.resume())
        XCTAssertNotNil(reopened.notice)
        XCTAssertEqual(reopened.current?.card.name, "A")
        XCTAssertEqual(reopened.current?.expected, 3)
        XCTAssertEqual(reopened.totals.missing, 0)
        XCTAssertEqual(reopened.totals.kept, 1)
        XCTAssertEqual(reopened.totals.sold, 0)
    }

    func testPartialConfirmationSurvivesCrashBeforeDraftCleanupAndKeepsOnlyOutstandingRows() throws {
        let store = try stock([item("A", 1), item("B", 2), item("C", 3), item("D", 4), item("E", 5)])
        let show = try store.create(name: "Weekend", startingCents: 0)
        let url = draftURL(), model = check(store, url: url)
        XCTAssertTrue(model.start(location: nil, order: .name))
        for row in model.rows {
            switch row.card.name {
            case "A": model.setCount(0, for: row.id); model.decide(.sold, for: row.id)
            case "B": model.setCount(0, for: row.id)
            case "C": model.setCount(nil, for: row.id)
            case "D": model.setCount(1, for: row.id)
            default: break
            }
        }
        let pending = try Data(contentsOf: url)
        XCTAssertTrue(model.apply(showID: show, saleCents: 500))
        XCTAssertEqual(model.savedEntries, 3)
        XCTAssertEqual(store.transactions.count, 1)
        try pending.write(to: url, options: .atomic)
        let resumed = check(store, url: url)
        XCTAssertTrue(resumed.resume())
        XCTAssertEqual(resumed.rows.map(\.card.name), ["B", "C", "E"])
        XCTAssertEqual(resumed.totals.outstanding, 3)
        XCTAssertEqual(resumed.totals.missing, 1)
        XCTAssertEqual(resumed.totals.skipped, 1)
        XCTAssertEqual(resumed.current?.card.name, "E")
        XCTAssertFalse(resumed.apply(showID: nil, saleCents: nil))
        resumed.decide(.remove)
        XCTAssertEqual(resumed.totals.removed, 1)
        XCTAssertTrue(resumed.apply(showID: nil, saleCents: nil))
        XCTAssertEqual(resumed.savedEntries, 2)
        XCTAssertEqual(store.transactions.count, 1)
        XCTAssertEqual(store.inventory(in: .topLoaders).map(\.card.name), ["C", "D", "E"])
    }

    func testExcludedMoveDestinationIsHeldForReviewOnResume() throws {
        let store = try stock([item("A", 1)])
        let url = draftURL(), model = check(store, url: url)
        XCTAssertTrue(model.start(location: .topLoaders, order: .name))
        let row = try XCTUnwrap(model.current)
        model.setCount(0, for: row.id)
        model.decide(.move(.binder))
        XCTAssertEqual(model.totals.moved, 1)
        let resumed = check(store, url: url, locations: [.topLoaders])
        XCTAssertTrue(resumed.resume())
        XCTAssertEqual(resumed.rows.first?.action, .review)
        XCTAssertEqual(resumed.totals.outstanding, 1)
        XCTAssertFalse(resumed.apply(showID: nil, saleCents: nil))
        XCTAssertEqual(store.inventory(in: .topLoaders).first?.quantity, 1)
    }

    func testCSVQuotesAndNeutralizesFormulaFieldsAndOmitsUnconfirmedShortages() throws {
        var risky = item("=Card, \"rare\"", 7, quantity: 3)
        risky.card.set = "  ＋Formula"
        let store = try stock([risky, item("Skipped", 8), item("Unreviewed", 9), item("Kept", 10)])
        let model = check(store)
        XCTAssertTrue(model.start(location: nil, order: .scan))
        for row in model.rows {
            switch row.card.name {
            case risky.card.name: model.setCount(2, for: row.id)
            case "Skipped": model.setCount(nil, for: row.id)
            case "Kept": model.setCount(1, for: row.id)
            default: break
            }
        }
        let csv = model.missingCSV
        XCTAssertEqual(csv.components(separatedBy: "\r\n").count, 3)
        XCTAssertTrue(csv.contains("\"'=Card, \"\"rare\"\"\",\"'  ＋Formula\""))
        XCTAssertTrue(csv.contains("\"1007\",\"3\",\"2\",\"1\""))
        XCTAssertFalse(csv.contains("Skipped"))
        XCTAssertFalse(csv.contains("Unreviewed"))
        XCTAssertFalse(csv.contains("Kept"))
    }

    func testCorruptDraftCannotBeOverwrittenAndFailedEditsPreservePriorAnswers() throws {
        let store = try stock([item("A", 1)])
        let url = draftURL(), files = FileManager.default
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let corrupt = Data("broken".utf8)
        try corrupt.write(to: url)
        let model = check(store, url: url)
        XCTAssertTrue(model.loadFailed)
        XCTAssertFalse(model.resume())
        XCTAssertFalse(model.start(location: nil, order: .name))
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
        XCTAssertTrue(model.discard())
        XCTAssertTrue(model.start(location: nil, order: .name))
        let row = try XCTUnwrap(model.current)
        let backup = url.appendingPathExtension("backup")
        try files.moveItem(at: url, to: backup)
        try files.createDirectory(at: url, withIntermediateDirectories: false)
        model.setCount(0, for: row.id)
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.current?.id, row.id)
        XCTAssertFalse(model.canUndo)
        try files.removeItem(at: url)
        try files.moveItem(at: backup, to: url)
        model.setCount(0, for: row.id)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.totals.missing, 1)
        XCTAssertEqual(store.inventory.first?.quantity, 1)
    }
}
