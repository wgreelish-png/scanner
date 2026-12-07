import Foundation

struct ShowInventorySource: Identifiable, Equatable, Sendable {
    enum ID: Hashable, Codable, Sendable {
        case list(UUID), website(Int), namedWebsite(ShowInventoryLocation, Int), transaction(UUID), unattributed

        var websiteLocationID: Int? {
            switch self {
            case .website(let id), .namedWebsite(_, let id): return id
            default: return nil
            }
        }

        fileprivate var sortKey: String {
            switch self {
            case .list(let id): return "list-" + id.uuidString
            case .website(let id): return "website-" + String(id)
            case .namedWebsite(let scope, let id): return "website-" + scope.rawValue + "-" + String(id)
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
        let location: ShowInventoryLocation?
        let baselineCutoff: Int?
        let reportedLots: Set<UUID>?
    }

    private struct Counts {
        var topLoaders = 0
        var binder = 0
        var total: Int { topLoaders + binder }

        subscript(_ location: ShowInventoryLocation) -> Int {
            get { location == .binder ? binder : topLoaders }
            set {
                if location == .binder { binder = newValue } else { topLoaders = newValue }
            }
        }
    }

    private struct Lot {
        let item: ShowInventoryItem
        let origin: SourceID
        let firstRecount: Int
        let fixedLocation: ShowInventoryLocation?
        let website: SourceID?
        let websiteQuantity: Int
    }

    private struct MovedMembership {
        let lots: [UUID: Counts]
        var counts = Counts()
        var byOrigin: [SourceID: Counts] = [:]

        init(lots: [UUID: Counts], origins: [UUID: SourceID]) {
            self.lots = lots
            for (id, copies) in lots {
                counts.topLoaders += copies.topLoaders
                counts.binder += copies.binder
                if let origin = origins[id] {
                    byOrigin[origin, default: Counts()].topLoaders += copies.topLoaders
                    byOrigin[origin, default: Counts()].binder += copies.binder
                }
            }
        }
    }

    private let lots: [Lot]
    private let lotPositions: [UUID: Int]
    private let recountLocations: [ShowInventoryLocation?]
    private let recountNumbers: [SourceID: Int]
    private let movedMemberships: [SourceID: MovedMembership]
    private let legacyWebsite: SourceID?
    private let sourcesByID: [SourceID: ShowInventorySource]
    let sources: [ShowInventorySource]
    private lazy var allInventory = lots.map(\.item)
    private var selectedInventory: (id: SourceID?, location: ShowInventoryLocation?, items: [ShowInventoryItem])?
    private let binderTotals: [SourceID: Int]
    private let unlocatedWebsiteCopies: Int

    init(book: ShowBudgetBook) {
        let legacySite = book.inventorySourceLocationID.map(SourceID.website)
        self.legacyWebsite = legacySite
        var options: [SourceID: ShowInventorySource] = [:]
        func register(_ id: SourceID, name: String, symbol: String, date: Date? = nil, recount: Bool = false) {
            if let prior = options[id] {
                if prior.isReplacementScan && !recount { return }
                if prior.isReplacementScan == recount, (prior.recordedAt ?? .distantPast) > (date ?? .distantPast) { return }
            }
            options[id] = .init(id: id, name: name, symbol: symbol, recordedAt: date, isReplacementScan: recount, quantity: 0)
        }
        if let legacySite { register(legacySite, name: "TCGTracking Card Show", symbol: "globe") }
        var namedSources: [UUID: SourceID] = [:]
        for event in book.inventoryReconciliations {
            if let scope = event.scope {
                let source = SourceID.namedWebsite(scope, event.sourceLocationID)
                register(source, name: scope.websiteName, symbol: "globe", date: event.recordedAt)
                namedSources[event.id] = source
            }
        }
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

        let allLots = Dictionary(uniqueKeysWithValues: book.inventory.map { ($0.id, $0) })
        // The journal records parents before their children. Copies can be
        // adopted again after moving to a different website location.
        var roots: [UUID: UUID] = [:]
        for mutation in book.costMutations where mutation.kind == .reconciliation {
            for change in mutation.changes where change.before == nil {
                let id = change.after.id
                if let parent = allLots[id]?.adoptedFromInventoryID { roots[id] = roots[parent] ?? parent }
            }
        }
        func family(of id: UUID) -> UUID { roots[id] ?? id }
        func isSplit(_ state: ShowCostStockState) -> Bool {
            state.quantity(in: .binder) > 0 && state.quantity(in: .topLoaders) > 0
        }
        var movedFamilies = Set(book.costLedgerBaseline.filter(isSplit).map { family(of: $0.id) })
        var recounts: [Recount] = []
        var firstMutation: [UUID: Int] = [:]
        for (position, mutation) in book.costMutations.enumerated() {
            for change in mutation.changes {
                let id = change.after.id
                if firstMutation[id] == nil { firstMutation[id] = position }
                if mutation.kind == .move || isSplit(change.after) { movedFamilies.insert(family(of: id)) }
            }
            guard mutation.kind == .rescan else { continue }
            let id = SourceID.list(mutation.scanSource?.listID ?? mutation.operationID)
            let report = book.rescanTagReport(in: mutation.location).flatMap { $0.rescanID == mutation.operationID ? $0 : nil }
            let reportedLots = report.map { Set($0.rows.filter { $0.stockQuantity > 0 }.map(\.inventoryID)) }
            recounts.append(.init(id: id, position: position, date: mutation.recordedAt,
                location: mutation.physicalLocation ?? mutation.scanSource?.location,
                baselineCutoff: mutation.baselineCountAtRescan, reportedLots: reportedLots))
            register(id, name: mutation.scanSource?.name ?? "Show inventory rescan", symbol: "viewfinder",
                     date: mutation.recordedAt, recount: true)
            for change in mutation.changes where change.before == nil { origins[change.after.id] = id }
        }
        recountLocations = recounts.map(\.location)
        let numbers = Dictionary(uniqueKeysWithValues: recounts.indices.map { (recounts[$0].id, $0) })
        recountNumbers = numbers
        for (child, root) in roots { origins[child] = origins[root] }
        let baseline = Dictionary(uniqueKeysWithValues: book.costLedgerBaseline.enumerated().map { ($1.id, $0) })
        var moved: [SourceID: MovedMembership] = [:]
        if !movedFamilies.isEmpty, recounts.contains(where: { $0.location != nil }) {
            let liveFamilies = Set(book.inventory.lazy.filter { $0.quantity > 0 }.map { family(of: $0.id) })
            movedFamilies.formIntersection(liveFamilies)
            let movingIDs = Set(book.inventory.lazy.filter { movedFamilies.contains(family(of: $0.id)) }.map(\.id))
            moved = Self.membershipsForMovedLots(movingIDs, recounts: recounts, book: book, items: allLots, origins: origins)
        }
        movedMemberships = moved
        let legacyOverlap = book.legacyLocalOverlapForNextImport()
        var memberships: [Lot] = []
        var totals: [SourceID: Int] = [:]
        var binderTotals: [SourceID: Int] = [:]
        var unlocatedWebsiteCopies = 0
        var allStarts = Array(repeating: Counts(), count: recounts.count)
        var fixedStarts = Array(repeating: Counts(), count: recounts.count)
        for item in book.inventory where item.quantity > 0 {
            let root = allLots[family(of: item.id)] ?? item
            let websiteCopies = item.sourceLocationID != nil ? item.quantity : min(item.quantity, legacyOverlap[item.id] ?? 0)
            let importedFrom = item.acquiredByReconciliationID.flatMap { namedSources[$0] } ?? item.sourceLocationID.map(SourceID.website)
            let site = importedFrom ?? (websiteCopies > 0 ? legacySite : nil)
            let origin = origins[root.id] ?? importedFrom ?? .unattributed
            let first = Self.firstRecount(of: root, in: recounts, baselineIndex: baseline[root.id],
                                          firstMutation: firstMutation[root.id])
            let binder = item.quantity(in: .binder)
            let currentLocation: ShowInventoryLocation = binder > 0 ? .binder : .topLoaders
            let fixed = movedFamilies.contains(root.id) ? nil : currentLocation
            memberships.append(.init(item: item, origin: origin, firstRecount: first, fixedLocation: fixed,
                                     website: site, websiteQuantity: websiteCopies))
            totals[origin, default: 0] += item.quantity
            binderTotals[origin, default: 0] += binder
            if let site, site != origin {
                totals[site, default: 0] += websiteCopies
                let knownBinder = max(0, websiteCopies - item.quantity(in: .topLoaders))
                let knownTopLoaders = max(0, websiteCopies - binder)
                binderTotals[site, default: 0] += knownBinder
                unlocatedWebsiteCopies += websiteCopies - knownBinder - knownTopLoaders
            }
            if first < recounts.count {
                allStarts[first].topLoaders += item.quantity - binder
                allStarts[first].binder += binder
                if let fixed { fixedStarts[first][fixed] += item.quantity }
                // Newly acquired recount lots are also members via their original list.
                if let ownRecount = numbers[origin], first <= ownRecount,
                   recounts[ownRecount].location == nil || recounts[ownRecount].location == fixed {
                    totals[origin, default: 0] -= item.quantity
                    binderTotals[origin, default: 0] -= binder
                }
            }
        }
        // A fixed-location lot belongs to every recount in that inventory from
        // its first eligible count onward. Two running totals cover all such lists.
        var all = Counts(), fixed = Counts()
        for (index, recount) in recounts.enumerated() {
            all.topLoaders += allStarts[index].topLoaders
            all.binder += allStarts[index].binder
            fixed.topLoaders += fixedStarts[index].topLoaders
            fixed.binder += fixedStarts[index].binder
            if let location = recount.location {
                totals[recount.id, default: 0] += fixed[location]
                if location == .binder { binderTotals[recount.id, default: 0] += fixed.binder }
            } else {
                totals[recount.id, default: 0] += all.total
                binderTotals[recount.id, default: 0] += all.binder
            }
        }
        for (sourceID, membership) in moved {
            let alreadyInOriginalList = membership.byOrigin[sourceID] ?? Counts()
            totals[sourceID, default: 0] += membership.counts.total - alreadyInOriginalList.total
            binderTotals[sourceID, default: 0] += membership.counts.binder - alreadyInOriginalList.binder
        }
        for (id, quantity) in totals { options[id]?.quantity = quantity }
        self.binderTotals = binderTotals
        self.unlocatedWebsiteCopies = unlocatedWebsiteCopies
        lots = memberships
        lotPositions = Dictionary(uniqueKeysWithValues: memberships.indices.map { (memberships[$0].item.id, $0) })
        sourcesByID = options
        sources = options.values.filter { $0.quantity > 0 }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.sortKey < $1.id.sortKey : order == .orderedAscending
        }
    }

