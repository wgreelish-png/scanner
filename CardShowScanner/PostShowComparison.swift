import SwiftUI

extension ShowCountDecision {
    var resolved: Int { stillOwned + sold + misplaced }

    var summary: String {
        var parts = [String]()
        if stillOwned > 0 { parts.append("\(stillOwned) still owned") }
        if sold > 0 { parts.append("\(sold) sold") }
        if misplaced > 0 { parts.append("\(misplaced) misplaced") }
        return parts.joined(separator: " · ")
    }
}

extension ShowRescanReview {
    struct Difference: Identifiable, Equatable, Sendable {
        enum Kind: String, CaseIterable, Sendable {
            case missing = "Missing", changed = "Quantity changed", new = "New", matched = "Matched"
        }

        let id: UUID
        let card: CardCandidate
        var before = 0
        var counted = 0
        var shortages = [Row]()

        var kind: Kind {
            if counted == 0 { return .missing }
            if before == 0 { return .new }
            return before == counted ? .matched : .changed
        }

        /// The same variant may span several cost lots. A fully ambiguous
        /// scan must remain separate from both potential originals.
        static func compare(_ plan: ShowRescanMatching.Plan, rows: [ShowIncomingCard],
                            location: ShowInventoryLocation) -> [Self] {
            let matching = ShowRescanMatching(scanned: rows, inventory: plan.retained.map(\.lot))
            var positions = [ShowRescanMatching.Key: Int]()
            var result = [Self]()
            func index(id: UUID, card: CardCandidate, matchingCard: CardCandidate) -> Int {
                let key = matching.key(for: matchingCard)
                if matching.canRetain(key) {
                    if let existing = positions[key] { return existing }
                    positions[key] = result.count
                }
                result.append(Self(id: id, card: card))
                return result.count - 1
            }
            for entry in plan.retained {
                let lot = entry.lot
                let i = index(id: lot.id, card: lot.recountCard, matchingCard: lot.recountMatchingCard)
                let original = lot.quantity(in: location)
                result[i].before += original
                result[i].counted += entry.quantity
                if original > entry.quantity {
                    result[i].shortages.append(Row(id: lot.id, card: lot.recountCard, quantity: original - entry.quantity))
                }
            }
            for addition in plan.additions {
                let i = index(id: addition.id, card: addition.card, matchingCard: addition.card)
                result[i].counted += addition.quantity
            }
            return result
        }
    }

    struct Sticker: Identifiable, Equatable, Sendable {
        let id: UUID
        let card: CardCandidate
        let read: ShowMarketStickerRead?
        let unchecked: Int
        let checked: Int
        var keep: Int { read?.disposition == .keep ? 1 : 0 }
        var replace: Int { read?.disposition == .replace ? 1 : 0 }
        var inspect: Int { checked - keep - replace }

        init(row: ShowIncomingCard, check: ShowRescanTagCheck) {
            id = row.id
            card = row.card
            let observation = check.readings[row.id]
            read = ShowMarketStickerRead(reading: observation, marketPrice: row.card.marketPrice)
            checked = check.reviewsUnobservedRow(row.id) ? row.quantity : (observation == nil ? 0 : 1)
            unchecked = row.quantity - checked
        }
    }

    var stockComparison: Self {
        var comparison = self
        comparison.decisions = [:]
        comparison.stickers = []
        return comparison
    }

    var totals: ShowCountDecision {
        decisions.values.reduce(into: ShowCountDecision()) { sum, value in
            sum.stillOwned += value.stillOwned
            sum.sold += value.sold
            sum.misplaced += value.misplaced
        }
    }
    var totalAfterReplacing: Int { scanned + totals.stillOwned }
    var unclassified: Int { missing - totals.resolved }
}

