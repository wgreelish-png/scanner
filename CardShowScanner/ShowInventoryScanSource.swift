import Foundation

struct ShowInventorySource: Identifiable, Equatable, Sendable {
    enum ID: Hashable, Codable, Sendable {
        case list(UUID), website(Int), transaction(UUID), unattributed

        fileprivate var sortKey: String {
            switch self {
            case .list(let id): return "list-" + id.uuidString
            case .website(let id): return "website-" + String(id)
            case .transaction(let id): return "transaction-" + id.uuidString
            case .unattributed: return "other"
            }
        }
    }

    let id: ID
    let name: String
    let symbol: String
    let recordedAt: Date?
    let isReplacementScan: Bool
    fileprivate(set) var quantity: Int
}

/// Membership in a saved list follows physical lot IDs. A website takeover
/// preserves the parent list, and a complete recount can also include that lot.
@MainActor final class ShowInventorySourceCatalog {
    typealias SourceID = ShowInventorySource.ID

    private struct Recount {
        let id: SourceID
        let position: Int
        let date: Date
        let baselineCutoff: Int?
        let reportedLots: Set<UUID>?
    }

    private struct Lot {
        let item: ShowInventoryItem
        let origin: SourceID
        let firstRecount: Int
        let websiteQuantity: Int
    }

    private let lots: [Lot]
    private let lotPositions: [UUID: Int]
    private let recountNumbers: [SourceID: Int]
    private let website: SourceID?
    private let sourcesByID: [SourceID: ShowInventorySource]
    let sources: [ShowInventorySource]
    private lazy var allInventory = lots.map(\.item)
    private var selectedInventory: (id: SourceID, items: [ShowInventoryItem])?

