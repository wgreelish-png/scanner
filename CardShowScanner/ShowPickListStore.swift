import Foundation
import Observation
import SQLite3

struct ShowPickListSummary: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let createdAt: Date
    let targetCount: Int
    let plannedQuantity: Int
    fileprivate(set) var pickedQuantity: Int
    fileprivate var revision: Int

    var isComplete: Bool { pickedQuantity == plannedQuantity }
}

enum ShowPickListStoreFailure: LocalizedError, Equatable {
    case notLoaded, unavailable, changed, unreadable, unsupportedVersion, saveFailed, tooLarge

    var errorDescription: String? {
        switch self {
        case .notLoaded: "Reload your saved pick lists before making changes."
        case .unavailable: "This pick list is no longer available."
        case .changed: "This pick list changed while it was open. Reopen it to review the latest progress."
        case .unreadable: "The saved pick lists could not be read. Check available storage and try again."
        case .unsupportedVersion: "These pick lists were saved by a newer version of the app."
        case .saveFailed: "The change could not be saved. Check available storage and try again."
        case .tooLarge: "This pick list is too large to save on this device. Narrow your selection and try again."
        }
    }
}

/// Website snapshots are immutable. Each check updates one physical row and its
/// list's summary together. No checkout, scan list, or inventory writer is involved.
@MainActor @Observable final class ShowPickListStore {
    static let shared = ShowPickListStore()

    private(set) var lists: [ShowPickListSummary] = []
    private(set) var isLoaded = false
    private(set) var error: String?
    private var activeDocument: ShowPickList?
    @ObservationIgnored private var activeRequest: UUID?
    @ObservationIgnored private var pendingCreations: Set<UUID> = []
    private let disk: PickListDatabase

    init(directory: URL? = nil) {
        let directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CardShowScanner/PickLists", isDirectory: true)
        disk = PickListDatabase(url: directory.appendingPathComponent("pick-lists.sqlite"))
        reload()
    }

    func list(id: UUID) -> ShowPickList? { activeDocument?.id == id ? activeDocument : nil }

    func revision(for listID: UUID) -> Int { lists.first { $0.id == listID }?.revision ?? -1 }

    func reload() {
        do {
            let updated = try disk.summaries()
            if let id = activeDocument?.id, updated.first(where: { $0.id == id })?.revision != revision(for: id) {
                activeDocument = nil
            }
            lists = updated
            isLoaded = true
            error = nil
        } catch {
            isLoaded = false
            self.error = error.localizedDescription
        }
    }

    @discardableResult
    func create(name: String, targets: [ShowPickListTarget]) async throws -> ShowPickList {
        guard isLoaded else { throw ShowPickListStoreFailure.notLoaded }
        let disk = self.disk
        let id = UUID()
        let request = UUID()
        activeRequest = request
        pendingCreations.insert(id)
        defer { pendingCreations.remove(id) }
        do {
            let (document, summary) = try await Task.detached(priority: .userInitiated) {
                let document = try ShowPickList(id: id, name: name, targets: targets)
                guard document.targets.allSatisfy({ $0.pickedQuantity == 0 }) else { throw ShowPickListFailure.invalidPickedQuantity }
                let summary = try disk.create(document)
                return (document, summary)
            }.value
            // The insert committed. Publishing its result needs no second, fallible disk read.
            // A concurrent reload may already have exposed the document for editing or deletion.
            guard pendingCreations.contains(id) else { throw ShowPickListStoreFailure.unavailable }
            let latest = lists.first { $0.id == id } ?? summary
            publish(latest)
            if activeRequest == request, latest.revision == summary.revision { activeDocument = document }
            if !isLoaded { reload() }
            if isLoaded { error = nil }
            return document
        } catch {
            self.error = error.localizedDescription
            throw error
        }
    }