    /// An Undo cannot cross a recount of the same inventory. Later acquisitions
    /// enter new lots. Adopted copies retain their parent's acquisition point.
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

    private struct LocationEvent {
        let position: Int
        let kind: ShowCostLedgerMutation.Kind
        let operationID: UUID
        let changes: [ShowCostStockChange]
    }

    /// Only families with a move or split allocation need individual copy
    /// tracking. Keep their adoption links and stock changes in journal order.
    private static func membershipsForMovedLots(_ ids: Set<UUID>, recounts: [Recount], book: ShowBudgetBook,
                                                 items: [UUID: ShowInventoryItem], origins: [UUID: SourceID]) -> [SourceID: MovedMembership] {
        guard !ids.isEmpty else { return [:] }
        let events = book.costMutations.enumerated().compactMap { position, mutation -> LocationEvent? in
            let changes = mutation.changes.filter { ids.contains($0.after.id) &&
                ($0.changesQuantity(in: .binder) || $0.changesQuantity(in: .topLoaders)) }
            return changes.isEmpty ? nil : LocationEvent(position: position, kind: mutation.kind,
                operationID: mutation.operationID, changes: changes)
        }
        let baseline = book.costLedgerBaseline.enumerated().filter { ids.contains($0.element.id) }
        var states: [UUID: ShowCostStockState] = [:]
        var baselineCursor = 0, cursor = 0
        var cached: [ShowInventoryLocation: (events: Int, baseline: Int, membership: MovedMembership)] = [:]
        var results: [SourceID: MovedMembership] = [:]
        for scan in recounts {
            guard let location = scan.location else { continue }
            let cutoff = scan.baselineCutoff ?? book.costLedgerBaseline.count
            while baselineCursor < baseline.count, baseline[baselineCursor].offset < cutoff {
                baselineCursor += 1
            }
            while baselineCursor > 0, baseline[baselineCursor - 1].offset >= cutoff { baselineCursor -= 1 }
            while cursor < events.count, events[cursor].position <= scan.position {
                for change in events[cursor].changes { states[change.after.id] = change.after }
                cursor += 1
            }
            // Recounts can repeat for months between two changes in these lots.
            // Reuse their immutable result even when unrelated cards were edited.
            if let prior = cached[location], prior.events == cursor, prior.baseline == baselineCursor {
                results[scan.id] = prior.membership
                continue
            }
            var members: [UUID: Counts] = [:]
            for (_, state) in baseline.prefix(baselineCursor) where states[state.id] == nil {
                let quantity = state.quantity(in: location)
                if quantity > 0 { members[state.id, default: Counts()][location] = quantity }
            }
            for state in states.values {
                let quantity = state.quantity(in: location)
                if quantity > 0 { members[state.id, default: Counts()][location] = quantity }
            }
            let surviving = survivingCount(members, events: events[cursor...], items: items)
            let membership = MovedMembership(lots: surviving, origins: origins)
            cached[location] = (cursor, baselineCursor, membership)
            results[scan.id] = membership
        }
        return results
    }