    init(book: ShowBudgetBook) {
        let site = book.inventorySourceLocationID.map(SourceID.website)
        website = site
        var options: [SourceID: ShowInventorySource] = [:]
        func register(_ id: SourceID, name: String, symbol: String, date: Date? = nil, recount: Bool = false) {
            if let prior = options[id] {
                if prior.isReplacementScan && !recount { return }
                if prior.isReplacementScan == recount, (prior.recordedAt ?? .distantPast) > (date ?? .distantPast) { return }
            }
            options[id] = .init(id: id, name: name, symbol: symbol, recordedAt: date, isReplacementScan: recount, quantity: 0)
        }
        if let site { register(site, name: "TCGTracking Card Show", symbol: "globe") }
        register(.unattributed, name: "Other stock", symbol: "shippingbox")
        var origins: [UUID: SourceID] = [:]
        for addition in book.inventoryListAdditions {
            let id = SourceID.list(addition.listID)
            register(id, name: addition.listName, symbol: addition.source == .showScan ? "viewfinder" : "list.bullet",
                     date: addition.recordedAt)
            for row in addition.rows { origins[row.inventoryID] = id }
        }
        for receipt in book.transactions where !receipt.incoming.isEmpty {
            let id = receipt.incomingListID.map(SourceID.list) ?? .transaction(receipt.id)
            let name = receipt.incomingListName ?? "\(receipt.kind.title) at \(receipt.showName)"
            register(id, name: name, symbol: "arrow.left.arrow.right", date: receipt.recordedAt)
            for row in receipt.incoming { origins[row.inventoryID] = id }
        }

        var lastRecounts: [SourceID: Recount] = [:]
        var firstMutation: [UUID: Int] = [:]
        for (position, mutation) in book.costMutations.enumerated() {
            for change in mutation.changes where firstMutation[change.after.id] == nil {
                firstMutation[change.after.id] = position
            }
            guard mutation.kind == .rescan else { continue }
            let id = SourceID.list(mutation.scanSource?.listID ?? mutation.operationID)
            let report = book.rescanTagReport.flatMap { $0.rescanID == mutation.operationID ? $0 : nil }
            let reportedLots = report.map { Set($0.rows.filter { $0.stockQuantity > 0 }.map(\.inventoryID)) }
            lastRecounts[id] = .init(id: id, position: position, date: mutation.recordedAt,
                                     baselineCutoff: mutation.baselineCountAtRescan, reportedLots: reportedLots)
            register(id, name: mutation.scanSource?.name ?? "Show inventory rescan", symbol: "viewfinder",
                     date: mutation.recordedAt, recount: true)
            for change in mutation.changes where change.before == nil { origins[change.after.id] = id }
        }
        let recounts = lastRecounts.values.sorted { $0.position < $1.position }
        let numbers = Dictionary(uniqueKeysWithValues: recounts.indices.map { (recounts[$0].id, $0) })
        recountNumbers = numbers
        let baseline = Dictionary(uniqueKeysWithValues: book.costLedgerBaseline.enumerated().map { ($1.id, $0) })
        let allLots = Dictionary(uniqueKeysWithValues: book.inventory.map { ($0.id, $0) })
        let legacyWebsite = book.legacyLocalOverlapForNextImport()
        var memberships: [Lot] = []
        var totals: [SourceID: Int] = [:]
        var recountStarts = Array(repeating: 0, count: recounts.count)
        for item in book.inventory where item.quantity > 0 {
            // Reconciliation creates one child per adopted parent, even when several lots share a SKU.
            let root = item.adoptedFromInventoryID.flatMap { allLots[$0] } ?? item
            let origin = origins[root.id] ?? root.sourceLocationID.map(SourceID.website) ?? .unattributed
            let websiteCopies = item.sourceLocationID == book.inventorySourceLocationID && site != nil
                ? item.quantity : min(item.quantity, legacyWebsite[item.id] ?? 0)
            let first = Self.firstRecount(of: root, in: recounts, baselineIndex: baseline[root.id],
                                          firstMutation: firstMutation[root.id])
            memberships.append(.init(item: item, origin: origin, firstRecount: first, websiteQuantity: websiteCopies))
            totals[origin, default: 0] += item.quantity
            if let site, site != origin { totals[site, default: 0] += websiteCopies }
            if first < recounts.count {
                recountStarts[first] += item.quantity
                // Newly acquired recount lots are also members via their original list.
                if let ownRecount = numbers[origin], first <= ownRecount { totals[origin, default: 0] -= item.quantity }
            }
        }
        var surviving = 0
        for (index, recount) in recounts.enumerated() {
            surviving += recountStarts[index]
            totals[recount.id, default: 0] += surviving
        }
        for (id, quantity) in totals { options[id]?.quantity = quantity }
        lots = memberships
        lotPositions = Dictionary(uniqueKeysWithValues: memberships.indices.map { (memberships[$0].item.id, $0) })
        sourcesByID = options
        sources = options.values.filter { $0.quantity > 0 }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.sortKey < $1.id.sortKey : order == .orderedAscending
        }
    }

    /// An Undo cannot cross a recount. Later stock enters new lots, except for
    /// an explicitly linked adoption. Every live copy that survived an earlier
    /// recount therefore also belonged to each subsequent completed recount.
    private static func firstRecount(of root: ShowInventoryItem, in recounts: [Recount],
                                     baselineIndex: Int?, firstMutation: Int?) -> Int {
        var low = 0, high = recounts.count
        while low < high {
            let middle = low + (high - low) / 2
            let scan = recounts[middle]
            let counted: Bool
            if let baselineIndex {
                if let cutoff = scan.baselineCutoff { counted = baselineIndex < cutoff }
                else if root.sourceInventoryID == nil { counted = true } // Migrated local lot predates the journal.
                else {
                    // An old website seed could be appended after a scan with the same timestamp.
                    counted = root.acquiredAt < scan.date || firstMutation.map { $0 <= scan.position } == true ||
                        scan.reportedLots?.contains(root.id) == true
                }
            } else {
                counted = firstMutation.map { $0 <= scan.position } == true
            }
            if counted { high = middle } else { low = middle + 1 }
        }
        return low
    }

    func origin(for lotID: UUID) -> ShowInventorySource? {
        lotPositions[lotID].flatMap { sourcesByID[lots[$0].origin] }
    }

    func source(id: SourceID) -> ShowInventorySource? { sourcesByID[id] }

    func quantity(for lotID: UUID, source: SourceID?) -> Int {
        lotPositions[lotID].map { quantity(in: lots[$0], source: source) } ?? 0
    }

    func inventory(for source: SourceID?) -> [ShowInventoryItem] {
        guard let source else { return allInventory }
        if let selectedInventory, selectedInventory.id == source { return selectedInventory.items }
        let items: [ShowInventoryItem] = lots.compactMap { lot in
            let quantity = quantity(in: lot, source: source)
            guard quantity > 0 else { return nil }
            guard quantity < lot.item.quantity else { return lot.item }
            var item = lot.item
            item.remainingCostCents = try? ShowCostBasisMath.consumedCost(totalCostCents: item.remainingCostCents,
                quantity: item.quantity, consumedQuantity: quantity)
            item.quantity = quantity
            return item
        }
        selectedInventory = (source, items)
        return items
    }

    private func quantity(in lot: Lot, source: SourceID?) -> Int {
        guard let source, source != lot.origin else { return lot.item.quantity }
        if source == website { return lot.websiteQuantity }
        if let scan = recountNumbers[source], lot.firstRecount <= scan { return lot.item.quantity }
        return 0
    }
}

