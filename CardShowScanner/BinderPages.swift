import SwiftUI

/// One physical row on one page. A missing or deleted row leaves its pocket open.
struct BinderPosition: Codable, Hashable, Sendable {
    let pageID: UUID
    let slot: Int
    var columns: Int? = nil
    var isValid: Bool { (1...20).contains(slot) && (columns.map { (2...5).contains($0) } ?? true) }

    /// Infer gaps only from a consistent, fully located grid. Never reorder
    /// detections or infer empty pockets from a partial set of outlines.
    static func positions(for reviews: [ScanResult]) -> [Self] {
        let id = UUID()
        let sequential = reviews.indices.map { Self(pageID: id, slot: $0 + 1) }
        let quads = reviews.compactMap(\.binderOutline)
        guard reviews.count >= 3, quads.count == reviews.count,
              quads.allSatisfy({ $0.points.count == 4 && $0.fits(aspectRatio: quads[0].aspect) }) else { return sequential }
        func axis(_ key: KeyPath<CGPoint, CGFloat>) -> [Int]? {
            let measurements = quads.map { $0.points.map { $0[keyPath: key] } }
            let spans = measurements.map { ($0.max() ?? 0) - ($0.min() ?? 0) }.sorted()
            let pitch = spans[spans.count / 2]
            guard pitch > 0, spans.allSatisfy({ (0.65...1.5).contains($0 / pitch) }) else { return nil }
            let centers = measurements.map { $0.reduce(0, +) / 4 }
            var anchors = [CGFloat]()
            for center in centers.sorted() {
                if let last = anchors.last {
                    let distance = (center - last) / pitch
                    if distance <= 0.42 { continue }
                    guard (0.75...1.65).contains(distance) else { return nil }
                }
                anchors.append(center)
            }
            return centers.map { center in anchors.firstIndex { abs(center - $0) <= pitch * 0.42 } ?? -1 }
        }
        guard let x = axis(\.x), let y = axis(\.y), !x.contains(-1), !y.contains(-1),
              let right = x.max(), (1...4).contains(right), (y.max() ?? 0) > 0 else { return sequential }
        let slots = zip(x, y).map { $1 * (right + 1) + $0 + 1 }
        guard slots == slots.sorted(), Set(slots).count == slots.count, (slots.last ?? 0) <= 20 else { return sequential }
        return slots.map { Self(pageID: id, slot: $0, columns: right + 1) }
    }
}

/// Reserve a new pocket without taking the current recognition's place. Inserting
/// before an occupied pocket moves the contiguous run up to the next empty one.
struct BinderPlacement: Identifiable, Equatable, Sendable {
    let position: BinderPosition
    let firstFree: Int
    let date: Date
    var id: BinderPosition { position }

    init(position: BinderPosition, date: Date) {
        self.position = position
        self.firstFree = position.slot
        self.date = date
    }

    init?(pageID: UUID, slot: Int, dates: [Int: Date], before: Date?, after: Date?, columns: Int? = nil) {
        guard (1...20).contains(slot), let free = (slot...20).first(where: { dates[$0] == nil }) else { return nil }
        let lower = dates.filter { $0.key < slot }.values.max() ?? before
        let upper = dates.filter { $0.key >= slot }.values.min() ?? after
        let date: Date
        if let lower, let upper {
            guard upper.timeIntervalSince(lower) > 0.000002 else { return nil }
            date = lower.addingTimeInterval(upper.timeIntervalSince(lower) / 2)
        } else if let lower {
            date = lower.addingTimeInterval(0.001)
        } else if let upper {
            date = upper.addingTimeInterval(-0.001)
        } else { return nil }
        self.position = BinderPosition(pageID: pageID, slot: slot, columns: columns)
        self.firstFree = free
        self.date = date
    }

    func shifted(_ slot: Int) -> Int {
        (position.slot..<firstFree).contains(slot) ? slot + 1 : slot
    }

