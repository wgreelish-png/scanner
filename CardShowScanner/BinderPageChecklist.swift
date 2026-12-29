import SwiftUI

@MainActor struct BinderPagesLink: View {
    let rows: [ShowIncomingCard]
    let sourceID: UUID?

    var body: some View {
        if rows.contains(where: { $0.binderPosition?.isValid == true }) {
            NavigationLink {
                BinderPageChecklist(rows: rows).id(sourceID)
            } label: {
                Label("Binder Pages", systemImage: "square.grid.3x3")
            }.accessibilityIdentifier("binder.pages")
        }
    }
}

/// Positions belong to the scan. Checkmarks belong to the seller and follow
/// the saved card row if an insertion shifts it to another pocket.
@MainActor struct BinderPageChecklist: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var defaults = InventoryProfile.current.defaults
    @State private var selectedPage: UUID?
    @State private var marked: [UUID: Set<UUID>] = [:]
    @State private var layout: [UUID: Int] = [:]
    @State private var highlightUnchecked = false
    @State private var confirmReset = false
    @State private var insertionError: String?

    private let pages: [SavedBinderPage]
    private let onInsert: ((BinderPlacement) -> Void)?
    private let list: CardList?
    private let session: ScanSession?

    init(rows: [ShowIncomingCard], onInsert: ((BinderPlacement) -> Void)? = nil, list: CardList? = nil, session: ScanSession? = nil) {
        let saved = SavedBinderPage.pages(in: rows)
        pages = saved
        // The scanner shortcut returns to the most recent photo. A finished
        // list opens at the front of the binder for a physical check.
        _selectedPage = State(initialValue: onInsert == nil ? nil : saved.last?.id)
        self.onInsert = onInsert
        self.list = list
        self.session = session
    }

    var body: some View {
        Group {
            if pages.isEmpty {
                ContentUnavailableView("No saved pages", systemImage: "square.grid.3x3",
                    description: Text("Save a card from a binder page to start a checklist."))
            } else {
                let index = pages.firstIndex { $0.id == selectedPage } ?? 0
                let page = pages[index]
                let checks = marked[page.id]?.intersection(page.slots.values.map(\.id)) ?? page.checked(in: defaults)
                let columns = columnCount(for: page)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if typeSize.isAccessibilitySize {
                            navigation(index: index, page: page, columns: columns)
                            progress(checked: checks.count, total: page.slots.count)
                        }
                        controls(for: page)
                        pockets(on: page, checks: checks, columns: columns)
                        Text("Tap a card to check or uncheck it. Checkmarks stay on this device and leave stock and sales unchanged.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }.padding(.horizontal).padding(.bottom)
                }
                .safeAreaInset(edge: .top, spacing: 0) {
                    if !typeSize.isAccessibilitySize {
                        VStack(spacing: 4) {
                            navigation(index: index, page: page, columns: columns)
                            progress(checked: checks.count, total: page.slots.count)
                        }
                        .padding(.horizontal).padding(.bottom, 8).background(.bar)
                    }
                }
                .id(page.id)
                .confirmationDialog("Clear checkmarks for a new show?", isPresented: $confirmReset,
                                    titleVisibility: .visible) {
                    Button("Clear This Page", role: .destructive) { reset([page]) }
                        .accessibilityIdentifier("binder.reset.confirm")
                    if pages.count > 1 {
                        Button("Clear All \(pages.count) Pages", role: .destructive) { reset(pages) }
                            .accessibilityIdentifier("binder.reset.all")
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { Text("Saved cards, pocket positions and inventory stay unchanged.") }
            }
        }
        .accessibilityIdentifier("binder.checklist")
        .navigationTitle("Binder Pages")
        .navigationBarTitleDisplayMode(.inline)
        .failureAlert($insertionError)
    }

    private func navigation(index: Int, page: SavedBinderPage, columns: Int) -> some View {
        HStack(spacing: 4) {
            Button { if index > 0 { selectedPage = pages[index - 1].id } } label: {
                Image(systemName: "chevron.left").frame(minWidth: 44, minHeight: 44)
            }.disabled(index == 0).accessibilityLabel("Previous page").accessibilityIdentifier("binder.previous")
            Menu {
                ForEach(pages.indices, id: \.self) { choice in
                    Button { selectedPage = pages[choice].id } label: {
                        if choice == index { Label("Page \(choice + 1)", systemImage: "checkmark") }
                        else { Text("Page \(choice + 1)") }
                    }.accessibilityIdentifier("binder.page.\(choice + 1)")
                }
            } label: {
                HStack(spacing: 6) {
                    Text("Page \(index + 1) of \(pages.count)").font(.headline.monospacedDigit())
                    if pages.count > 1 { Image(systemName: "chevron.down").font(.caption) }
                }.frame(maxWidth: .infinity, minHeight: 44)
            }.disabled(pages.count == 1).accessibilityIdentifier("binder.page")
            Button { if index + 1 < pages.count { selectedPage = pages[index + 1].id } } label: {
                Image(systemName: "chevron.right").frame(minWidth: 44, minHeight: 44)
            }.disabled(index == pages.count - 1).accessibilityLabel("Next page").accessibilityIdentifier("binder.next")
            Menu {
                Picker("Columns", selection: Binding(get: { columns }, set: { value in
                    defaults.set(value, forKey: layoutKey(page))
                    layout[page.id] = value
                })) {
                    ForEach(2...5, id: \.self) { count in
                        Text("\(count) columns").tag(count)
                    }
                }.pickerStyle(.inline)
                Button("Reset Checkmarks", systemImage: "arrow.counterclockwise", role: .destructive) {
                    confirmReset = true
                }.accessibilityIdentifier("binder.reset")
            } label: {
                Image(systemName: "slider.horizontal.3").frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("Page options")
            .accessibilityValue("\(columns) columns")
            .accessibilityIdentifier("binder.columns")
        }.buttonStyle(.plain)
    }

    private func progress(checked: Int, total: Int) -> some View {
        ProgressView(value: Double(checked), total: Double(total)) {
            Label("\(checked) of \(total) checked", systemImage: checked == total ? "checkmark.circle.fill" : "checklist")
                .font(.subheadline.weight(.semibold)).monospacedDigit()
        }
        .tint(checked == total ? Color.green : Color.accentColor)
        .accessibilityValue("\(total - checked) unchecked")
        .accessibilityIdentifier("binder.progress")
    }

    private func controls(for page: SavedBinderPage) -> some View {
        let stack = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        return stack {
            Toggle(isOn: $highlightUnchecked) {
                Label("Highlight unchecked", systemImage: "circle.dashed")
                    .font(.subheadline.weight(.medium))
            }
            .toggleStyle(.button).accessibilityIdentifier("binder.unchecked")
            if let onInsert, let list, let session, session.isActive,
               !list.cards.contains(where: { $0.binderPageID == page.id && $0.addedAt < session.startedAt }) {
                Spacer(minLength: 0)
                BinderInsertionMenu(names: page.slots.mapValues { $0.card.name }) { slot in
                    if let game = page.slots.values.first?.card.identity.game, session.game != game {
                        insertionError = "Switch the scanner game to " + game + " before adding a card to this page."
                        return
                    }
                    guard let placement = page.placement(at: slot, in: list, since: session.startedAt) else {
                        insertionError = "This pocket can’t be inserted here. Reopen the page and choose an available pocket."
                        return
                    }
                    onInsert(placement)
                }
            }
        }
    }

    private func pockets(on page: SavedBinderPage, checks: Set<UUID>, columns: Int) -> some View {
        let last = page.slots.keys.max() ?? 1
        let count = min(20, ((last + columns - 1) / columns) * columns)
        let item = GridItem(.flexible(minimum: 44), spacing: 8, alignment: .top)
        return LazyVGrid(columns: Array(repeating: item, count: typeSize.isAccessibilitySize ? 1 : columns), spacing: 12) {
            ForEach(1...count, id: \.self) { slot in
                if let row = page.slots[slot] {
                    BinderCardButton(row: row, slot: slot, checked: checks.contains(row.id), highlight: highlightUnchecked) {
                        var updated = page.checked(in: defaults)
                        if !updated.insert(row.id).inserted { updated.remove(row.id) }
                        page.saveChecks(updated, in: defaults)
                        marked[page.id] = updated
                    }
                } else {
                    emptyPocket(slot)
                }
            }
        }
    }

    @ViewBuilder private func emptyPocket(_ slot: Int) -> some View {
        Group {
            if typeSize.isAccessibilitySize {
                Text("Pocket \(slot) · Empty").frame(maxWidth: .infinity, alignment: .leading)
            } else {
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    .aspectRatio(1 / 1.4, contentMode: .fit)
                    .overlay { Text("\(slot)").font(.headline.monospacedDigit()) }
            }
        }
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Pocket \(slot), empty")
        .accessibilityIdentifier("binder.empty.\(slot)")
    }

    private func layoutKey(_ page: SavedBinderPage) -> String { "binder.columns." + page.id.uuidString }

    private func columnCount(for page: SavedBinderPage) -> Int {
        let stored = layout[page.id] ?? defaults.integer(forKey: layoutKey(page))
        if (2...5).contains(stored) { return stored }
        let inferred = Set(page.slots.values.compactMap { $0.binderPosition?.columns })
        if inferred.count == 1, let count = inferred.first { return count }
        let slots = page.slots.keys.max() ?? 1
        return slots > 16 ? 5 : slots > 9 ? 4 : 3
    }

    private func reset(_ selection: [SavedBinderPage]) {
        for page in selection {
            page.saveChecks([], in: defaults)
            marked.removeValue(forKey: page.id)
        }
    }
}

@MainActor private struct BinderCardButton: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let row: ShowIncomingCard
    let slot: Int
    let checked: Bool
    let highlight: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            if typeSize.isAccessibilitySize {
                HStack(alignment: .top) {
                    artwork.frame(width: 72)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Pocket \(slot)").font(.headline)
                        Text(row.card.name)
                        Text(details).font(.subheadline).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(spacing: 4) {
                    artwork
                    Text(row.card.name).font(.caption.weight(.medium)).lineLimit(2)
                    Text(summary).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Pocket \(slot), \(row.card.name), \(details)")
        .accessibilityValue(checked ? "Checked" : "Unchecked")
        .accessibilityHint(checked ? "Uncheck this card" : "Check this card")
        .accessibilityAddTraits(checked ? .isSelected : [])
        .accessibilityIdentifier("binder.slot.\(slot)")
    }

    private var artwork: some View {
        Color.clear.aspectRatio(1 / 1.4, contentMode: .fit)
            .overlay {
                GeometryReader { size in
                    ShowInventoryArtwork(card: row.card, width: size.size.width, context: .thumbnail)
                        .opacity(checked ? (highlight ? 0.18 : 0.65) : 1)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(checked ? Color.green : Color.accentColor, lineWidth: checked || highlight ? 3 : 0)
            }
            .overlay(alignment: .topLeading) {
                Text("\(slot)").font(.caption.bold().monospacedDigit())
                    .foregroundStyle(.white).padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.black.opacity(0.88), in: Capsule()).padding(3)
            }
            .overlay {
                if checked {
                    Image(systemName: "checkmark.circle.fill").font(.title)
                        .symbolRenderingMode(.palette).foregroundStyle(.white, .green)
                        .background(.black.opacity(0.4), in: Circle())
                }
            }
            .contentShape(Rectangle())
    }

    private var quantity: String { row.quantity > 1 ? "×\(row.quantity)" : "" }
    private var summary: String {
        [InventoryLabelDraft.shortCondition(row.card.identity.condition), quantity, row.card.number]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }
    private var details: String {
        [row.card.set, row.card.number, row.card.identity.printing, row.card.identity.condition, quantity]
            .filter { !$0.isEmpty }.joined(separator: ", ")
    }
}