/// The original list that a user can reopen from Show Inventory. Quantity is
/// the historical physical count for the source, including subsequent scans.
struct ShowInventoryScanSource: Identifiable, Equatable {
    let id: UUID
    let name: String
    var game: String?
    var recordedAt: Date
    var quantity: Int
    let isRecoveredCount: Bool
}

struct ShowInventoryFinishedTagCounts: Codable, Equatable, Sendable {
    var keep = 0
    var replace = 0
    var review = 0
    var unchecked = 0

    var totalCopies: Int { keep + replace + review + unchecked }

    init(keep: Int = 0, replace: Int = 0, review: Int = 0, unchecked: Int = 0) {
        self.keep = keep
        self.replace = replace
        self.review = review
        self.unchecked = unchecked
    }

    init(report: ShowRescanTagReport) {
        self = report.rows.reduce(into: Self()) { totals, row in totals.append(row) }
    }

    init(addition: ShowOwnedInventoryAddition) {
        self = addition.rows.reduce(into: Self()) { totals, row in
            if let result = row.tagResult { totals.append(result) }
            else { totals.unchecked += row.quantity }
        }
    }

    private mutating func append(_ row: ShowRescanTagRow) {
        keep += row.keep
        replace += row.replace
        review += row.review
        unchecked += row.uncheckedCopies ?? 0
    }

    func validate(total: Int) throws {
        let limit = ShowBudgetBook.maximumInventoryItems * ShowBudgetBook.maximumQuantity
        guard [keep, replace, review, unchecked].allSatisfy({ (0...limit).contains($0) }),
              totalCopies == total else { throw ShowBudgetFailure.invalidBook }
    }
}

/// Historical sticker counts remain immutable even when stock or print history changes.
struct ShowInventoryScanCompletion: Codable, Equatable, Sendable {
    let rowCount: Int
    let tags: ShowInventoryFinishedTagCounts

    func validate(rowCount expectedRows: Int?, copies: Int) throws {
        guard (1...ShowBudgetBook.maximumInventoryItems).contains(rowCount), rowCount <= copies,
              expectedRows.map({ $0 == rowCount }) ?? true else { throw ShowBudgetFailure.invalidBook }
        try tags.validate(total: copies)
    }
}

struct ShowInventoryFinishedScan: Identifiable, Equatable {
    enum Mode: String, Equatable { case replace, add }

    let id: UUID
    let sourceID: UUID
    let name: String
    let recordedAt: Date
    let mode: Mode
    let totalCopies: Int
    let rowCount: Int?
    let tags: ShowInventoryFinishedTagCounts?
}

/// Replacement counts can retain existing lots. The cost ledger alone cannot
/// reconstruct their original camera row identities, order or sticker reads.
struct ShowInventoryScanSnapshot: Codable, Equatable, Sendable {
    let listID: UUID
    let name: String
    let game: String?
    let rows: [ShowIncomingCard]
    let printedPrices: [UUID: StickerPrice]?

    func validate() throws {
        let rowIDs = Set(rows.map(\.id))
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 500,
              game.map({ !$0.isEmpty && $0.count <= 100 }) ?? true,
              !rows.isEmpty, rows.count <= ShowBudgetBook.maximumInventoryItems,
              rowIDs.count == rows.count,
              rows.allSatisfy({ (1...ShowBudgetBook.maximumQuantity).contains($0.quantity) &&
                  ShowTransactionMath.validCard($0.card) && $0.costWeightCents == nil && $0.allocatedCostCents == nil }),
              printedPrices?.allSatisfy({ rowIDs.contains($0.key) &&
                  ShowOwnedInventoryAddition.TagRead.detected($0.value).isValid }) ?? true
        else { throw ShowBudgetFailure.invalidBook }
    }

    func validateQuantities(stock: [UUID: ShowCostStockState], lots: [UUID: ShowInventoryItem]) throws {
        var available: [CardIdentity: Int] = [:]
        for state in stock.values where state.quantity > 0 {
            guard let lot = lots[state.id] else { throw ShowBudgetFailure.invalidBook }
            available[lot.card.showRescanIdentity, default: 0] += state.quantity
        }
        let scanned = Dictionary(grouping: rows, by: { $0.card.showRescanIdentity })
            .mapValues { $0.reduce(0) { $0 + $1.quantity } }
        guard scanned == available else { throw ShowBudgetFailure.invalidBook }
    }
}