    func open(listID: UUID) async throws {
        guard isLoaded else { throw ShowPickListStoreFailure.notLoaded }
        let disk = self.disk
        let request = UUID()
        activeRequest = request
        do {
            guard let latest = try disk.summary(id: listID) else {
                forget(listID)
                throw ShowPickListStoreFailure.unavailable
            }
            if activeDocument?.id == listID, revision(for: listID) == latest.revision {
                error = nil
                return
            }
            let read = Task.detached(priority: .userInitiated) { try disk.document(id: listID) }
            let (document, summary) = try await withTaskCancellationHandler(operation: { try await read.value },
                onCancel: { read.cancel() })
            try Task.checkCancellation()
            guard activeRequest == request else { throw CancellationError() }
            guard let current = try disk.summary(id: listID) else {
                forget(listID)
                throw ShowPickListStoreFailure.unavailable
            }
            guard current.revision == summary.revision else {
                if activeDocument?.id == listID, revision(for: listID) == current.revision { return }
                if activeDocument?.id == listID { activeDocument = nil }
                publish(current)
                throw ShowPickListStoreFailure.changed
            }
            activeDocument = document
            publish(summary)
            error = nil
        } catch {
            if !(error is CancellationError) { self.error = error.localizedDescription }
            throw error
        }
    }

    func setPickedQuantity(_ quantity: Int, listID: UUID, rowID: ShowPickListRowID, expectedPickedQuantity: Int) throws {
        guard isLoaded else { throw ShowPickListStoreFailure.notLoaded }
        guard var document = list(id: listID), let index = lists.firstIndex(where: { $0.id == listID }),
              let row = document.target(for: rowID) else { throw ShowPickListStoreFailure.unavailable }
        guard row.pickedQuantity == expectedPickedQuantity else { throw ShowPickListStoreFailure.changed }
        try document.setPickedQuantity(quantity, for: rowID)
        do {
            let updated = try disk.set(quantity, rowID: rowID, expected: expectedPickedQuantity, summary: lists[index])
            lists[index] = updated
            activeDocument = document
            error = nil
        } catch {
            if error as? ShowPickListStoreFailure == .changed || error as? ShowPickListStoreFailure == .unavailable { reload() }
            self.error = error.localizedDescription
            throw error
        }
    }

    func delete(listID: UUID) throws {
        guard isLoaded else { throw ShowPickListStoreFailure.notLoaded }
        do {
            try disk.delete(id: listID, expectedRevision: revision(for: listID))
            forget(listID)
            error = nil
        } catch {
            if error as? ShowPickListStoreFailure == .changed { reload() }
            self.error = error.localizedDescription
            throw error
        }
    }

    private func forget(_ id: UUID) {
        pendingCreations.remove(id)
        if activeDocument?.id == id { activeDocument = nil }
        lists.removeAll { $0.id == id }
    }

    private func publish(_ summary: ShowPickListSummary) {
        if let index = lists.firstIndex(where: { $0.id == summary.id }) {
            lists[index] = summary
        } else {
            lists.append(summary)
            lists.sort { lhs, rhs in
                lhs.createdAt == rhs.createdAt ? lhs.id.uuidString < rhs.id.uuidString : lhs.createdAt > rhs.createdAt
            }
        }
    }
}

private struct PickListDatabase: Sendable {
    let url: URL
    private static let maximumSnapshotBytes = 256 * 1_024 * 1_024
    private static let columns = "id, name, created, target_count, planned, picked, revision"

    func summaries() throws -> [ShowPickListSummary] {
        guard try exists() else { return [] }
        return try connection { db in
            try statement(db, "SELECT " + Self.columns + " FROM lists ORDER BY created DESC, id") { query in
                var result: [ShowPickListSummary] = []
                while try hasRow(query) { result.append(try readSummary(query)) }
                return result
            }
        }
    }

    func summary(id: UUID) throws -> ShowPickListSummary? {
        guard try exists() else { return nil }
        return try connection { try summary(id, db: $0) }
    }

    private func summary(_ id: UUID, db: OpaquePointer) throws -> ShowPickListSummary? {
        try statement(db, "SELECT " + Self.columns + " FROM lists WHERE id = ?") { query in
            try bind(id.uuidString, to: query)
            guard try hasRow(query) else { return nil }
            return try readSummary(query)
        }
    }