private struct CountCardLabel: View {
    let card: CardCandidate

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            CardImageView(url: card.imageURL, context: .thumbnail) { phase in
                if let image = phase.image { image.resizable().scaledToFit() }
                else { RoundedRectangle(cornerRadius: 4).fill(.quaternary) }
            }.frame(width: 40, height: 56).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(card.name).font(.headline)
                Text([card.identity.game, card.set, card.number, card.identity.printing,
                      card.identity.condition, card.identity.language].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct CountDifferenceList: View {
    @Binding var review: ShowRescanReview
    let onDecision: (ShowRescanReview) throws -> Void
    @State private var search = ""
    @State private var editing: ShowRescanReview.Row?
    @State private var error: String?

    var body: some View {
        let rows = review.differences.filter { change in
            let card = change.card
            return search.isEmpty || [card.name, card.set, card.number, card.identity.game,
                                      card.identity.condition, card.identity.skuID ?? ""]
                .contains { $0.localizedCaseInsensitiveContains(search) }
        }
        let grouped = Dictionary(grouping: rows, by: \.kind)
        List {
            if rows.isEmpty { ContentUnavailableView.search(text: search) }
            if review.missing > 0 && search.isEmpty {
                Section {
                    Text("Only Still Owned keeps an unscanned copy when you replace stock. Sold and Misplaced are notes. No sale or cash is recorded.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if review.unclassified > 0 {
                        Text("\(review.unclassified) unmarked · Removed on Replace")
                            .font(.subheadline.bold()).foregroundStyle(.orange)
                    }
                }
            }
            ForEach(ShowRescanReview.Difference.Kind.allCases, id: \.self) { kind in
                if let items = grouped[kind] {
                    Section("\(kind.rawValue) · \(items.count)") {
                        ForEach(items) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                CountCardLabel(card: item.card)
                                Text("\(item.before) in stock → \(item.counted) counted")
                                    .font(.subheadline.monospacedDigit())
                                ForEach(item.shortages) { row in
                                    decisionMenu(row, multipleLots: item.shortages.count > 1)
                                }
                            }.padding(.vertical, 4)
                        }
                    }
                }
            }
        }
        .navigationTitle("Review Differences")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Card, set, number or condition")
        .sheet(item: $editing) { row in
            CountSplitView(row: row, existing: review.decisions[row.id] ?? ShowCountDecision()) { value in
                try update(row, value)
            }
        }
        .failureAlert($error)
    }

    private func decisionMenu(_ row: ShowRescanReview.Row, multipleLots: Bool) -> some View {
        let value = review.decisions[row.id] ?? ShowCountDecision()
        let label = multipleLots ? "Lot \(row.id.uuidString.prefix(6)) · " : ""
        let unmarked = row.quantity - value.resolved
        let text = [value.summary, unmarked > 0 ? "\(unmarked) unmarked" : ""].filter { !$0.isEmpty }
        return Menu {
            Button("Still Owned", systemImage: "checkmark.circle") { mark(row, .init(stillOwned: row.quantity)) }
                .accessibilityIdentifier("postShow.stillOwned")
            Button("Sold", systemImage: "bag") { mark(row, .init(sold: row.quantity)) }
                .accessibilityIdentifier("postShow.sold")
            Button("Misplaced", systemImage: "questionmark.folder") { mark(row, .init(misplaced: row.quantity)) }
                .accessibilityIdentifier("postShow.misplaced")
            if row.quantity > 1 {
                Button("Split Copies", systemImage: "slider.horizontal.3") { editing = row }
                    .accessibilityIdentifier("postShow.split")
            }
            if value.resolved > 0 {
                Button("Clear Choice", role: .destructive) { mark(row, ShowCountDecision()) }
            }
        } label: {
            HStack {
                VStack(alignment: .leading) {
                    Text(label + "\(row.quantity) missing").font(.subheadline.bold())
                    Text(text.joined(separator: " · ")).font(.caption)
                }
                Spacer()
                Image(systemName: "chevron.up.chevron.down")
            }.frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.borderless).accessibilityIdentifier("postShow.resolve." + row.id.uuidString)
    }

    private func mark(_ row: ShowRescanReview.Row, _ value: ShowCountDecision) {
        do { try update(row, value) }
        catch { self.error = error.localizedDescription }
    }

    private func update(_ row: ShowRescanReview.Row, _ value: ShowCountDecision) throws {
        var next = review
        next.decisions[row.id] = value.resolved > 0 ? value : nil
        try onDecision(next)
        review = next
    }
}

private struct CountSplitView: View {
    let row: ShowRescanReview.Row
    let save: (ShowCountDecision) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var answer: ShowCountDecision
    @State private var error: String?

    init(row: ShowRescanReview.Row, existing: ShowCountDecision, save: @escaping (ShowCountDecision) throws -> Void) {
        self.row = row
        _answer = State(initialValue: existing)
        self.save = save
    }