    private static func survivingCount(_ counted: [UUID: Counts], events: ArraySlice<LocationEvent>,
                                       items: [UUID: ShowInventoryItem]) -> [UUID: Counts] {
        guard !counted.isEmpty else { return [:] }
        var members = counted
        var sold: [UUID: [UUID: Counts]] = [:]
        for event in events {
            var removed: [UUID: Counts] = [:]
            for change in event.changes {
                let id = change.after.id
                guard var counts = members[id] else { continue }
                for location in ShowInventoryLocation.allCases {
                    let decrease = max(0, (change.before?.quantity(in: location) ?? 0) - change.after.quantity(in: location))
                    let taken = min(decrease, counts[location])
                    if taken > 0 {
                        removed[id, default: Counts()][location] = taken
                        counts[location] -= taken
                    }
                }
                if event.kind == .move, let moved = removed[id] {
                    counts.binder += moved.topLoaders
                    counts.topLoaders += moved.binder
                }
                members[id] = counts.total > 0 ? counts : nil
            }
            switch event.kind {
            case .record:
                if !removed.isEmpty { sold[event.operationID] = removed }
            case .undo:
                for (id, restored) in sold.removeValue(forKey: event.operationID) ?? [:] {
                    members[id, default: Counts()].topLoaders += restored.topLoaders
                    members[id, default: Counts()].binder += restored.binder
                }
            case .reconciliation:
                for change in event.changes where change.before == nil {
                    let id = change.after.id
                    guard let parent = items[id]?.adoptedFromInventoryID, var origin = removed[parent] else { continue }
                    for location in ShowInventoryLocation.allCases {
                        let inherited = min(origin[location], change.after.quantity(in: location))
                        if inherited > 0 {
                            members[id, default: Counts()][location] += inherited
                            origin[location] -= inherited
                        }
                    }
                    removed[parent] = origin
                }
            default: break
            }
        }
        return members
    }