    func document(id: UUID) throws -> (ShowPickList, ShowPickListSummary) {
        let (summary, data, counts) = try connection { db in
            // Capture one durable revision, then release the reader before decoding the cards.
            try transaction(db, write: false) {
                guard let summary = try self.summary(id, db: db) else { throw ShowPickListStoreFailure.unavailable }
                let data = try statement(db, "SELECT snapshot FROM snapshots WHERE list = ?") { query -> Data in
                    try bind(id.uuidString, to: query)
                    guard try hasRow(query) else { throw ShowPickListStoreFailure.unreadable }
                    let size = Int(sqlite3_column_bytes(query, 0))
                    guard (1...Self.maximumSnapshotBytes).contains(size),
                          let bytes = sqlite3_column_blob(query, 0) else { throw ShowPickListStoreFailure.unreadable }
                    return Data(bytes: bytes, count: size)
                }
                let counts = try statement(db, "SELECT location, inventory, quantity FROM progress WHERE list = ?") { query in
                    try bind(id.uuidString, to: query)
                    var counts: [ShowPickListRowID: Int] = [:]
                    while try hasRow(query) {
                        let row = ShowPickListRowID(locationID: integer(query, 0), inventoryID: integer(query, 1))
                        let quantity = integer(query, 2)
                        guard quantity > 0 else { throw ShowPickListStoreFailure.unreadable }
                        counts[row] = quantity
                    }
                    return counts
                }
                return (summary, data, counts)
            }
        }
        try Task.checkCancellation()
        var document: ShowPickList
        do { document = try JSONDecoder().decode(ShowPickList.self, from: data) }
        catch { throw ShowPickListStoreFailure.unreadable }
        guard document.id == id, document.name == summary.name, document.createdAt == summary.createdAt,
              document.targets.count == summary.targetCount, document.plannedQuantity == summary.plannedQuantity else {
            throw ShowPickListStoreFailure.unreadable
        }
        do { try document.restorePickedQuantities(counts) }
        catch { throw ShowPickListStoreFailure.unreadable }
        // The model just validated each count against its plan, including total overflow.
        guard counts.values.reduce(0, +) == summary.pickedQuantity else { throw ShowPickListStoreFailure.unreadable }
        return (document, summary)
    }

    func create(_ list: ShowPickList) throws -> ShowPickListSummary {
        let data = try JSONEncoder().encode(list)
        guard data.count <= Self.maximumSnapshotBytes else { throw ShowPickListStoreFailure.tooLarge }
        let summary = ShowPickListSummary(id: list.id, name: list.name, createdAt: list.createdAt,
            targetCount: list.targets.count, plannedQuantity: list.plannedQuantity, pickedQuantity: 0, revision: 0)
        try connection(write: true) { db in
            try transaction(db) {
                try statement(db, "INSERT INTO lists (id,name,created,target_count,planned,picked,revision) VALUES (?,?,?,?,?,0,0)") { query in
                    try bind(list.id.uuidString, to: query)
                    try bind(list.name, to: query, at: 2)
                    try check(sqlite3_bind_double(query, 3, list.createdAt.timeIntervalSinceReferenceDate))
                    try bind(summary.targetCount, to: query, at: 4)
                    try bind(summary.plannedQuantity, to: query, at: 5)
                    try finish(query)
                }
                try statement(db, "INSERT INTO snapshots (list,snapshot) VALUES (?,?)") { query in
                    try bind(list.id.uuidString, to: query)
                    try data.withUnsafeBytes { bytes in
                        // Keep the JSON alive through SQLite's write without making another binding copy.
                        try check(sqlite3_bind_blob(query, 2, bytes.baseAddress, Int32(bytes.count), nil))
                        defer { sqlite3_clear_bindings(query) }
                        try finish(query)
                    }
                }
            }
        }
        return summary
    }