extension ShowBudgetStore {
    var hasFinishedInventoryScans: Bool {
        isLoaded && (book.costMutations.contains { $0.kind == .rescan } ||
            inventoryListAdditions.contains { $0.source == .showScan })
    }

    var finishedInventoryScans: [ShowInventoryFinishedScan] {
        guard isLoaded else { return [] }
        let additions = inventoryListAdditions.filter { $0.source == .showScan }
        let additionsByOperation = Dictionary(uniqueKeysWithValues: additions.map { ($0.id, $0) })
        let currentReport = book.rescanTagReport
        // Very old replacement counts did not keep their original rows. The
        // source totals can recover the base count separately from later appends.
        let needsRecoveredTotals = book.costMutations.contains {
            $0.kind == .rescan && $0.finishedScan == nil && $0.scanSource == nil && $0.operationID != currentReport?.rescanID
        }
        let appendedCopies = needsRecoveredTotals ? additions.reduce(into: [UUID: Int]()) { totals, addition in
            totals[addition.listID, default: 0] += addition.rows.reduce(0) { $0 + $1.quantity }
        } : [:]
        let sourceTotals = needsRecoveredTotals
            ? Dictionary(uniqueKeysWithValues: scanSources.map { ($0.id, $0.quantity) }) : [:]
        return book.costMutations.reversed().compactMap { mutation in
            if let addition = additionsByOperation[mutation.operationID], mutation.kind == .listAddition {
                let tags = mutation.finishedScan?.tags ?? (addition.rows.contains { $0.tagRead != nil }
                    ? ShowInventoryFinishedTagCounts(addition: addition) : nil)
                return ShowInventoryFinishedScan(id: mutation.operationID, sourceID: addition.listID, name: addition.listName,
                    recordedAt: mutation.recordedAt, mode: .add, totalCopies: addition.rows.reduce(0) { $0 + $1.quantity },
                    rowCount: addition.rows.count, tags: tags)
            }
            guard mutation.kind == .rescan else { return nil }
            let snapshot = mutation.scanSource
            let sourceID = snapshot?.listID ?? mutation.operationID
            let report = currentReport.flatMap { $0.rescanID == mutation.operationID ? $0 : nil }
            let tags = mutation.finishedScan?.tags ?? report.map(ShowInventoryFinishedTagCounts.init(report:))
            let copies = tags?.totalCopies ?? snapshot?.rows.reduce(0) { $0 + $1.quantity }
                ?? max(0, (sourceTotals[sourceID] ?? 0) - appendedCopies[sourceID, default: 0])
            return ShowInventoryFinishedScan(id: mutation.operationID, sourceID: sourceID, name: snapshot?.name ?? "Show inventory rescan",
                recordedAt: mutation.recordedAt, mode: .replace, totalCopies: copies,
                rowCount: mutation.finishedScan?.rowCount ?? snapshot?.rows.count, tags: tags)
        }
    }

    func finishedInventoryScan(operationID: UUID) -> ShowInventoryFinishedScan? {
        finishedInventoryScans.first { $0.id == operationID }
    }

