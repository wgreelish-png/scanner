import Foundation
import Observation

enum InventoryCheckAction: Codable, Equatable, Sendable {
    case review, sold, remove, move(ShowInventoryLocation)

    var title: String {
        switch self {
        case .review: return "Keep for Review"
        case .sold: return "Mark as Sold"
        case .remove: return "Remove from Inventory"
        case .move(let location): return "Move to \(location.title)"
        }
    }
}

enum InventoryCheckOrder: String, CaseIterable, Codable {
    case name = "Name"
    case high = "Market Price · High to Low"
    case low = "Market Price · Low to High"
    case game = "Game"
    case set = "Set & Card Number"
    case scan = "Scan / Added Order"
}

// Identify stock by its original lots, location and mutation versions. A sale
// and subsequent undo can restore a quantity without restoring the same copies.
private struct CheckStock: Codable, Hashable {
    struct Lot: Codable, Hashable {
        let id: UUID
        let quantity: Int
        let version: Int
    }
    let location: ShowInventoryLocation
    let lots: [Lot]
}

private struct CheckAnswer: Codable, Equatable {
    var counted: Int?
    var skipped = false
    var action: InventoryCheckAction = .review
}

struct InventoryCheckRow: Identifiable, Equatable {
    let id = UUID()
    let card: CardCandidate
    let lastPrinted: String?
    let source: String?
    fileprivate let stock: CheckStock
    fileprivate var answer = CheckAnswer()
    var location: ShowInventoryLocation { stock.location }
    var expected: Int { stock.lots.reduce(0) { $0 + $1.quantity } }
    var counted: Int? { answer.counted }
    var skipped: Bool { answer.skipped }
    var isUnreviewed: Bool { counted == nil && !skipped }
    var missing: Int { counted.map { expected - $0 } ?? 0 }
    var action: InventoryCheckAction { answer.action }
    var hasMultipleLots: Bool { stock.lots.count > 1 }
    var outstanding: Bool { counted == nil || (missing > 0 && action == .review) }

    fileprivate var changes: [InventoryCheckChange] {
        guard action != .review else { return [] }
        // ShowInventoryGroup already orders the original acquisition lots oldest first.
        var remaining = missing
        return stock.lots.compactMap { lot in
            guard remaining > 0 else { return nil }
            let quantity = min(lot.quantity, remaining)
            remaining -= quantity
            return InventoryCheckChange(lotID: lot.id, location: location, expected: lot.quantity,
                version: lot.version, quantity: quantity, action: action)
        }
    }
}

struct InventoryCheckTotals {
    var expected = 0, kept = 0, missing = 0, skipped = 0, unreviewed = 0
    var sold = 0, removed = 0, moved = 0
    var changing: Int { sold + removed + moved }
    var outstanding: Int { skipped + unreviewed + missing - changing }

    init(_ rows: [InventoryCheckRow]) {
        for row in rows {
            expected += row.expected
            if row.skipped { skipped += row.expected }
            if row.isUnreviewed { unreviewed += row.expected }
            kept += row.counted ?? 0
            missing += row.missing
            switch row.action {
            case .sold: sold += row.missing
            case .remove: removed += row.missing
            case .move: moved += row.missing
            case .review: break
            }
        }
    }
}

private enum InventoryCheckFailure: LocalizedError {
    case invalid, noStock, changed, storage
    var errorDescription: String? {
        switch self {
        case .invalid: return "Review the counts and destinations before continuing."
        case .noStock: return "There are no available copies in this inventory."
        case .changed: return "Stock or locations changed. Close and resume the check to review updated quantities."
        case .storage: return "Couldn’t save the inventory check. The last edit was not applied. Check the available space and try again."
        }
    }
}