    func set(_ quantity: Int, rowID: ShowPickListRowID, expected: Int, summary: ShowPickListSummary) throws -> ShowPickListSummary {
        guard try exists() else { throw ShowPickListStoreFailure.unavailable }
        return try connection(write: true) { db in
            try transaction(db) {
                guard let saved = try self.summary(summary.id, db: db) else { throw ShowPickListStoreFailure.unavailable }
                guard saved.revision == summary.revision else { throw ShowPickListStoreFailure.changed }
                let sql = "SELECT quantity FROM progress WHERE list = ? AND location = ? AND inventory = ?"
                let current = try statement(db, sql) { query in
                    try bind(rowID, listID: summary.id, to: query)
                    return try hasRow(query) ? integer(query, 0) : 0
                }
                guard current == expected else { throw ShowPickListStoreFailure.changed }
                if quantity == current { return saved }
                var updated = saved
                let sum = (saved.pickedQuantity - current).addingReportingOverflow(quantity)
                guard !sum.overflow, (0...saved.plannedQuantity).contains(sum.partialValue), saved.revision < Int.max else {
                    throw ShowPickListStoreFailure.unreadable
                }
                updated.pickedQuantity = sum.partialValue
                updated.revision += 1
                let update = quantity == 0 ? "DELETE FROM progress WHERE list = ? AND location = ? AND inventory = ?"
                    : "INSERT OR REPLACE INTO progress (list, location, inventory, quantity) VALUES (?,?,?,?)"
                try statement(db, update) { query in
                    try bind(rowID, listID: summary.id, to: query)
                    if quantity != 0 { try bind(quantity, to: query, at: 4) }
                    try finish(query)
                }
                try statement(db, "UPDATE lists SET picked = ?, revision = ? WHERE id = ?") { query in
                    try bind(updated.pickedQuantity, to: query, at: 1)
                    try bind(updated.revision, to: query, at: 2)
                    try bind(summary.id.uuidString, to: query, at: 3)
                    try finish(query)
                }
                return updated
            }
        }
    }

    func delete(id: UUID, expectedRevision: Int) throws {
        guard try exists() else { return }
        try connection(write: true) { db in
            try transaction(db) {
                guard let summary = try self.summary(id, db: db) else { return }
                guard summary.revision == expectedRevision else { throw ShowPickListStoreFailure.changed }
                try statement(db, "DELETE FROM lists WHERE id = ?") { query in
                    try bind(id.uuidString, to: query)
                    try finish(query)
                }
            }
        }
    }

