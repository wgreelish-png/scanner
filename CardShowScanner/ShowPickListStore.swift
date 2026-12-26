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
    fileprivate(set) var destination: CardShowInventoryLocation?
    fileprivate(set) var skippedQuantity = 0
    fileprivate(set) var missingQuantity = 0
    fileprivate(set) var hasStarted = false
    fileprivate(set) var isFinished = false
    fileprivate(set) var cursor: ShowPickListRowID?

    var pendingQuantity: Int { plannedQuantity - pickedQuantity - skippedQuantity - missingQuantity }
    var isComplete: Bool { isFinished }

}

enum ShowPickListStoreFailure: LocalizedError, Equatable {
    case notLoaded, unavailable, changed, unreadable, unsupportedVersion, saveFailed, tooLarge
    case planStarted, startRequired, alreadyFinished, unfinishedCards, invalidDestination

    var errorDescription: String? {
        switch self {
        case .planStarted: "Picking has started. The confirmed list and its targets are locked."
        case .startRequired: "Start picking before recording an outcome."
        case .alreadyFinished: "Reopen this finished pick list to change its outcomes."
        case .unfinishedCards: "Pick, skip, or mark the remaining copies as missing before finishing."
        case .invalidDestination: "Choose a valid destination separate from the cards you plan to pick."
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

/// A confirmed plan can be replaced until picking starts. During a pull the reviewed
/// stock stays frozen, and each physical outcome and guide position commit together.
@MainActor @Observable final class ShowPickListStore {
    static var shared: ShowPickListStore { InventoryProfiles.shared.resources.picks }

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

    func summary(for listID: UUID) -> ShowPickListSummary? { lists.first { $0.id == listID } }

    func revision(for listID: UUID) -> Int { summary(for: listID)?.revision ?? -1 }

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
    func create(name: String, targets: [ShowPickListTarget], destination: CardShowInventoryLocation) async throws -> ShowPickList {
        guard isLoaded else { throw ShowPickListStoreFailure.notLoaded }
        let disk = self.disk
        let id = UUID()
        let request = UUID()
        activeRequest = request
        pendingCreations.insert(id)
        defer { pendingCreations.remove(id) }
        do {
            let (document, summary) = try await Task.detached(priority: .userInitiated) {
                try Self.validateReviewed(targets, destination: destination)
                let document = try ShowPickList(id: id, name: name, targets: targets, destination: destination)
                let summary = try disk.savePlan(document, replacing: nil)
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

    private nonisolated static func validateReviewed(_ targets: [ShowPickListTarget], destination: CardShowInventoryLocation) throws {
        guard destination.id > 0, CardShowInventoryDecoder.isValidLocationName(destination.name),
              !targets.contains(where: { $0.stock.location.id == destination.id }) else {
            throw ShowPickListStoreFailure.invalidDestination
        }
        guard targets.allSatisfy({ $0.progress.isEmpty }) else { throw ShowPickListFailure.invalidPickedQuantity }
    }

    @discardableResult
    func replaceUnstarted(id: UUID, expectedRevision: Int, name: String, targets: [ShowPickListTarget],
                          destination: CardShowInventoryLocation) async throws -> ShowPickList {
        let current = try currentSummary(id, expectedRevision: expectedRevision)
        guard !current.hasStarted else { throw ShowPickListStoreFailure.planStarted }
        guard let previous = list(id: id) else { throw ShowPickListStoreFailure.unavailable }
        let disk = self.disk
        let request = UUID()
        activeRequest = request
        do {
            let (document, updated) = try await Task.detached(priority: .userInitiated) {
                try Self.validateReviewed(targets, destination: destination)
                let document = try previous.replacingUnstartedPlan(name: name, targets: targets, destination: destination)
                return (document, try disk.savePlan(document, replacing: current))
            }.value
            guard let latest = summary(for: id) else { throw ShowPickListStoreFailure.unavailable }
            if latest.revision <= updated.revision {
                publish(updated)
                if activeRequest == request { activeDocument = document }
                else if activeDocument?.id == id { activeDocument = nil }
            }
            error = nil
            return document
        } catch {
            report(error)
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

    func setProgress(_ progress: ShowPickListProgress, listID: UUID, rowID: ShowPickListRowID,
                     expected: ShowPickListProgress, nextCursor: ShowPickListRowID? = nil,
                     expectedRevision: Int? = nil) throws {
        guard isLoaded else { throw ShowPickListStoreFailure.notLoaded }
        guard var document = list(id: listID), let summary = summary(for: listID),
              let row = document.target(for: rowID) else { throw ShowPickListStoreFailure.unavailable }
        if let expectedRevision, summary.revision != expectedRevision { throw ShowPickListStoreFailure.changed }
        guard summary.hasStarted else { throw ShowPickListStoreFailure.startRequired }
        guard !summary.isFinished else { throw ShowPickListStoreFailure.alreadyFinished }
        guard row.progress == expected else { throw ShowPickListStoreFailure.changed }
        if let nextCursor, document.target(for: nextCursor) == nil { throw ShowPickListFailure.unavailableTarget }
        try document.setProgress(progress, for: rowID)
        guard let nextRow = document.target(for: rowID) else { throw ShowPickListStoreFailure.unavailable }
        do {
            let updated = try disk.set(nextRow, previous: row, summary: summary, nextCursor: nextCursor)
            publish(updated)
            activeDocument = document
            error = nil
        } catch {
            report(error)
            throw error
        }
    }

    func setCursor(_ rowID: ShowPickListRowID?, listID: UUID, expectedRevision: Int) throws {
        guard let document = list(id: listID) else { throw ShowPickListStoreFailure.unavailable }
        if let rowID, document.target(for: rowID) == nil { throw ShowPickListFailure.unavailableTarget }
        try updateState(listID, expectedRevision: expectedRevision) { summary in
            guard summary.hasStarted else { throw ShowPickListStoreFailure.startRequired }
            guard !summary.isFinished else { throw ShowPickListStoreFailure.alreadyFinished }
            summary.cursor = rowID
        }
    }

    func startPicking(listID: UUID, expectedRevision: Int) throws {
        try updateState(listID, expectedRevision: expectedRevision) { summary in
            guard !summary.isFinished else { throw ShowPickListStoreFailure.alreadyFinished }
            summary.hasStarted = true
        }
    }

    func finishPicking(listID: UUID, expectedRevision: Int) throws {
        try updateState(listID, expectedRevision: expectedRevision) { summary in
            guard summary.hasStarted else { throw ShowPickListStoreFailure.startRequired }
            guard summary.pendingQuantity == 0 else { throw ShowPickListStoreFailure.unfinishedCards }
            summary.isFinished = true
            summary.cursor = nil
        }
    }

    func reopenPicking(listID: UUID, expectedRevision: Int) throws {
        try updateState(listID, expectedRevision: expectedRevision) { summary in
            guard summary.hasStarted else { throw ShowPickListStoreFailure.startRequired }
            summary.isFinished = false
        }
    }

    func assignDestination(_ destination: CardShowInventoryLocation, listID: UUID, expectedRevision: Int) throws {
        guard destination.id > 0, CardShowInventoryDecoder.isValidLocationName(destination.name) else {
            throw ShowPickListStoreFailure.invalidDestination
        }
        var document = list(id: listID)
        try document?.setDestination(destination)
        try updateState(listID, expectedRevision: expectedRevision) { summary in
            guard summary.destination == nil || summary.destination == destination else { throw ShowPickListStoreFailure.changed }
            summary.destination = destination
        }
        if let document { activeDocument = document }
    }

    private func currentSummary(_ id: UUID, expectedRevision: Int) throws -> ShowPickListSummary {
        guard isLoaded else { throw ShowPickListStoreFailure.notLoaded }
        guard let current = summary(for: id) else { throw ShowPickListStoreFailure.unavailable }
        guard current.revision == expectedRevision else { throw ShowPickListStoreFailure.changed }
        return current
    }

    private func updateState(_ id: UUID, expectedRevision: Int,
                             update: (inout ShowPickListSummary) throws -> Void) throws {
        let current = try currentSummary(id, expectedRevision: expectedRevision)
        var next = current
        try update(&next)
        do {
            publish(try disk.saveState(next, previous: current))
            error = nil
        } catch {
            report(error)
            throw error
        }
    }

    private func report(_ failure: Error) {
        if failure as? ShowPickListStoreFailure == .changed || failure as? ShowPickListStoreFailure == .unavailable { reload() }
        error = failure.localizedDescription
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
    private static let columns = "id, name, created, target_count, planned, picked, revision, destination_id, destination_name, skipped, missing, started, finished, cursor_location, cursor_inventory"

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
        let (summary, data, progress) = try connection { db in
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
                let progress = try statement(db, "SELECT location, inventory, quantity, disposition FROM progress WHERE list = ?") { query in
                    try bind(id.uuidString, to: query)
                    var rows: [ShowPickListRowID: ShowPickListProgress] = [:]
                    while try hasRow(query) {
                        if rows.count.isMultiple(of: 2_048) { try Task.checkCancellation() }
                        let row = ShowPickListRowID(locationID: integer(query, 0), inventoryID: integer(query, 1))
                        let outcome = try readProgress(query, quantityColumn: 2, dispositionColumn: 3)
                        guard !outcome.isEmpty else { throw ShowPickListStoreFailure.unreadable }
                        rows[row] = outcome
                    }
                    return rows
                }
                return (summary, data, progress)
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
        try Task.checkCancellation()
        if let cursor = summary.cursor, document.target(for: cursor) == nil { throw ShowPickListStoreFailure.unreadable }
        do {
            if let frozen = document.destination, frozen != summary.destination { throw ShowPickListStoreFailure.unreadable }
            if let destination = summary.destination { try document.setDestination(destination) }
            try document.restoreProgress(progress)
        } catch { throw ShowPickListStoreFailure.unreadable }
        guard document.pickedQuantity == summary.pickedQuantity, document.skippedQuantity == summary.skippedQuantity,
              document.missingQuantity == summary.missingQuantity else { throw ShowPickListStoreFailure.unreadable }
        return (document, summary)
    }

    func savePlan(_ list: ShowPickList, replacing previous: ShowPickListSummary?) throws -> ShowPickListSummary {
        let data = try JSONEncoder().encode(list)
        guard data.count <= Self.maximumSnapshotBytes else { throw ShowPickListStoreFailure.tooLarge }
        guard let destination = list.destination else { throw ShowPickListStoreFailure.invalidDestination }
        var next = ShowPickListSummary(id: list.id, name: list.name, createdAt: list.createdAt,
            targetCount: list.targets.count, plannedQuantity: list.plannedQuantity, pickedQuantity: 0, revision: 0,
            destination: destination)
        try connection(write: true) { db in
            try transaction(db) {
                if let previous {
                    let saved = try matching(previous, db: db)
                    guard !saved.hasStarted else { throw ShowPickListStoreFailure.planStarted }
                    next.revision = try nextRevision(saved)
                    try statement(db, """
                        UPDATE lists SET name=?, target_count=?, planned=?, destination_id=?, destination_name=?, revision=? WHERE id=?
                        """) { query in
                        try bind(list.name, to: query, at: 1)
                        try bind(next.targetCount, to: query, at: 2)
                        try bind(next.plannedQuantity, to: query, at: 3)
                        try bind(destination.id, to: query, at: 4)
                        try bind(destination.name, to: query, at: 5)
                        try bind(next.revision, to: query, at: 6)
                        try bind(list.id.uuidString, to: query, at: 7)
                        try finish(query)
                    }
                } else {
                    try statement(db, """
                        INSERT INTO lists (id,name,created,target_count,planned,picked,revision,destination_id,destination_name)
                        VALUES (?,?,?,?,?,0,0,?,?)
                        """) { query in
                        try bind(list.id.uuidString, to: query)
                        try bind(list.name, to: query, at: 2)
                        try check(sqlite3_bind_double(query, 3, list.createdAt.timeIntervalSinceReferenceDate))
                        try bind(next.targetCount, to: query, at: 4)
                        try bind(next.plannedQuantity, to: query, at: 5)
                        try bind(destination.id, to: query, at: 6)
                        try bind(destination.name, to: query, at: 7)
                        try finish(query)
                    }
                }
                try statement(db, "INSERT OR REPLACE INTO snapshots (list,snapshot) VALUES (?,?)") { query in
                    try bind(list.id.uuidString, to: query)
                    try data.withUnsafeBytes { bytes in
                        try check(sqlite3_bind_blob(query, 2, bytes.baseAddress, Int32(bytes.count), nil))
                        defer { sqlite3_clear_bindings(query) }
                        try finish(query)
                    }
                }
            }
        }
        return next
    }

    func set(_ target: ShowPickListTarget, previous: ShowPickListTarget, summary: ShowPickListSummary, nextCursor: ShowPickListRowID?) throws -> ShowPickListSummary {
        guard try exists() else { throw ShowPickListStoreFailure.unavailable }
        return try connection(write: true) { db in
            try transaction(db) {
                let saved = try matching(summary, db: db)
                let sql = "SELECT quantity, disposition FROM progress WHERE list=? AND location=? AND inventory=?"
                let current = try statement(db, sql) { query in
                    try bind(target.id, listID: summary.id, to: query)
                    guard try hasRow(query) else { return ShowPickListProgress() }
                    return try readProgress(query, quantityColumn: 0, dispositionColumn: 1)
                }
                guard current == previous.progress else { throw ShowPickListStoreFailure.changed }
                if target.progress == current && saved.cursor == nextCursor { return saved }
                var next = saved
                next.pickedQuantity = saved.pickedQuantity - previous.pickedQuantity + target.pickedQuantity
                next.skippedQuantity = saved.skippedQuantity - previous.skippedQuantity + target.skippedQuantity
                next.missingQuantity = saved.missingQuantity - previous.missingQuantity + target.missingQuantity
                next.cursor = nextCursor
                next.revision = try nextRevision(saved)
                let statementSQL = target.progress.isEmpty ? "DELETE FROM progress WHERE list=? AND location=? AND inventory=?"
                    : "INSERT OR REPLACE INTO progress (list,location,inventory,quantity,disposition) VALUES (?,?,?,?,?)"
                try statement(db, statementSQL) { query in
                    try bind(target.id, listID: summary.id, to: query)
                    if !target.progress.isEmpty {
                        try bind(target.pickedQuantity, to: query, at: 4)
                        try bind(target.disposition.rawValue, to: query, at: 5)
                    }
                    try finish(query)
                }
                try updateSummary(next, db: db)
                return next
            }
        }
    }

    func saveState(_ updated: ShowPickListSummary, previous: ShowPickListSummary) throws -> ShowPickListSummary {
        guard try exists() else { throw ShowPickListStoreFailure.unavailable }
        return try connection(write: true) { db in
            try transaction(db) {
                let saved = try matching(previous, db: db)
                if saved == updated { return saved }
                var next = updated
                next.revision = try nextRevision(saved)
                try updateSummary(next, db: db)
                return next
            }
        }
    }

    private func matching(_ expected: ShowPickListSummary, db: OpaquePointer) throws -> ShowPickListSummary {
        guard let saved = try summary(expected.id, db: db) else { throw ShowPickListStoreFailure.unavailable }
        guard saved == expected else { throw ShowPickListStoreFailure.changed }
        return saved
    }

    private func nextRevision(_ saved: ShowPickListSummary) throws -> Int {
        guard saved.revision < Int.max else { throw ShowPickListStoreFailure.unreadable }
        return saved.revision + 1
    }

    private func updateSummary(_ summary: ShowPickListSummary, db: OpaquePointer) throws {
        try statement(db, """
            UPDATE lists SET picked=?, skipped=?, missing=?, started=?, finished=?, revision=?, destination_id=?, destination_name=?, cursor_location=?, cursor_inventory=? WHERE id=?
            """) { query in
            try bind(summary.pickedQuantity, to: query, at: 1)
            try bind(summary.skippedQuantity, to: query, at: 2)
            try bind(summary.missingQuantity, to: query, at: 3)
            try bind(summary.hasStarted ? 1 : 0, to: query, at: 4)
            try bind(summary.isFinished ? 1 : 0, to: query, at: 5)
            try bind(summary.revision, to: query, at: 6)
            if let destination = summary.destination {
                try bind(destination.id, to: query, at: 7)
                try bind(destination.name, to: query, at: 8)
            }
            if let cursor = summary.cursor {
                try bind(cursor.locationID, to: query, at: 9)
                try bind(cursor.inventoryID, to: query, at: 10)
            }
            try bind(summary.id.uuidString, to: query, at: 11)
            try finish(query)
        }
    }

    private func readProgress(_ query: OpaquePointer, quantityColumn: Int32, dispositionColumn: Int32) throws -> ShowPickListProgress {
        guard let text = sqlite3_column_text(query, dispositionColumn),
              let disposition = ShowPickListDisposition(rawValue: String(cString: text)) else {
            throw ShowPickListStoreFailure.unreadable
        }
        let count = integer(query, quantityColumn)
        guard count >= 0 else { throw ShowPickListStoreFailure.unreadable }
        return ShowPickListProgress(pickedQuantity: count, disposition: disposition)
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
        if version == 1 && !write {
            // Only upgrading a Build 133 database requires a writable connection on first read.
            return try connection(write: true, body)
        }
        if write && (version == 0 || version == 1) {
            if version == 0 { try execute(db, "PRAGMA journal_mode = WAL") }
            try transaction(db) {
                let current = try scalar(db, "PRAGMA user_version")
                if current == 2 { return }
                guard current == 0 || current == 1 else { throw ShowPickListStoreFailure.unsupportedVersion }
                if current == 0 {
                    guard try scalar(db, "SELECT COUNT(*) FROM sqlite_master") == 0 else {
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
                        """)
                }
                // Old snapshots stay byte-for-byte intact. A completed historical count
                // stays finished, and undoing an earlier check still counts as having started.
                try execute(db, """
                    ALTER TABLE lists ADD COLUMN destination_id INTEGER;
                    ALTER TABLE lists ADD COLUMN destination_name TEXT;
                    ALTER TABLE lists ADD COLUMN skipped INTEGER NOT NULL DEFAULT 0;
                    ALTER TABLE lists ADD COLUMN missing INTEGER NOT NULL DEFAULT 0;
                    ALTER TABLE lists ADD COLUMN started INTEGER NOT NULL DEFAULT 0;
                    ALTER TABLE lists ADD COLUMN finished INTEGER NOT NULL DEFAULT 0;
                    ALTER TABLE lists ADD COLUMN cursor_location INTEGER;
                    ALTER TABLE lists ADD COLUMN cursor_inventory INTEGER;
                    ALTER TABLE progress ADD COLUMN disposition TEXT NOT NULL DEFAULT 'pending';
                    UPDATE lists SET started=(picked>0 OR revision>0), finished=(picked=planned);
                    PRAGMA user_version = 2;
                    """)
            }
        } else if version != 2 { throw version > 2 ? ShowPickListStoreFailure.unsupportedVersion : ShowPickListStoreFailure.unreadable }
        return try body(db)
    }

    private func readSummary(_ query: OpaquePointer) throws -> ShowPickListSummary {
        guard let idText = sqlite3_column_text(query, 0), let id = UUID(uuidString: String(cString: idText)),
              let name = sqlite3_column_text(query, 1) else { throw ShowPickListStoreFailure.unreadable }
        var destination: CardShowInventoryLocation?
        if sqlite3_column_type(query, 7) != SQLITE_NULL || sqlite3_column_type(query, 8) != SQLITE_NULL {
            let locationID = integer(query, 7)
            guard locationID > 0, let text = sqlite3_column_text(query, 8),
                  CardShowInventoryDecoder.isValidLocationName(String(cString: text)) else { throw ShowPickListStoreFailure.unreadable }
            destination = CardShowInventoryLocation(id: locationID, name: String(cString: text))
        }
        var cursor: ShowPickListRowID?
        if sqlite3_column_type(query, 13) != SQLITE_NULL || sqlite3_column_type(query, 14) != SQLITE_NULL {
            let location = integer(query, 13), inventory = integer(query, 14)
            guard location > 0, inventory > 0 else { throw ShowPickListStoreFailure.unreadable }
            cursor = ShowPickListRowID(locationID: location, inventoryID: inventory)
        }
        let started = integer(query, 11), finished = integer(query, 12)
        let summary = ShowPickListSummary(id: id, name: String(cString: name),
            createdAt: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(query, 2)),
            targetCount: integer(query, 3), plannedQuantity: integer(query, 4), pickedQuantity: integer(query, 5),
            revision: integer(query, 6), destination: destination, skippedQuantity: integer(query, 9), missingQuantity: integer(query, 10),
            hasStarted: started == 1, isFinished: finished == 1, cursor: cursor)
        guard !summary.name.isEmpty, summary.createdAt.timeIntervalSinceReferenceDate.isFinite, summary.targetCount > 0,
              summary.plannedQuantity >= summary.targetCount, (0...summary.plannedQuantity).contains(summary.pickedQuantity),
              summary.skippedQuantity >= 0, summary.skippedQuantity <= summary.plannedQuantity - summary.pickedQuantity,
              summary.missingQuantity >= 0,
              summary.missingQuantity <= summary.plannedQuantity - summary.pickedQuantity - summary.skippedQuantity,
              summary.revision >= 0, (0...1).contains(started), (0...started).contains(finished),
              summary.hasStarted || summary.pendingQuantity == summary.plannedQuantity,
              !summary.isFinished || summary.pendingQuantity == 0, cursor == nil || (summary.hasStarted && !summary.isFinished) else { throw ShowPickListStoreFailure.unreadable }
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
