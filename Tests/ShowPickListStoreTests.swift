import SQLite3
import XCTest
@testable import CardShowScanner

@MainActor final class ShowPickListStoreTests: XCTestCase {
    private let destination = CardShowInventoryLocation(id: 600, name: "Saturday Table")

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
        let first = try await store.create(name: "  First show  ", targets: [shelf, reserve], destination: destination)
        XCTAssertEqual(first.name, "First show")
        try store.startPicking(listID: first.id, expectedRevision: 0)
        try store.setProgress(.init(pickedQuantity: 1), listID: first.id, rowID: shelf.id, expected: .init(pickedQuantity: 0))
        let second = try await store.create(name: "Sunday", targets: [shelf], destination: destination)
        XCTAssertNil(store.list(id: first.id), "Only the active document needs to occupy memory")
        let offline = ShowPickListStore(directory: pickDirectory)
        XCTAssertNil(offline.list(id: first.id))
        XCTAssertEqual(offline.lists.map(\.id), [second.id, first.id])
        XCTAssertEqual(offline.lists.last?.pickedQuantity, 1)
        XCTAssertEqual(offline.lists.last?.plannedQuantity, 5)
        try await offline.open(listID: first.id)
        XCTAssertEqual(offline.list(id: first.id)?.targets.map(\.stock), [shelf.stock, reserve.stock])
        XCTAssertEqual(offline.list(id: first.id)?.target(for: reserve.id)?.pickedQuantity, 0)
        try offline.setProgress(.init(pickedQuantity: 2), listID: first.id, rowID: shelf.id, expected: .init(pickedQuantity: 1))
        try offline.setProgress(.init(pickedQuantity: 3), listID: first.id, rowID: reserve.id, expected: .init(pickedQuantity: 0))
        try offline.finishPicking(listID: first.id, expectedRevision: offline.revision(for: first.id))
        XCTAssertEqual(offline.lists.last?.isFinished, true)
        let reopened = ShowPickListStore(directory: pickDirectory)
        try await reopened.open(listID: first.id)
        XCTAssertEqual(reopened.list(id: first.id)?.target(for: reserve.id)?.remainingQuantity, 0)
        try reopened.reopenPicking(listID: first.id, expectedRevision: reopened.revision(for: first.id))
        try reopened.setProgress(.init(pickedQuantity: 1), listID: first.id, rowID: reserve.id, expected: .init(pickedQuantity: 3))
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
        let saved = try await store.create(name: "Friday", targets: [row], destination: destination)
        try sql("CREATE TRIGGER fail_snapshot BEFORE INSERT ON snapshots BEGIN SELECT RAISE(ABORT, 'test'); END", in: root)
        do {
            _ = try await store.create(name: "Incomplete", targets: [row], destination: destination)
            XCTFail("A failed snapshot write must roll back its list summary")
        } catch { XCTAssertEqual(error as? ShowPickListStoreFailure, .saveFailed) }
        XCTAssertEqual(ShowPickListStore(directory: root).lists.map(\.id), [saved.id])
        try sql("DROP TRIGGER fail_snapshot", in: root)
        try store.startPicking(listID: saved.id, expectedRevision: 0)
        try sql("CREATE TRIGGER fail_summary BEFORE UPDATE ON lists BEGIN SELECT RAISE(ABORT, 'test'); END", in: root)
        XCTAssertThrowsError(try store.setProgress(.init(pickedQuantity: 2), listID: saved.id, rowID: row.id, expected: .init(pickedQuantity: 0)))
        XCTAssertNotNil(store.error)
        XCTAssertEqual(store.list(id: saved.id)?.target(for: row.id)?.pickedQuantity, 0)
        let reader = ShowPickListStore(directory: root)
        try await reader.open(listID: saved.id)
        XCTAssertEqual(reader.list(id: saved.id)?.target(for: row.id)?.pickedQuantity, 0)
        try sql("DROP TRIGGER fail_summary", in: root)
        try store.setProgress(.init(pickedQuantity: 2), listID: saved.id, rowID: row.id, expected: .init(pickedQuantity: 0))
        XCTAssertNil(store.error)
        XCTAssertEqual(store.revision(for: saved.id), 2)
        XCTAssertThrowsError(try store.setProgress(.init(pickedQuantity: 4), listID: saved.id, rowID: row.id, expected: .init(pickedQuantity: 2)))
        XCTAssertThrowsError(try store.setProgress(.init(pickedQuantity: 1), listID: saved.id, rowID: row.id, expected: .init(pickedQuantity: 0)))
        XCTAssertEqual(store.list(id: saved.id)?.target(for: row.id)?.pickedQuantity, 2)
        XCTAssertEqual(store.revision(for: saved.id), 2)
    }

    func testStaleSessionCannotOverwriteOrDeleteNewerProgress() async throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = ShowPickListStore(directory: root)
        let row = target(location: 9, name: "Box", quantity: 3)
        let saved = try await first.create(name: "Friday", targets: [row], destination: destination)
        try first.startPicking(listID: saved.id, expectedRevision: 0)
        let stale = ShowPickListStore(directory: root)
        let staleDeletion = ShowPickListStore(directory: root)
        try await stale.open(listID: saved.id)
        try first.setProgress(.init(pickedQuantity: 2), listID: saved.id, rowID: row.id, expected: .init(pickedQuantity: 0))
        XCTAssertThrowsError(try stale.setProgress(.init(pickedQuantity: 1), listID: saved.id, rowID: row.id, expected: .init(pickedQuantity: 0))) {
            XCTAssertEqual($0 as? ShowPickListStoreFailure, .changed)
        }
        XCTAssertNil(stale.list(id: saved.id))
        XCTAssertThrowsError(try staleDeletion.delete(listID: saved.id)) {
            XCTAssertEqual($0 as? ShowPickListStoreFailure, .changed)
        }
        try await stale.open(listID: saved.id)
        XCTAssertEqual(stale.list(id: saved.id)?.target(for: row.id)?.pickedQuantity, 2)
        try first.delete(listID: saved.id)
        XCTAssertThrowsError(try stale.setProgress(.init(pickedQuantity: 0), listID: saved.id, rowID: row.id, expected: .init(pickedQuantity: 2)))
        XCTAssertTrue(stale.lists.isEmpty)
        XCTAssertNil(stale.list(id: saved.id))
    }

    func testLazyOpenIsolatesDamagedSnapshotAndUnknownSchemaPreventsWrites() async throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ShowPickListStore(directory: root)
        let row = target(location: 1, name: "Bulk", quantity: 1)
        let bad = try await store.create(name: "Old", targets: [row], destination: destination)
        let good = try await store.create(name: "Weekend", targets: [row], destination: destination)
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
            _ = try await reopened.create(name: "New", targets: [row], destination: destination)
            XCTFail("A future database format must remain untouched")
        } catch { XCTAssertEqual(error as? ShowPickListStoreFailure, .notLoaded) }
        try sql("PRAGMA user_version = 2", in: root)
        reopened.reload()
        XCTAssertTrue(reopened.isLoaded)
        XCTAssertEqual(reopened.lists.count, 2)
    }

    func testSkippedAndMissingCopiesPersistWithLocationCursorAndExplicitFinish() async throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ShowPickListStore(directory: root)
        let shelf = target(location: 17, name: "Shelf", quantity: 4)
        let reserve = target(location: 18, name: "Reserve", quantity: 2)
        let pull = try await store.create(name: "Show", targets: [shelf, reserve], destination: destination)
        let id = pull.id
        XCTAssertThrowsError(try store.setProgress(.init(disposition: .missing), listID: id, rowID: shelf.id, expected: .init()))
        try store.startPicking(listID: id, expectedRevision: 0)
        try store.setCursor(reserve.id, listID: id, expectedRevision: 1)
        let partial = ShowPickListProgress(pickedQuantity: 1, disposition: .skipped)
        try store.setProgress(partial, listID: id, rowID: reserve.id, expected: .init(), nextCursor: shelf.id)
        XCTAssertThrowsError(try store.finishPicking(listID: id, expectedRevision: store.revision(for: id)))
        let offline = ShowPickListStore(directory: root)
        try await offline.open(listID: id)
        XCTAssertEqual(offline.summary(for: id)?.destination, destination)
        XCTAssertEqual(offline.summary(for: id)?.cursor, shelf.id)
        XCTAssertEqual(offline.list(id: id)?.target(for: reserve.id)?.progress, partial)
        XCTAssertEqual(offline.summary(for: id)?.pendingQuantity, 4)
        try sql("CREATE TRIGGER fail_cursor BEFORE UPDATE ON lists BEGIN SELECT RAISE(ABORT, 'test'); END", in: root)
        XCTAssertThrowsError(try offline.setProgress(.init(disposition: .missing), listID: id, rowID: shelf.id,
            expected: .init(), nextCursor: reserve.id))
        XCTAssertEqual(offline.revision(for: id), 3)
        XCTAssertEqual(offline.summary(for: id)?.cursor, shelf.id)
        try sql("DROP TRIGGER fail_cursor", in: root)
        try offline.setProgress(.init(disposition: .missing), listID: id, rowID: shelf.id, expected: .init())
        let allHandled = try XCTUnwrap(offline.summary(for: id))
        XCTAssertFalse(allHandled.isFinished)
        XCTAssertEqual([allHandled.pickedQuantity, allHandled.skippedQuantity, allHandled.missingQuantity, allHandled.pendingQuantity],
                       [1, 1, 4, 0])
        try offline.finishPicking(listID: id, expectedRevision: offline.revision(for: id))
        let reopened = ShowPickListStore(directory: root)
        try await reopened.open(listID: id)
        XCTAssertEqual(reopened.summary(for: id)?.isFinished, true)
        XCTAssertThrowsError(try reopened.setProgress(.init(), listID: id, rowID: shelf.id, expected: .init(disposition: .missing)))
        try reopened.reopenPicking(listID: id, expectedRevision: reopened.revision(for: id))
        XCTAssertEqual(reopened.summary(for: id)?.missingQuantity, 4)
        try reopened.setProgress(.init(), listID: id, rowID: shelf.id, expected: .init(disposition: .missing), nextCursor: shelf.id)
        XCTAssertEqual(reopened.summary(for: id)?.pendingQuantity, 4)
        XCTAssertEqual(reopened.list(id: id)?.target(for: reserve.id)?.progress, partial)
        // A closed pull can accurately report that the picker found zero copies.
        try reopened.setProgress(.init(disposition: .skipped), listID: id, rowID: reserve.id, expected: partial)
        try reopened.setProgress(.init(disposition: .missing), listID: id, rowID: shelf.id, expected: .init())
        try reopened.finishPicking(listID: id, expectedRevision: reopened.revision(for: id))
        XCTAssertEqual(reopened.summary(for: id)?.pickedQuantity, 0)
        XCTAssertEqual(reopened.summary(for: id)?.isFinished, true)
    }

    func testReconfirmUnstartedPlanPreservesIdentityAndRejectsStaleOrStartedEdits() async throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ShowPickListStore(directory: root)
        let original = target(location: 17, name: "Shelf", quantity: 3)
        let revised = target(location: 18, name: "Reserve", quantity: 2)
        let first = try await store.create(name: "Draft", targets: [original], destination: destination)
        let other = ShowPickListStore(directory: root)
        try await other.open(listID: first.id)
        let secondDestination = CardShowInventoryLocation(id: 601, name: "Sunday Case")
        try sql("CREATE TRIGGER reject_edit BEFORE INSERT ON snapshots BEGIN SELECT RAISE(ABORT, 'full'); END", in: root)
        do {
            _ = try await store.replaceUnstarted(id: first.id, expectedRevision: 0, name: "Failed edit",
                targets: [revised], destination: secondDestination)
            XCTFail("A failed replacement must preserve the confirmed plan")
        } catch { XCTAssertEqual(error as? ShowPickListStoreFailure, .saveFailed) }
        let afterFailure = ShowPickListStore(directory: root)
        try await afterFailure.open(listID: first.id)
        XCTAssertEqual(afterFailure.list(id: first.id), first)
        XCTAssertEqual(afterFailure.revision(for: first.id), 0)
        try sql("DROP TRIGGER reject_edit", in: root)
        let saved = try await store.replaceUnstarted(id: first.id, expectedRevision: 0, name: "Sunday",
            targets: [revised], destination: secondDestination)
        XCTAssertEqual(saved.id, first.id)
        XCTAssertEqual(saved.createdAt, first.createdAt)
        XCTAssertEqual(saved.target(for: revised.id)?.plannedQuantity, 2)
        do {
            _ = try await other.replaceUnstarted(id: first.id, expectedRevision: 0, name: "Stale",
                targets: [original], destination: destination)
            XCTFail("A stale scene must not replace the confirmed plan")
        } catch { XCTAssertEqual(error as? ShowPickListStoreFailure, .changed) }
        try await other.open(listID: first.id)
        XCTAssertEqual(other.list(id: first.id), saved)
        try other.startPicking(listID: first.id, expectedRevision: other.revision(for: first.id))
        do {
            _ = try await other.replaceUnstarted(id: first.id, expectedRevision: other.revision(for: first.id), name: "Late edit",
                targets: [original], destination: destination)
            XCTFail("Starting the guided pull freezes its confirmed plan")
        } catch { XCTAssertEqual(error as? ShowPickListStoreFailure, .planStarted) }
        do {
            _ = try await other.create(name: "Wrong destination", targets: [original], destination: original.stock.location)
            XCTFail("A new transfer cannot pick stock already at its destination")
        } catch { XCTAssertEqual(error as? ShowPickListStoreFailure, .invalidDestination) }
        XCTAssertEqual(other.summary(for: first.id)?.destination, secondDestination)
    }

    func testBuild133UpgradeRollsBackAndPreservesReadyPartialAndCompletedLists() async throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let ids = try legacyDatabase(in: root)
        try sql("CREATE TRIGGER interrupt_upgrade BEFORE UPDATE ON lists BEGIN SELECT RAISE(ABORT, 'full'); END", in: root)
        let store = ShowPickListStore(directory: root)
        XCTAssertFalse(store.isLoaded)
        XCTAssertEqual(try scalar("PRAGMA user_version", in: root), 1)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM pragma_table_info('lists') WHERE name='started'", in: root), 0)
        try sql("DROP TRIGGER interrupt_upgrade", in: root)
        store.reload()
        XCTAssertTrue(store.isLoaded)
        XCTAssertEqual(try scalar("PRAGMA user_version", in: root), 2)
        XCTAssertEqual(store.summary(for: ids[0])?.hasStarted, false)
        XCTAssertEqual(store.summary(for: ids[1])?.hasStarted, true)
        XCTAssertEqual(store.summary(for: ids[2])?.isFinished, true)
        let rowID = ShowPickListRowID(locationID: 17, inventoryID: 7)
        for (count, id) in ids.enumerated() {
            try await store.open(listID: id)
            let document = try XCTUnwrap(store.list(id: id))
            XCTAssertNil(document.destination)
            XCTAssertEqual(document.target(for: rowID)?.progress, .init(pickedQuantity: count))
            XCTAssertEqual(document.plannedQuantity, 2)
        }
        let other = ShowPickListStore(directory: root)
        try await other.open(listID: ids[2])
        try store.assignDestination(destination, listID: ids[2], expectedRevision: store.revision(for: ids[2]))
        XCTAssertThrowsError(try other.assignDestination(.init(id: 801, name: "Stale"), listID: ids[2],
            expectedRevision: other.revision(for: ids[2]))) { XCTAssertEqual($0 as? ShowPickListStoreFailure, .changed) }
        try await other.open(listID: ids[2])
        XCTAssertEqual(other.summary(for: ids[2])?.isFinished, true)
        XCTAssertEqual(other.list(id: ids[2])?.destination, destination)
        XCTAssertEqual(other.list(id: ids[2])?.target(for: rowID)?.pickedQuantity, 2)
        try other.delete(listID: ids[2])
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM snapshots", in: root), 2)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM progress", in: root), 1)
        try await store.open(listID: ids[1])
        try store.setProgress(.init(pickedQuantity: 1, disposition: .missing), listID: ids[1], rowID: rowID,
            expected: .init(pickedQuantity: 1))
        XCTAssertEqual(store.summary(for: ids[1])?.missingQuantity, 1)
        try await store.open(listID: ids[0])
        let edited = try await store.replaceUnstarted(id: ids[0], expectedRevision: 0, name: "Confirmed",
            targets: [target(location: 17, name: "Shelf", quantity: 1)], destination: destination)
        XCTAssertEqual(edited.destination, destination)
        XCTAssertEqual(edited.plannedQuantity, 1)
    }

    private func legacyDatabase(in directory: URL) throws -> [UUID] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Build 133's on-device schema and JSON layout. The snapshot has no outcome or destination fields.
        try sql("""
            CREATE TABLE lists (id TEXT PRIMARY KEY, name TEXT NOT NULL, created REAL NOT NULL,
                target_count INTEGER NOT NULL, planned INTEGER NOT NULL, picked INTEGER NOT NULL,
                revision INTEGER NOT NULL);
            CREATE TABLE snapshots (list TEXT PRIMARY KEY REFERENCES lists(id) ON DELETE CASCADE, snapshot BLOB NOT NULL);
            CREATE TABLE progress (list TEXT NOT NULL REFERENCES lists(id) ON DELETE CASCADE,
                location INTEGER NOT NULL, inventory INTEGER NOT NULL, quantity INTEGER NOT NULL,
                PRIMARY KEY(list, location, inventory)) WITHOUT ROWID;
            PRAGMA user_version = 1;
            """, in: directory)
        let ids = [UUID(), UUID(), UUID()]
        for (count, id) in ids.enumerated() {
            let json = """
                {"id":"\(id.uuidString)","name":"Legacy","createdAt":100,"targets":[
                  {"pickedQuantity":0,"plannedQuantity":2,"stock":{"location":{"id":17,"name":"Shelf"},
                  "inventoryID":7,"quantity":8,"card":{"identity":{"game":"Pokémon","productID":"p:42",
                  "skuID":"4200","printing":"Holofoil","language":"English","condition":"Near Mint"},"name":"Fixture",
                  "set":"Fixture set","number":"42","marketPrice":8,"confidence":100,"printings":["Holofoil"]}}}]}
                """
            try sql("""
                INSERT INTO lists VALUES ('\(id.uuidString)', 'Legacy', 100, 1, 2, \(count), \(count));
                INSERT INTO snapshots VALUES ('\(id.uuidString)', CAST('\(json)' AS BLOB));
                """, in: directory)
            if count > 0 { try sql("INSERT INTO progress VALUES ('\(id.uuidString)',17,7,\(count))", in: directory) }
        }
        return ids
    }

    private func scalar(_ sql: String, in directory: URL) throws -> Int {
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(directory.appendingPathComponent("pick-lists.sqlite").path, &handle, SQLITE_OPEN_READONLY, nil)
        defer { if let handle { sqlite3_close(handle) } }
        var query: OpaquePointer?
        guard status == SQLITE_OK, let db = handle, sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK, let query else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_finalize(query) }
        guard sqlite3_step(query) == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
        return Int(sqlite3_column_int64(query, 0))
    }

    private func sql(_ sql: String, in directory: URL) throws {
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(directory.appendingPathComponent("pick-lists.sqlite").path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        defer { if let handle { sqlite3_close(handle) } }
        guard status == SQLITE_OK, let db = handle, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