    func origin(for lotID: UUID) -> ShowInventorySource? {
        lotPositions[lotID].flatMap { sourcesByID[lots[$0].origin] }
    }

    func source(id: SourceID) -> ShowInventorySource? { sourcesByID[id] }

    func sources(in location: ShowInventoryLocation) -> [ShowInventorySource] {
        sources.compactMap { source in
            var scoped = source
            let binder = binderTotals[source.id, default: 0]
            let uncertain = source.id == legacyWebsite ? unlocatedWebsiteCopies : 0
            scoped.quantity = location == .binder ? binder : source.quantity - binder - uncertain
            return scoped.quantity > 0 ? scoped : nil
        }
    }

    func quantity(for lotID: UUID, source: SourceID?, location: ShowInventoryLocation? = nil) -> Int {
        lotPositions[lotID].map { quantity(in: lots[$0], source: source, location: location) } ?? 0
    }

    func inventory(for source: SourceID?, location: ShowInventoryLocation? = nil) -> [ShowInventoryItem] {
        if source == nil && location == nil { return allInventory }
        if let cached = selectedInventory, cached.id == source, cached.location == location { return cached.items }
        let items = lots.compactMap { lot -> ShowInventoryItem? in
            let count = quantity(in: lot, source: source, location: location)
            guard count > 0 else { return nil }
            var item = lot.item
            if let location, let projection = item.projected(in: location) { item = projection }
            guard count < item.quantity else { return item }
            item.remainingCostCents = try? ShowCostBasisMath.consumedCost(totalCostCents: item.remainingCostCents,
                quantity: item.quantity, consumedQuantity: count)
            item.quantity = count
            let binder = location == .topLoaders ? 0 : quantity(in: lot, source: source, location: .binder)
            item.setBinderQuantity(min(binder, count))
            return item
        }
        selectedInventory = (source, location, items)
        return items
    }