/// Only the count and the identifiers needed to validate it go to disk. Card
/// details and artwork always come from the current profile's local inventory.
private struct CheckDraft: Codable {
    struct Entry: Codable {
        let stock: CheckStock
        var answer: CheckAnswer
    }
    var id = UUID()
    var started = Date()
    let locations: [ShowInventoryLocation]
    let order: InventoryCheckOrder
    var followUp = false
    var entries: [Entry] = []

    func validate() throws {
        let included = Set(locations)
        guard !entries.isEmpty, !locations.isEmpty, included.count == locations.count else {
            throw InventoryCheckFailure.invalid
        }
        var seen = Set<ShowInventorySelectionKey>()
        for entry in entries {
            let stock = entry.stock
            guard included.contains(stock.location), !stock.lots.isEmpty else { throw InventoryCheckFailure.invalid }
            var total = 0
            for lot in stock.lots {
                guard seen.insert(.init(lotID: lot.id, location: stock.location)).inserted,
                      (1...ShowBudgetBook.maximumQuantity).contains(lot.quantity), lot.version >= 0 else {
                    throw InventoryCheckFailure.invalid
                }
                total += lot.quantity
            }
            if let count = entry.answer.counted {
                guard !entry.answer.skipped, (0...total).contains(count),
                      count < total || entry.answer.action == .review else { throw InventoryCheckFailure.invalid }
            } else if entry.answer.action != .review { throw InventoryCheckFailure.invalid }
        }
    }
}

/// Swipes rewrite only the counts and chosen actions. Each checkpoint has
/// its own ID so an interrupted restart cannot attach answers to new rows.
private struct CheckProgress: Codable {
    let id: UUID
    private let counts: [Int]
    private var decisions: [Int: InventoryCheckAction] = [:]
    private static let unchecked = -1
    private static let skipped = -2

    init(id: UUID, rows: [InventoryCheckRow]) {
        self.id = id
        counts = rows.map { $0.counted ?? ($0.skipped ? Self.skipped : Self.unchecked) }
        for (index, row) in rows.enumerated() where row.action != .review { decisions[index] = row.action }
    }

    func restore(into draft: inout CheckDraft) throws {
        guard id == draft.id else { return }
        guard counts.count == draft.entries.count, decisions.keys.allSatisfy({ counts.indices.contains($0) }) else {
            throw InventoryCheckFailure.invalid
        }
        for (index, count) in counts.enumerated() {
            guard count >= Self.skipped else { throw InventoryCheckFailure.invalid }
            draft.entries[index].answer = CheckAnswer(counted: count >= 0 ? count : nil,
                skipped: count == Self.skipped, action: decisions[index] ?? .review)
        }
    }
}

@MainActor @Observable final class InventoryCheckModel {
    typealias PrintedTags = @MainActor (ShowInventoryLocation, [ShowInventoryItem]) -> [UUID: String]
    let store: ShowBudgetStore
    private let url: URL
    private var progressURL: URL { url.appendingPathExtension("progress") }
    private let availableLocations: @MainActor () -> [ShowInventoryLocation]
    private let printedTags: PrintedTags
    private var draft: CheckDraft?
    private var stockRevision = 0
    private var undoStack: [[UUID: CheckAnswer]] = []
    private(set) var rows: [InventoryCheckRow] = []
    private(set) var loadFailed = false
    var error: String?
    var notice: String?
    var locations: [ShowInventoryLocation] { availableLocations() }
    var savedDate: Date? { draft?.started }
    var savedLocations: [ShowInventoryLocation] { draft?.locations ?? [] }
    var savedEntries: Int { draft?.entries.count ?? 0 }
    var savedReviewed: Int {
        if !rows.isEmpty { return rows.filter { $0.counted != nil }.count }
        return draft?.entries.filter { $0.answer.counted != nil }.count ?? 0
    }
    var totals: InventoryCheckTotals { InventoryCheckTotals(rows) }
    var current: InventoryCheckRow? { rows.first(where: \.isUnreviewed) }
    var canUndo: Bool { !undoStack.isEmpty }
    var shows: [ShowBudgetEvent] {
        store.visibleShows.filter { $0.scheduleStatus(on: store.currentDate, calendar: store.calendar) != .scheduled }
            .sorted { ($0.endDate ?? $0.createdAt) > ($1.endDate ?? $1.createdAt) }
    }