    var scanSources: [ShowInventoryScanSource] {
        guard isLoaded else { return [] }
        var sources: [UUID: ShowInventoryScanSource] = [:]
        // A website seed can be appended to the financial baseline after an
        // earlier physical count. Include it only from its acquisition date.
        let lots = Dictionary(uniqueKeysWithValues: inventory.map { ($0.id, $0) })
        let baseline = book.costLedgerBaseline.compactMap { state -> (Date, Int)? in
            lots[state.id].map { ($0.acquiredAt, state.quantity) }
        }.sorted { $0.0 < $1.0 }
        var baselineTotals = [0]
        for state in book.costLedgerBaseline { baselineTotals.append((baselineTotals.last ?? 0) + state.quantity) }
        var baselineIndex = 0
        var datedBaselineTotal = 0
        var quantityChange = 0
        for mutation in book.costMutations {
            while baselineIndex < baseline.count && baseline[baselineIndex].0 <= mutation.recordedAt {
                datedBaselineTotal += baseline[baselineIndex].1
                baselineIndex += 1
            }
            for change in mutation.changes { quantityChange += change.after.quantity - (change.before?.quantity ?? 0) }
            guard mutation.kind == .rescan else { continue }
            let snapshot = mutation.scanSource
            let id = snapshot?.listID ?? mutation.operationID
            let baselineQuantity = mutation.baselineCountAtRescan.map { baselineTotals[$0] } ?? datedBaselineTotal
            let report = book.rescanTagReport.flatMap { $0.rescanID == mutation.operationID ? $0 : nil }
            let quantity = snapshot?.rows.reduce(0) { $0 + $1.quantity }
                ?? report?.rows.reduce(0) { $0 + $1.stockQuantity }
                ?? baselineQuantity + quantityChange
            sources[id] = ShowInventoryScanSource(id: id, name: snapshot?.name ?? "Show inventory rescan",
                game: snapshot?.game, recordedAt: mutation.recordedAt,
                quantity: quantity, isRecoveredCount: snapshot == nil)
        }
        for addition in inventoryListAdditions where addition.source == .showScan {
            let id = addition.listID
            var source = sources[id] ?? ShowInventoryScanSource(id: id, name: addition.listName, game: nil,
                recordedAt: addition.recordedAt, quantity: 0, isRecoveredCount: false)
            source.quantity += addition.rows.reduce(0) { $0 + $1.quantity }
            source.recordedAt = max(source.recordedAt, addition.recordedAt)
            source.game = addition.rows.last?.card.identity.game ?? source.game
            sources[id] = source
        }
        return sources.values.sorted {
            $0.recordedAt == $1.recordedAt ? $0.id.uuidString < $1.id.uuidString : $0.recordedAt > $1.recordedAt
        }
    }

    func scanSourceRows(for listID: UUID) -> [ShowIncomingCard] {
        var rows = replacementScanRows(for: listID)
        for addition in inventoryListAdditions where addition.listID == listID && addition.source == .showScan {
            rows += addition.rows.map { ShowIncomingCard(id: $0.sourceRowID, card: $0.card, quantity: $0.quantity) }
        }
        return rows
    }

    func scanSourcePrices(for listID: UUID) -> [UUID: StickerPrice] {
        let count = replacementScan(for: listID)
        var prices = count?.scanSource?.printedPrices ?? [:]
        if let count, count.scanSource == nil, let report = book.rescanTagReport, report.rescanID == count.operationID {
            // A single physical copy has an unambiguous stored sticker even
            // in the older lot-based report.
            for row in report.rows where row.stockQuantity == 1 {
                if let read = row.detectedTags?.first { prices[row.inventoryID] = read.tag }
            }
        }
        for addition in inventoryListAdditions where addition.listID == listID && addition.source == .showScan {
            for row in addition.rows {
                if case let .detected(price)? = row.tagRead { prices[row.sourceRowID] = price }
            }
        }
        return prices
    }

    func replacementScanRows(for listID: UUID) -> [ShowIncomingCard] {
        guard let count = replacementScan(for: listID) else { return [] }
        if let snapshot = count.scanSource { return snapshot.rows }
        if let report = book.rescanTagReport, report.rescanID == count.operationID {
            let lots = Dictionary(uniqueKeysWithValues: inventory.map { ($0.id, $0) })
            return report.rows.compactMap { row in
                lots[row.inventoryID].map { ShowIncomingCard(id: $0.id, card: $0.card,
                    quantity: row.stockQuantity) }
            }
        }
        // Older counts only recorded reconciled lots. Replay the quantities at
        // this exact operation so later sales, imports and additions stay out.
        let baseline = book.costLedgerBaseline.prefix(count.baselineCountAtRescan ?? book.costLedgerBaseline.count)
        var quantities = Dictionary(uniqueKeysWithValues: baseline.map { ($0.id, $0.quantity) })
        for mutation in book.costMutations {
            for change in mutation.changes { quantities[change.after.id] = change.after.quantity }
            if mutation.kind == .rescan && mutation.operationID == count.operationID { break }
        }
        return inventory.compactMap { lot in
            guard count.baselineCountAtRescan != nil || lot.acquiredAt <= count.recordedAt,
                  let quantity = quantities[lot.id], quantity > 0 else { return nil }
            return ShowIncomingCard(id: lot.id, card: lot.card, quantity: quantity)
        }
    }

    private func replacementScan(for listID: UUID) -> ShowCostLedgerMutation? {
        book.costMutations.first { $0.kind == .rescan && ($0.scanSource?.listID ?? $0.operationID) == listID }
    }
}