    private func exists() throws -> Bool {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw ShowPickListStoreFailure.unreadable }
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        } catch { throw ShowPickListStoreFailure.unreadable }
    }

    private func connection<T>(write: Bool = false, _ body: (OpaquePointer) throws -> T) throws -> T {
        if write {
            do { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
            catch { throw ShowPickListStoreFailure.saveFailed }
        }
        var handle: OpaquePointer?
        let flags = write ? SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE : SQLITE_OPEN_READONLY
        let status = sqlite3_open_v2(url.path, &handle, flags, nil)
        defer { if let handle { sqlite3_close(handle) } }
        guard status == SQLITE_OK, let db = handle else {
            throw write ? ShowPickListStoreFailure.saveFailed : ShowPickListStoreFailure.unreadable
        }
        sqlite3_busy_timeout(db, 1000)
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, Int32(Self.maximumSnapshotBytes + 1024))
        try execute(db, "PRAGMA foreign_keys = ON")
        let version = try scalar(db, "PRAGMA user_version")
        if version == 0, write {
            try execute(db, "PRAGMA journal_mode = WAL")
            try transaction(db) {
                let current = try scalar(db, "PRAGMA user_version")
                guard current != 1 else { return }
                guard current == 0, try scalar(db, "SELECT COUNT(*) FROM sqlite_master") == 0 else {
                    throw ShowPickListStoreFailure.unreadable
                }
                try execute(db, """
                    CREATE TABLE lists (id TEXT PRIMARY KEY, name TEXT NOT NULL, created REAL NOT NULL,
                        target_count INTEGER NOT NULL, planned INTEGER NOT NULL, picked INTEGER NOT NULL,
                        revision INTEGER NOT NULL);
                    CREATE TABLE snapshots (list TEXT PRIMARY KEY REFERENCES lists(id) ON DELETE CASCADE, snapshot BLOB NOT NULL);
                    CREATE TABLE progress (list TEXT NOT NULL REFERENCES lists(id) ON DELETE CASCADE,
                        location INTEGER NOT NULL, inventory INTEGER NOT NULL, quantity INTEGER NOT NULL,
                        PRIMARY KEY(list, location, inventory)) WITHOUT ROWID;
                    PRAGMA user_version = 1;
                    """)
            }
        } else if version != 1 { throw version > 1 ? ShowPickListStoreFailure.unsupportedVersion : ShowPickListStoreFailure.unreadable }
        return try body(db)
    }

    private func readSummary(_ query: OpaquePointer) throws -> ShowPickListSummary {
        guard let idText = sqlite3_column_text(query, 0), let id = UUID(uuidString: String(cString: idText)),
              let name = sqlite3_column_text(query, 1) else { throw ShowPickListStoreFailure.unreadable }
        let summary = ShowPickListSummary(id: id, name: String(cString: name),
            createdAt: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(query, 2)),
            targetCount: integer(query, 3), plannedQuantity: integer(query, 4), pickedQuantity: integer(query, 5),
            revision: integer(query, 6))
        guard !summary.name.isEmpty, summary.createdAt.timeIntervalSinceReferenceDate.isFinite, summary.targetCount > 0,
              summary.plannedQuantity >= summary.targetCount, (0...summary.plannedQuantity).contains(summary.pickedQuantity),
              summary.revision >= 0 else { throw ShowPickListStoreFailure.unreadable }
        return summary
    }

    private func transaction<T>(_ db: OpaquePointer, write: Bool = true, _ body: () throws -> T) throws -> T {
        try execute(db, write ? "BEGIN IMMEDIATE" : "BEGIN")
        do {
            let result = try body()
            try execute(db, "COMMIT")
            return result
        } catch {
            try? execute(db, "ROLLBACK")
            throw error
        }
    }

    private func execute(_ db: OpaquePointer, _ sql: String) throws { try check(sqlite3_exec(db, sql, nil, nil, nil)) }

    private func scalar(_ db: OpaquePointer, _ sql: String) throws -> Int {
        try statement(db, sql) { query in
            guard try hasRow(query) else { throw ShowPickListStoreFailure.unreadable }
            return integer(query, 0)
        }
    }

    private func statement<T>(_ db: OpaquePointer, _ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var query: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &query, nil))
        guard let query else { throw ShowPickListStoreFailure.unreadable }
        defer { sqlite3_finalize(query) }
        return try body(query)
    }

    private func integer(_ query: OpaquePointer, _ index: Int32) -> Int { Int(sqlite3_column_int64(query, index)) }

    private func hasRow(_ query: OpaquePointer) throws -> Bool {
        switch sqlite3_step(query) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw ShowPickListStoreFailure.unreadable
        }
    }

    private func finish(_ query: OpaquePointer) throws {
        guard sqlite3_step(query) == SQLITE_DONE else { throw ShowPickListStoreFailure.saveFailed }
    }

    private func bind(_ row: ShowPickListRowID, listID: UUID, to query: OpaquePointer) throws {
        try bind(listID.uuidString, to: query)
        try bind(row.locationID, to: query, at: 2)
        try bind(row.inventoryID, to: query, at: 3)
    }

    private func bind(_ value: Int, to query: OpaquePointer, at index: Int32) throws {
        try check(sqlite3_bind_int64(query, index, Int64(value)))
    }

    private func bind(_ value: String, to query: OpaquePointer, at index: Int32 = 1) throws {
        try check(sqlite3_bind_text(query, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)))
    }

    private func check(_ result: Int32) throws {
        guard result == SQLITE_OK else {
            throw result == SQLITE_CORRUPT || result == SQLITE_NOTADB ? ShowPickListStoreFailure.unreadable : ShowPickListStoreFailure.saveFailed
        }
    }
}