    @MainActor func save(in list: CardList, operation: () throws -> Void) throws {
        guard position.isValid else { throw BatchFailure.unavailable }
        var originals: [(InventoryCard, Int)] = []
        for row in list.cards where row.binderPageID == position.pageID {
            guard let slot = row.binderSlot, slot != firstFree,
                  (slot < position.slot ? row.addedAt < date : row.addedAt > date) else {
                throw BatchFailure.unavailable
            }
            if shifted(slot) != slot { originals.append((row, slot)) }
        }
        for (row, slot) in originals { row.binderSlot = shifted(slot) }
        do { try operation() }
        catch {
            for (row, slot) in originals { row.binderSlot = slot }
            throw error
        }
    }
}

struct SavedBinderPage: Identifiable {
    let id: UUID
    let slots: [Int: ShowIncomingCard]

    static func pages(in rows: [ShowIncomingCard]) -> [Self] {
        var ids: [UUID] = []
        var map: [UUID: [Int: ShowIncomingCard]] = [:]
        for row in rows {
            guard let position = row.binderPosition, position.isValid else { continue }
            if map[position.pageID] == nil { ids.append(position.pageID) }
            map[position.pageID, default: [:]][position.slot] = row
        }
        return ids.map { Self(id: $0, slots: map[$0] ?? [:]) }
    }

    @MainActor static func rows(in list: CardList) -> [ShowIncomingCard] {
        list.orderedCards.compactMap { item in
            guard let position = item.binderPosition else { return nil }
            return ShowIncomingCard(id: item.id, card: item.snapshot, quantity: item.quantity,
                                    inventoryLocation: item.inventoryLocation, binderPosition: position)
        }
    }

    @MainActor func placement(at slot: Int, in list: CardList, since start: Date? = nil) -> BinderPlacement? {
        let ordered = list.orderedCards
        guard let first = ordered.firstIndex(where: { $0.binderPageID == id }),
              let last = ordered.lastIndex(where: { $0.binderPageID == id }) else { return nil }
        var dates = [Int: Date]()
        for item in ordered[first...last] {
            guard item.binderPageID == id, let index = item.binderSlot, dates[index] == nil else { return nil }
            dates[index] = item.addedAt
        }
        return BinderPlacement(pageID: id, slot: slot, dates: dates, before: [ordered[..<first].last?.addedAt, start].compactMap { $0 }.max(),
                               after: ordered.dropFirst(last + 1).first?.addedAt, columns: ordered[first].binderColumns)
    }

    // Check marks are reminders for this seller. No prices, photos or names go into defaults.
    func checked(in defaults: UserDefaults) -> Set<UUID> {
        let keys = defaults.stringArray(forKey: checkKey) ?? []
        return Set(keys.compactMap(UUID.init(uuidString:))).intersection(slots.values.map(\.id))
    }

    func saveChecks(_ ids: Set<UUID>, in defaults: UserDefaults) {
        let checked = ids.intersection(slots.values.map(\.id))
        if checked.isEmpty { defaults.removeObject(forKey: checkKey) }
        else { defaults.set(checked.map(\.uuidString), forKey: checkKey) }
    }

    private var checkKey: String { "binder.checked." + id.uuidString }
}

/// Both the live picker and saved pages use the same numbered reading order.
struct BinderInsertionMenu: View {
    let names: [Int: String]
    let select: (Int) -> Void

    var body: some View {
        if names.count < 20 {
            Menu {
                Section("Choose the missed pocket") {
                    ForEach(1...min(20, (names.keys.max() ?? 0) + 1), id: \.self) { slot in
                        if (slot...20).contains(where: { names[$0] == nil }) {
                            Button(title(slot)) { select(slot) }
                                .accessibilityIdentifier("binder.insert.\(slot)")
                        }
                    }
                }
            } label: {
                Label("Add Missed Card", systemImage: "plus.circle")
                    .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
            }.accessibilityIdentifier("binder.insert")
        }
    }

    private func title(_ slot: Int) -> String {
        if let name = names[slot] { return "\(slot) · Before \(name)" }
        return slot > (names.keys.max() ?? 0) ? "\(slot) · After last card" : "\(slot) · Empty pocket"
    }
}