    private func quantity(in lot: Lot, source: SourceID?, location: ShowInventoryLocation?) -> Int {
        let available = location.map { lot.item.quantity(in: $0) } ?? lot.item.quantity
        guard let source, source != lot.origin else { return available }
        if source == lot.website {
            guard let location else { return lot.websiteQuantity }
            // A legacy website checkpoint may cover part of a subsequently split lot.
            // Include only copies that can be placed in this physical inventory.
            return max(0, lot.websiteQuantity - lot.item.quantity(in: location.other))
        }
        guard let index = recountNumbers[source] else { return 0 }
        if let scanLocation = recountLocations[index] {
            if let fixed = lot.fixedLocation {
                return index >= lot.firstRecount && fixed == scanLocation ? available : 0
            }
            guard let copies = movedMemberships[source]?.lots[lot.item.id] else { return 0 }
            return min(available, location.map { copies[$0] } ?? copies.total)
        }
        return index >= lot.firstRecount ? available : 0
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
    var location: ShowInventoryLocation = .legacyDefault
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
    var location: ShowInventoryLocation = .legacyDefault
}

/// Replacement counts can retain existing lots. The cost ledger alone cannot
/// reconstruct their original camera row identities, order or sticker reads.
struct ShowInventoryScanSnapshot: Codable, Equatable, Sendable {
    enum MatchingPolicy: String, Codable, Sendable { case skuAware }
    let listID: UUID
    let name: String
    let game: String?
    let rows: [ShowIncomingCard]
    let printedPrices: [UUID: StickerPrice]?
    var location: ShowInventoryLocation? = nil
    var matchingPolicy: MatchingPolicy? = nil

    func validate() throws {
        let rowIDs = Set(rows.map(\.id))
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 500,
              game.map({ !$0.isEmpty && $0.count <= 100 }) ?? true,
              !rows.isEmpty, rows.count <= ShowBudgetBook.maximumInventoryItems,
              rowIDs.count == rows.count,
              rows.allSatisfy({ (1...ShowBudgetBook.maximumQuantity).contains($0.quantity) &&
                  ShowTransactionMath.validCard($0.card) && $0.costWeightCents == nil && $0.allocatedCostCents == nil &&
                  ($0.inventoryLocation == nil || $0.inventoryLocation == location) }),
              printedPrices?.allSatisfy({ rowIDs.contains($0.key) &&
                  ShowOwnedInventoryAddition.TagRead.detected($0.value).isValid }) ?? true
        else { throw ShowBudgetFailure.invalidBook }
    }