    init(store: ShowBudgetStore, url: URL, locations: @escaping @MainActor () -> [ShowInventoryLocation],
         printedTags: @escaping PrintedTags = { _, _ in [:] }) {
        self.store = store
        self.url = url
        self.availableLocations = locations
        self.printedTags = printedTags
        reload()
    }

    static var defaultURL: URL {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        let prefix = "--show-transactions-fixture-id="
        if arguments.contains("--show-transactions-ui-fixture"),
           let arg = arguments.first(where: { $0.hasPrefix(prefix) }),
           let token = UUID(uuidString: String(arg.dropFirst(prefix.count))) {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("ShowTransactionsFixture-" + token.uuidString, isDirectory: true)
                .appendingPathComponent("inventory-check.json")
        }
        #endif
        return InventoryProfile.current.directory.appendingPathComponent("inventory-check.json")
    }

    private func read<T: Decodable>(_ type: T.Type, at file: URL) throws -> T? {
        do {
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            guard data.count <= ShowBudgetStore.maximumBytes else { throw InventoryCheckFailure.invalid }
            return try JSONDecoder().decode(type, from: data)
        } catch let failure as CocoaError where failure.code == .fileReadNoSuchFile || failure.code == .fileNoSuchFile {
            return nil
        }
    }

    func reload() {
        do {
            guard var saved = try read(CheckDraft.self, at: url) else {
                draft = nil
                loadFailed = false
                return
            }
            if let progress = try read(CheckProgress.self, at: progressURL) {
                try progress.restore(into: &saved)
            }
            try saved.validate()
            draft = saved
            loadFailed = false
            if store.isLoaded && store.hasAppliedInventoryCheck(saved.id) {
                try finishCommitted(saved)
            }
        } catch {
            loadFailed = true
        }
    }

    func start(location: ShowInventoryLocation?, order: InventoryCheckOrder) -> Bool {
        guard draft == nil, !loadFailed else { return false }
        return open(CheckDraft(locations: location.map { [$0] } ?? locations, order: order))
    }

    func resume() -> Bool {
        if !rows.isEmpty { return !loadFailed }
        guard let draft, !loadFailed else { return false }
        return open(draft)
    }

    private func open(_ saved: CheckDraft) -> Bool {
        do {
            guard store.isLoaded, !store.isSaving, !store.hasAppliedInventoryCheck(saved.id),
                  Set(saved.locations).count == saved.locations.count,
                  Set(saved.locations).isSubset(of: locations) else { throw InventoryCheckFailure.changed }
            var next = makeRows(scope: saved.locations, order: saved.order)
            let answers = Dictionary(uniqueKeysWithValues: saved.entries.map { ($0.stock, $0.answer) })
            if saved.followUp {
                let pending = Set(saved.entries.flatMap { entry in
                    entry.stock.lots.map { ShowInventorySelectionKey(lotID: $0.id, location: entry.stock.location) }
                })
                next.removeAll { row in
                    !row.stock.lots.contains { pending.contains(.init(lotID: $0.id, location: row.location)) }
                }
            }
            guard !next.isEmpty else { throw InventoryCheckFailure.noStock }
            var restored = 0
            for index in next.indices {
                guard var answer = answers[next[index].stock] else { continue }
                if case .move(let destination) = answer.action,
                   !locations.contains(destination) || destination == next[index].location {
                    answer.action = .review
                }
                next[index].answer = answer
                restored += 1
            }
            if !saved.entries.isEmpty && (restored != saved.entries.count || restored != next.count) {
                notice = "Stock changed. Counts for unchanged cards were kept. Check the updated cards again."
            }
            var checkpoint = saved
            checkpoint.id = UUID()
            checkpoint.entries = next.map { .init(stock: $0.stock, answer: $0.answer) }
            try write(checkpoint, to: url)
            draft = checkpoint
            rows = next
            stockRevision = store.book.costMutations.count
            undoStack.removeAll()
            return true
        } catch { self.error = showViewError(error); return false }
    }

