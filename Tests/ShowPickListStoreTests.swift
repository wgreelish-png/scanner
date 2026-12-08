import SQLite3
import XCTest
@testable import CardShowScanner

@MainActor final class ShowPickListStoreTests: XCTestCase {
    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ShowPickListTests-" + UUID().uuidString, isDirectory: true)
    }

    private func target(location: Int, name: String, quantity: Int) -> ShowPickListTarget {
        let card = CardCandidate(identity: .init(game: "Pokémon", productID: "p:42", skuID: "4200", printing: "Holofoil"),
            name: "Fixture", set: "Fixture set", number: "42", marketPrice: 8, confidence: 100, printings: ["Holofoil"])
        return .init(stock: .init(location: .init(id: location, name: name),
            row: .init(inventoryID: 7, card: card, quantity: 8)), plannedQuantity: quantity)
    }

    func testMultipleOfflinePullsKeepSeparateLocationsAndReversibleCompletion() async throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let budget = ShowBudgetStore(url: root.appendingPathComponent("show-budgets.json"))
        _ = try budget.create(name: "Saturday", startingCents: 3_500)
        let budgetURL = root.appendingPathComponent("show-budgets.json")
        let originalBudget = try Data(contentsOf: budgetURL)
        let pickDirectory = root.appendingPathComponent("PickLists")
        let store = ShowPickListStore(directory: pickDirectory)
        let shelf = target(location: 17, name: "Shelf", quantity: 2)
        let reserve = target(location: 18, name: "Reserve", quantity: 3)
        let first = try await store.create(name: "  First show  ", targets: [shelf, reserve])
        XCTAssertEqual(first.name, "First show")
        try store.setPickedQuantity(1, listID: first.id, rowID: shelf.id, expectedPickedQuantity: 0)
        let second = try await store.create(name: "Sunday", targets: [shelf])
        XCTAssertNil(store.list(id: first.id), "Only the active document needs to occupy memory")
        let offline = ShowPickListStore(directory: pickDirectory)
        XCTAssertNil(offline.list(id: first.id))
        XCTAssertEqual(offline.lists.map(\.id), [second.id, first.id])
        XCTAssertEqual(offline.lists.last?.pickedQuantity, 1)
        XCTAssertEqual(offline.lists.last?.plannedQuantity, 5)
        try await offline.open(listID: first.id)
        XCTAssertEqual(offline.list(id: first.id)?.targets.map(\.stock), [shelf.stock, reserve.stock])
        XCTAssertEqual(offline.list(id: first.id)?.target(for: reserve.id)?.pickedQuantity, 0)
        try offline.setPickedQuantity(2, listID: first.id, rowID: shelf.id, expectedPickedQuantity: 1)
        try offline.setPickedQuantity(3, listID: first.id, rowID: reserve.id, expectedPickedQuantity: 0)
        XCTAssertEqual(offline.lists.last?.isComplete, true)
        let reopened = ShowPickListStore(directory: pickDirectory)
        try await reopened.open(listID: first.id)
        XCTAssertEqual(reopened.list(id: first.id)?.target(for: reserve.id)?.remainingQuantity, 0)
        try reopened.setPickedQuantity(1, listID: first.id, rowID: reserve.id, expectedPickedQuantity: 3)
        XCTAssertEqual(reopened.lists.last?.pickedQuantity, 3)
        XCTAssertEqual(reopened.lists.last?.isComplete, false)
        XCTAssertEqual(reopened.lists.first?.pickedQuantity, 0)
        try reopened.delete(listID: second.id)
        try reopened.delete(listID: second.id)
        XCTAssertEqual(ShowPickListStore(directory: pickDirectory).lists.map(\.id), [first.id])
        XCTAssertEqual(try Data(contentsOf: budgetURL), originalBudget)
    }

    func testFailedSummaryWriteRollsBackPhysicalCountAndCanRetry() async throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ShowPickListStore(directory: root)
        let row = target(location: 9, name: "Box", quantity: 3)
        let saved = try await store.create(name: "Friday", targets: [row])
        try sql("CREATE TRIGGER fail_snapshot BEFORE INSERT ON snapshots BEGIN SELECT RAISE(ABORT, 'test'); END", in: root)
        do {
            _ = try await store.create(name: "Incomplete", targets: [row])
            XCTFail("A failed snapshot write must roll back its list summary")
        } catch { XCTAssertEqual(error as? ShowPickListStoreFailure, .saveFailed) }
        XCTAssertEqual(ShowPickListStore(directory: root).lists.map(\.id), [saved.id])
        try sql("DROP TRIGGER fail_snapshot", in: root)
        try sql("CREATE TRIGGER fail_summary BEFORE UPDATE ON lists BEGIN SELECT RAISE(ABORT, 'test'); END", in: root)
        XCTAssertThrowsError(try store.setPickedQuantity(2, listID: saved.id, rowID: row.id, expectedPickedQuantity: 0))
        XCTAssertNotNil(store.error)
        XCTAssertEqual(store.list(id: saved.id)?.target(for: row.id)?.pickedQuantity, 0)
        let reader = ShowPickListStore(directory: root)
        try await reader.open(listID: saved.id)
        XCTAssertEqual(reader.list(id: saved.id)?.target(for: row.id)?.pickedQuantity, 0)
        try sql("DROP TRIGGER fail_summary", in: root)
        try store.setPickedQuantity(2, listID: saved.id, rowID: row.id, expectedPickedQuantity: 0)
        XCTAssertNil(store.error)
        XCTAssertEqual(store.revision(for: saved.id), 1)
        XCTAssertThrowsError(try store.setPickedQuantity(4, listID: saved.id, rowID: row.id, expectedPickedQuantity: 2))
        XCTAssertThrowsError(try store.setPickedQuantity(1, listID: saved.id, rowID: row.id, expectedPickedQuantity: 0))
        XCTAssertEqual(store.list(id: saved.id)?.target(for: row.id)?.pickedQuantity, 2)
        XCTAssertEqual(store.revision(for: saved.id), 1)
    }

    func testStaleSessionCannotOverwriteOrDeleteNewerProgress() async throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = ShowPickListStore(directory: root)
        let row = target(location: 9, name: "Box", quantity: 3)
        let saved = try await first.create(name: "Friday", targets: [row])
        let stale = ShowPickListStore(directory: root)
        let staleDeletion = ShowPickListStore(directory: root)
        try await stale.open(listID: saved.id)
        try first.setPickedQuantity(2, listID: saved.id, rowID: row.id, expectedPickedQuantity: 0)
        XCTAssertThrowsError(try stale.setPickedQuantity(1, listID: saved.id, rowID: row.id, expectedPickedQuantity: 0)) {
            XCTAssertEqual($0 as? ShowPickListStoreFailure, .changed)
        }
        XCTAssertNil(stale.list(id: saved.id))
        XCTAssertThrowsError(try staleDeletion.delete(listID: saved.id)) {
            XCTAssertEqual($0 as? ShowPickListStoreFailure, .changed)
        }
        try await stale.open(listID: saved.id)
        XCTAssertEqual(stale.list(id: saved.id)?.target(for: row.id)?.pickedQuantity, 2)
        try first.delete(listID: saved.id)
        XCTAssertThrowsError(try stale.setPickedQuantity(0, listID: saved.id, rowID: row.id, expectedPickedQuantity: 2))
        XCTAssertTrue(stale.lists.isEmpty)
        XCTAssertNil(stale.list(id: saved.id))
    }

    func testLazyOpenIsolatesDamagedSnapshotAndUnknownSchemaPreventsWrites() async throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ShowPickListStore(directory: root)
        let row = target(location: 1, name: "Bulk", quantity: 1)
        let bad = try await store.create(name: "Old", targets: [row])
        let good = try await store.create(name: "Weekend", targets: [row])
        try sql("UPDATE snapshots SET snapshot = X'FF' WHERE list = '\(bad.id.uuidString)'", in: root)
        let reopened = ShowPickListStore(directory: root)
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertEqual(reopened.lists.count, 2)
        do {
            try await reopened.open(listID: bad.id)
            XCTFail("A damaged document must fail to open")
        } catch { XCTAssertEqual(error as? ShowPickListStoreFailure, .unreadable) }
        try await reopened.open(listID: good.id)
        XCTAssertEqual(reopened.list(id: good.id), good)
        try sql("PRAGMA user_version = 9", in: root)
        reopened.reload()
        XCTAssertFalse(reopened.isLoaded)
        XCTAssertEqual(reopened.lists.count, 2)
        XCTAssertThrowsError(try reopened.delete(listID: good.id))
        do {
            _ = try await reopened.create(name: "New", targets: [row])
            XCTFail("A future database format must remain untouched")
        } catch { XCTAssertEqual(error as? ShowPickListStoreFailure, .notLoaded) }
        try sql("PRAGMA user_version = 1", in: root)
        reopened.reload()
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertEqual(reopened.lists.count, 2)
    }

    private func sql(_ sql: String, in directory: URL) throws {
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(directory.appendingPathComponent("pick-lists.sqlite").path, &handle, SQLITE_OPEN_READWRITE, nil)
        defer { if let handle { sqlite3_close(handle) } }
        guard status == SQLITE_OK, let db = handle, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