    func validateHistoricalQuantities(stock: [UUID: ShowCostStockState], lots: [UUID: ShowInventoryItem]) throws {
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
        // Very old replacement counts did not keep their original rows. The
        // source totals can recover the base count separately from later appends.
        let needsRecoveredTotals = book.costMutations.contains {
            $0.kind == .rescan && $0.finishedScan == nil && $0.scanSource == nil && $0.operationID != book.rescanTagReport(in: $0.location)?.rescanID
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
                    rowCount: addition.rows.count, tags: tags, location: addition.location)
            }
            guard mutation.kind == .rescan else { return nil }
            let snapshot = mutation.scanSource
            let sourceID = snapshot?.listID ?? mutation.operationID
            let report = book.rescanTagReport(in: mutation.location).flatMap { $0.rescanID == mutation.operationID ? $0 : nil }
            let tags = mutation.finishedScan?.tags ?? report.map(ShowInventoryFinishedTagCounts.init(report:))
            let copies = tags?.totalCopies ?? snapshot?.rows.reduce(0) { $0 + $1.quantity }
                ?? max(0, (sourceTotals[sourceID] ?? 0) - appendedCopies[sourceID, default: 0])
            return ShowInventoryFinishedScan(id: mutation.operationID, sourceID: sourceID, name: snapshot?.name ?? "Show inventory rescan",
                recordedAt: mutation.recordedAt, mode: .replace, totalCopies: copies,
                rowCount: mutation.finishedScan?.rowCount ?? snapshot?.rows.count, tags: tags, location: mutation.location)
        }
    }

    func finishedInventoryScans(in location: ShowInventoryLocation) -> [ShowInventoryFinishedScan] {
        finishedInventoryScans.filter { $0.location == location }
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
            let report = book.rescanTagReport(in: mutation.location).flatMap { $0.rescanID == mutation.operationID ? $0 : nil }
            let quantity = snapshot?.rows.reduce(0) { $0 + $1.quantity }
                ?? report?.rows.reduce(0) { $0 + $1.stockQuantity }
                ?? mutation.finishedScan?.tags.totalCopies
                ?? baselineQuantity + quantityChange
            sources[id] = ShowInventoryScanSource(id: id, name: snapshot?.name ?? "Show inventory rescan",
                game: snapshot?.game, recordedAt: mutation.recordedAt,
                quantity: quantity, isRecoveredCount: snapshot == nil, location: mutation.location)
        }
        for addition in inventoryListAdditions where addition.source == .showScan {
            let id = addition.listID
            var source = sources[id] ?? ShowInventoryScanSource(id: id, name: addition.listName, game: nil,
                recordedAt: addition.recordedAt, quantity: 0, isRecoveredCount: false, location: addition.location)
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
        if let count, count.scanSource == nil, let report = book.rescanTagReport(in: count.location), report.rescanID == count.operationID {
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
        if let report = book.rescanTagReport(in: count.location), report.rescanID == count.operationID {
            let lots = Dictionary(uniqueKeysWithValues: inventory.map { ($0.id, $0) })
            return report.rows.compactMap { row in
                lots[row.inventoryID].map { ShowIncomingCard(id: $0.id, card: $0.card,
                    quantity: row.stockQuantity) }
            }
        }
        // Older counts only recorded reconciled lots. Replay the quantities at
        // this exact operation so later sales, imports and additions stay out.
        let baseline = book.costLedgerBaseline.prefix(count.baselineCountAtRescan ?? book.costLedgerBaseline.count)
        var quantities = Dictionary(uniqueKeysWithValues: baseline.map { ($0.id, $0.quantity(in: count.location)) })
        for mutation in book.costMutations {
            for change in mutation.changes { quantities[change.after.id] = change.after.quantity(in: count.location) }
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