    private func makeRows(scope: [ShowInventoryLocation], order: InventoryCheckOrder) -> [InventoryCheckRow] {
        var result: [InventoryCheckRow] = []
        let positions = Dictionary(uniqueKeysWithValues: store.inventory.enumerated().map { ($0.element.id, $0.offset) })
        for location in scope {
            let items = store.inventory(in: location)
            let tags = printedTags(location, items)
            let sort: ShowInventorySort
            switch order {
            case .set: sort = .setAndNumber
            case .high: sort = .marketDescending
            case .low: sort = .marketAscending
            default: sort = .nameAscending
            }
            var groups = sort.groups(items)
            if order == .game {
                groups.sort { $0.representative.card.identity.game.localizedStandardCompare($1.representative.card.identity.game) == .orderedAscending }
            } else if order == .scan {
                // Lots are appended in import/scan order. A later sale does not reorder them.
                groups.sort { left, right in
                    let a = left.lots.compactMap { positions[$0.id] }.min() ?? 0
                    let b = right.lots.compactMap { positions[$0.id] }.min() ?? 0
                    return a < b
                }
            }
            for group in groups {
                let lots = group.lots.map { item in
                    CheckStock.Lot(id: item.id, quantity: item.quantity,
                                   version: store.labelStockVersion(for: item.id, location: location).index)
                }
                let prices = Set(group.lots.compactMap { tags[$0.id] }).sorted()
                let sources = Set(group.lots.compactMap { store.inventorySource(forLotID: $0.id)?.name }).sorted()
                result.append(InventoryCheckRow(card: group.representative.recountCard,
                    lastPrinted: prices.isEmpty ? nil : prices.joined(separator: ", "),
                    source: sources.isEmpty ? nil : sources.joined(separator: " · "),
                    stock: CheckStock(location: location, lots: lots)))
            }
        }
        return result
    }

    func setCount(_ count: Int?, for id: UUID) {
        guard let row = rows.first(where: { $0.id == id }) else { return }
        if let count, !(0...row.expected).contains(count) { return }
        update([id: CheckAnswer(counted: count, skipped: count == nil)])
    }

    func revisitSkipped() {
        update(Dictionary(uniqueKeysWithValues: rows.filter(\.skipped).map { ($0.id, CheckAnswer()) }))
    }

    func decide(_ action: InventoryCheckAction, for id: UUID? = nil) {
        let targets = rows.filter { $0.missing > 0 && (id == nil || $0.id == id) }
        if case .move(let to) = action, !locations.contains(to) || targets.contains(where: { $0.location == to }) {
            error = InventoryCheckFailure.invalid.localizedDescription
            return
        }
        update(Dictionary(uniqueKeysWithValues: targets.map { row in
            var answer = row.answer
            answer.action = action
            return (row.id, answer)
        }))
    }

    func undo() {
        guard let previous = undoStack.last else { return }
        update(previous, undoing: true)
    }