    var body: some View {
        NavigationStack {
            Form {
                CountCardLabel(card: row.card)
                Section {
                    amount("Still Owned", $answer.stillOwned)
                    amount("Sold", $answer.sold)
                    amount("Misplaced", $answer.misplaced)
                    Button("Clear Choices") { answer = ShowCountDecision() }
                } header: {
                    Text("\(row.quantity) missing")
                } footer: {
                    Text("\(row.quantity - answer.resolved) unmarked. Only Still Owned stays in inventory on Replace.")
                }
            }
            .navigationTitle("Split Copies").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do { try save(answer); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                }
            }.failureAlert($error)
        }
    }

    private func amount(_ label: String, _ value: Binding<Int>) -> some View {
        Stepper(value: value, in: 0...(row.quantity - answer.resolved + value.wrappedValue)) {
            LabeledContent(label, value: value.wrappedValue.formatted())
        }
    }
}

struct CountStickersLink: View {
    let stickers: [ShowRescanReview.Sticker]

    var body: some View {
        if !stickers.isEmpty {
            let keep = stickers.reduce(0) { $0 + $1.keep }
            let replace = stickers.reduce(0) { $0 + $1.replace }
            let inspect = stickers.reduce(0) { $0 + $1.inspect }
            let unchecked = stickers.reduce(0) { $0 + $1.unchecked }
            NavigationLink {
                List {
                    Section {
                        LabeledContent("Within $1 of market", value: keep.formatted())
                        LabeledContent("Needs a new tag", value: replace.formatted())
                        LabeledContent("Check by hand", value: inspect.formatted())
                        LabeledContent("Unchecked", value: unchecked.formatted())
                    } footer: {
                        Text("A missing or unreadable sticker needs a visual check. Binder pages skip sticker recognition. Review labels in Price Tags after saving stock.")
                    }
                    Section("In scan order") {
                        ForEach(stickers) { row in
                            VStack(alignment: .leading, spacing: 5) {
                                CountCardLabel(card: row.card)
                                if let read = row.read {
                                    Text("Tag \(read.sticker.displayText) · " + disposition(read))
                                        .font(.subheadline.bold())
                                }
                                if row.inspect > 0 && row.read == nil {
                                    Text("\(row.inspect) missing or unreadable").foregroundStyle(.secondary)
                                } else if row.inspect > (row.read?.disposition == .review ? 1 : 0) {
                                    Text("Check additional copies by hand").foregroundStyle(.secondary)
                                }
                                if row.unchecked > 0 { Text("\(row.unchecked) unchecked").foregroundStyle(.secondary) }
                            }
                        }
                    }
                }.navigationTitle("Price Tags")
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Price Tags", systemImage: "tag")
                    Text("\(replace) to replace · \(inspect) to check · \(unchecked) unchecked")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.accessibilityIdentifier("postShow.tags")
        }
    }

    private func disposition(_ read: ShowMarketStickerRead) -> String {
        guard let market = read.marketCents else { return "Check price" }
        let value = ShowBudgetMoney.decimal(market).formatted(.currency(code: "USD"))
        return "Market \(value) · " + (read.disposition == .keep ? "Keep" : "Replace")
    }
}

@MainActor struct CountResolutionHistoryView: View {
    let store: ShowBudgetStore
    let sourceID: UUID
    let location: ShowInventoryLocation

    var body: some View {
        if let decisions = store.book.costMutations.first(where: {
            $0.kind == .rescan && $0.location == location && $0.scanSource?.listID == sourceID
        })?.scanSource?.decisions {
            NavigationLink {
                List {
                    Text("These choices describe unscanned copies at the time of replacement. No sales or cash were recorded.")
                        .font(.footnote).foregroundStyle(.secondary)
                    ForEach(store.inventory.filter { decisions[$0.id] != nil }, id: \.id) { lot in
                        VStack(alignment: .leading) {
                            CountCardLabel(card: lot.recountCard)
                            Text(decisions[lot.id]?.summary ?? "").font(.subheadline.weight(.medium))
                        }
                    }
                }.navigationTitle("Count Decisions")
            } label: {
                Label("Count Decisions", systemImage: "checklist")
            }.accessibilityIdentifier("scanSource.decisions")
        }
    }
}