    private func update(_ answers: [UUID: CheckAnswer], undoing: Bool = false) {
        guard let draft, !loadFailed, !answers.isEmpty else { return }
        var next = rows
        var previous: [UUID: CheckAnswer] = [:]
        for index in next.indices {
            let row = next[index]
            guard let answer = answers[row.id], row.answer != answer else { continue }
            previous[row.id] = row.answer
            next[index].answer = answer
        }
        guard !previous.isEmpty else { return }
        do {
            // URL resource values can remain cached after a failed save and
            // restore. Check the file currently on disk before every edit.
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw InventoryCheckFailure.storage
            }
            try write(CheckProgress(id: draft.id, rows: next), to: progressURL)
            rows = next
            error = nil
            if undoing { undoStack.removeLast() }
            else {
                undoStack.append(previous)
                if undoStack.count > 50 { undoStack.removeFirst() }
            }
        } catch { self.error = showViewError(error) }
    }

    private func write<T: Encodable>(_ saved: T, to file: URL) throws {
        do {
            let data = try JSONEncoder().encode(saved)
            guard data.count <= ShowBudgetStore.maximumBytes else { throw InventoryCheckFailure.storage }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch { throw InventoryCheckFailure.storage }
    }

    func discard() -> Bool {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let failure as CocoaError where failure.code == .fileNoSuchFile {
            // A check that has already been removed needs no cleanup.
        } catch {
            self.error = "Couldn’t close the saved check. Try again."
            return false
        }
        try? FileManager.default.removeItem(at: progressURL)
        draft = nil
        loadFailed = false
        rows = []
        undoStack = []
        return true
    }

    func apply(showID: UUID?, saleCents: Int64?) -> Bool {
        guard let draft, !loadFailed, !rows.isEmpty, store.isLoaded,
              stockRevision == store.book.costMutations.count, Set(draft.locations).isSubset(of: locations) else {
            error = InventoryCheckFailure.changed.localizedDescription
            return false
        }
        let changes = rows.flatMap(\.changes)
        if changes.isEmpty {
            guard !rows.contains(where: \.outstanding) else { return false }
            return discard()
        }
        do {
            try store.applyInventoryCheck(changes, id: draft.id, showID: showID, saleCents: saleCents, locations: locations)
        } catch {
            self.error = showViewError(error)
            return false
        }
        var completed = draft
        completed.entries = rows.map { .init(stock: $0.stock, answer: $0.answer) }
        do { try finishCommitted(completed) }
        catch {
            // The journal is authoritative. On reopening, the recorded operation
            // ID finishes cleanup without ever attempting the same sale again.
            loadFailed = true
            self.error = "Stock was updated. Close and reopen Check Inventory to recover the remaining count."
            return false
        }
        return true
    }

    private func finishCommitted(_ saved: CheckDraft) throws {
        var remaining = saved
        remaining.entries.removeAll { entry in
            guard let count = entry.answer.counted else { return false }
            return entry.answer.action != .review || count == entry.stock.lots.reduce(0) { $0 + $1.quantity }
        }
        if remaining.entries.isEmpty {
            guard discard() else { throw InventoryCheckFailure.storage }
        } else {
            remaining.id = UUID()
            remaining.followUp = true
            try write(remaining, to: url)
            draft = remaining
            rows = []
            undoStack = []
        }
    }

    var missingCSV: String {
        let columns = ["Location", "Game", "Card", "Set", "Number", "Printing", "Condition", "Language",
                       "SKU", "Expected", "Still have", "Missing", "Last printed", "Decision", "Source"]
        var lines = [columns.joined(separator: ",")]
        for row in rows where row.missing > 0 {
            let card = row.card, identity = card.identity
            let fields = [row.location.title, identity.game, card.name, card.set, card.number, identity.printing,
                          identity.condition, identity.language, ShowInventoryCSVExport.storedSKU(for: card) ?? "", String(row.expected),
                          String(row.counted ?? 0), String(row.missing), row.lastPrinted ?? "", row.action.title, row.source ?? ""]
            lines.append(fields.map(Self.safeCSV).joined(separator: ","))
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    private static func safeCSV(_ value: String) -> String {
        let first = value.unicodeScalars.first {
            !CharacterSet.whitespacesAndNewlines.contains($0) && $0.properties.generalCategory != .format
        }
        let prefixes = Set("=+-@＝＋－＠".unicodeScalars)
        return CSVExportService.escape(first.map(prefixes.contains) == true ? "'" + value : value)
    }
}
