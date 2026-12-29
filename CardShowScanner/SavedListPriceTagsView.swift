import SwiftUI
import SwiftData

enum SavedListLabelSource: Equatable {
    case inventory(ShowInventorySource.ID)
    case standalone

    @MainActor static func forList(_ list: CardList, store: ShowBudgetStore) -> Self? {
        guard store.isLoaded, LeftoverStockStore.shared.active?.countListIDs.contains(list.id) != true else { return nil }
        if list.isCardShowInventory {
            guard let link = list.cardShowInventory else { return nil }
            if let location = link.websiteLocation {
                guard store.inventorySourceLocationID(in: location) == link.locationID else { return nil }
                return .inventory(.namedWebsite(location, link.locationID))
            }
            guard store.inventorySourceLocationID == link.locationID else { return nil }
            return .inventory(.website(link.locationID))
        }
        if store.inventorySource(id: .list(list.id)) != nil {
            return .inventory(.list(list.id))
        }
        guard !list.cards.isEmpty, list.transactionOutcomeData == nil || list.outcomeRecord?.kind == .nothingHappened else {
            return nil
        }
        return .standalone
    }
}

/// A personal list can supply standalone stickers before any inventory acquisition is recorded.
@MainActor struct SavedListPriceTagsView: View {
    let list: CardList
    let store: ShowBudgetStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var queue = LabelPrintQueue.shared
    @State private var printer = NiimbotPrinter.shared
    @State private var paper = LabelPaperPreferences.shared
    @State private var style: InventoryLabelStyle = .priceOnly
    @State private var printing = LabelDirectPrintController()
    @State private var rows: [Row] = []
    @State private var loaded = false
    @State private var search = ""
    @State private var previewID: UUID?
    @State private var showingQueue = false
    @State private var preparation: Task<Void, Never>?
    @State private var error: String?

    private struct Row: Identifiable {
        let card: CardCandidate
        let quantity: Int
        var selected: Bool
        var draft: InventoryLabelDraft
        var id: UUID { draft.id }
    }

    private var selectedCount: Int {
        rows.reduce(0) { $0 + ($1.selected ? $1.draft.copies : 0) }
    }

    private var canPrepare: Bool {
        (1...LabelPrintQueue.maximumLabels).contains(selectedCount) && preparation == nil && queue.canPrepareNewBatch &&
            !printing.isBusy && !printer.isReadingRoll
    }

    private var matchingIndices: [Int] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return rows.indices.filter { index in
            let card = rows[index].card
            return query.isEmpty || [card.name, card.set, card.number, card.identity.printing, card.identity.language, card.identity.condition]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var body: some View {
        let matches = matchingIndices
        return List {
            Section {
                Text(list.name).font(.headline)
                Text("Print in scan order using list prices. Show inventory stays unchanged.")
                    .font(.footnote).foregroundStyle(.secondary)
                Picker("Style", selection: $style) {
                    ForEach(InventoryLabelStyle.allCases) { value in Text(value.title).tag(value) }
                }.pickerStyle(.menu)
                    .accessibilityValue(style.title)
                    .accessibilityIdentifier("savedListTags.style")
                Picker("Physical paper", selection: Binding(get: { paper.size }, set: { paper.select($0) })) {
                    ForEach(paper.availableSizes) { size in Text(size.title).tag(size) }
                }.disabled(paper.detectedProduct != nil)
                if style == .priceOnly {
                    LabelPricePositionPicker(selection: Binding(get: { paper.pricePosition }, set: { paper.selectPricePosition($0) }),
                        identifier: "savedListTags.pricePosition")
                }
                if let first = rows.first(where: { $0.selected }), previewID == nil {
                    InventoryLabelPreview(draft: configured(first.draft))
                        .frame(maxHeight: 112)
                }
            }
            LabelQueueNotice(queue: queue, identifier: "savedListTags.reviewQueue") { showingQueue = true }
            LabelEditorPrinterStatus(controller: printing, printer: printer)
            Section {
                HStack {
                    Button(search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Select All" : "Select Results") {
                        var updated = rows
                        for index in matches { updated[index].selected = true }
                        rows = updated
                    }.buttonStyle(.borderless).disabled(matches.isEmpty)
                        .accessibilityIdentifier("savedListTags.selectResults")
                    Spacer()
                    Button("Clear Selection") {
                        var updated = rows
                        for index in updated.indices { updated[index].selected = false }
                        rows = updated
                    }.buttonStyle(.borderless).disabled(selectedCount == 0)
                        .accessibilityIdentifier("savedListTags.clearSelection")
                }
                if matches.isEmpty && !search.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
                ForEach(matches, id: \.self) { index in rowEditor($rows[index]) }
            } header: {
                Text("Cards in this list")
            } footer: {
                Text("Select up to \(LabelPrintQueue.maximumLabels) labels per batch and up to \(InventoryLabelDraft.maximumCopies) copies per card entry. A blank price leaves room to write one in.")
            }
        }
        .disabled(preparation != nil || printing.isBusy)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Name, set, or card number")
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("List Price Tags").navigationBarTitleDisplayMode(.inline)
        .quickFeedback(.labels, screen: "List Price Tags")
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 6) {
                if preparation != nil { ProgressView("Preparing labels…") }
                Text("\(selectedCount.formatted()) \(selectedCount == 1 ? "label" : "labels")")
                    .accessibilityIdentifier("savedListTags.count")
                if selectedCount > LabelPrintQueue.maximumLabels {
                    Text("Select \(selectedCount - LabelPrintQueue.maximumLabels) fewer copies for this batch.")
                        .font(.footnote).foregroundStyle(.orange)
                }
                HStack {
                    Button("Review Queue") { prepare(directPrint: false) }
                        .buttonStyle(.bordered).disabled(!canPrepare)
                        .accessibilityIdentifier("savedListTags.prepare")
                    Button(selectedCount == 1 ? "Print 1 Label" : "Print \(selectedCount) Labels") { prepare(directPrint: true) }
                        .buttonStyle(.borderedProminent).disabled(!canPrepare || !printing.printerReady(printer))
                        .accessibilityIdentifier("savedListTags.print")
                }.controlSize(.large)
            }.frame(maxWidth: .infinity).padding(10).background(.bar)
        }
        .navigationDestination(isPresented: $showingQueue) {
            LabelPrintQueueView(onPrintingCompleted: { showingQueue = false })
        }
        .onAppear {
            if !loaded { loadList() }
            if !printing.usesFixturePrinter { printer.startPriceTagsConnection() }
        }
        .onDisappear { preparation?.cancel() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { preparation?.cancel() }
        }
        .modifier(LabelDirectPrintPresentation(controller: printing, queue: queue, printer: printer,
            onSuccess: { dismiss() }, onReview: { showingQueue = true }))
        .failureAlert($error)
    }

    private func rowEditor(_ input: Binding<Row>) -> some View {
        let row = input.wrappedValue
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.card.name).font(.headline)
                        .accessibilityIdentifier("savedListTags.card." + row.id.uuidString)
                    Text([row.card.identity.game, row.card.set, row.card.number, row.card.identity.printing,
                          row.card.identity.condition, row.card.identity.language].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Include \(row.card.name)", isOn: input.selected).labelsHidden()
            }
            if row.quantity > InventoryLabelDraft.maximumCopies {
                Text("\(row.quantity.formatted()) copies in the list. Select up to \(InventoryLabelDraft.maximumCopies) for this batch.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if row.selected {
                HStack {
                    Text(row.draft.priceDescription).font(.subheadline)
                    Spacer()
                    Button(previewID == row.id ? "Hide Details" : "Edit & Preview") {
                        previewID = previewID == row.id ? nil : row.id
                    }.buttonStyle(.borderless)
                }
                if row.quantity > 1 {
                    Stepper("Copies: \(row.draft.copies) of \(row.quantity)", value: input.draft.copies,
                            in: 1...min(row.quantity, InventoryLabelDraft.maximumCopies))
                }
                if previewID == row.id {
                    Toggle("2 for $1", isOn: input.draft.isBulk)
                    if !row.draft.isBulk {
                        TextField("Whole-dollar price or blank", text: input.draft.askingPriceText)
                            .keyboardType(.decimalPad).textFieldStyle(.roundedBorder)
                    }
                    InventoryLabelPreview(draft: configured(row.draft))
                }
            }
        }.padding(.vertical, 4)
    }

    private func loadList() {
        let cards = list.orderedCards.filter { $0.quantity > 0 }
        let selectAll = cards.allSatisfy { $0.quantity <= InventoryLabelDraft.maximumCopies } &&
            list.quantity <= LabelPrintQueue.maximumLabels
        let preferences = TagApprovalStore.shared.preferences
        rows = cards.map { row in
            let card = row.snapshot
            var draft = InventoryLabelDraft(savedRowID: row.id, card: card, preferences: preferences)
            draft.copies = min(row.quantity, InventoryLabelDraft.maximumCopies)
            return Row(card: card, quantity: row.quantity, selected: selectAll, draft: draft)
        }
        loaded = true
    }

    private func configured(_ draft: InventoryLabelDraft) -> InventoryLabelDraft {
        var result = draft
        result.style = style
        result.paperSize = paper.size
        result.pricePosition = paper.pricePosition
        return result
    }

    private func prepare(directPrint: Bool) {
        guard canPrepare, !directPrint || printing.printerReady(printer) else { return }
        let selected = rows.filter(\.selected)
        let drafts = selected.map { configured($0.draft) }
        let previousQueue = queue.entries
        preparation = Task {
            defer { preparation = nil }
            do {
                var entries: [LabelQueueEntry] = []
                for draft in drafts {
                    try Task.checkCancellation()
                    let raster = try InventoryLabelRenderer.renderRaster(draft)
                    for copy in 1...draft.copies {
                        entries.append(try LabelQueueEntry(savedListDraft: draft, raster: raster, copyNumber: copy))
                    }
                    await Task.yield()
                }
                try Task.checkCancellation()
                guard let context = list.modelContext,
                      !context.deletedModelsArray.contains(where: { ObjectIdentifier($0) == ObjectIdentifier(list) }),
                      SavedListLabelSource.forList(list, store: store) == .standalone else {
                    error = "This list is no longer available for standalone labels. Open its current Price Tags action."
                    return
                }
                let current = Dictionary(uniqueKeysWithValues: list.cards.map { ($0.id, $0) })
                guard selected.allSatisfy({ row in
                          guard let live = current[row.id] else { return false }
                          return live.quantity >= row.draft.copies && live.snapshot == row.card
                      }), drafts.first?.paperSize == paper.size, drafts.first?.pricePosition == paper.pricePosition,
                      !printer.isReadingRoll else {
                    error = "The list or paper changed. Reopen List Price Tags and review the current copies."
                    return
                }
                guard queue.entries == previousQueue else {
                    error = "The print queue changed. Check the saved labels and try again."
                    return
                }
                try queue.replaceForNewBatch(with: LabelPrintOrder.scanOrder.prepare(entries))
                if directPrint && printing.printerReady(printer), printing.start(queue: queue, printer: printer) { return }
                showingQueue = true
            } catch is CancellationError {
                return
            } catch { self.error = error.localizedDescription }
        }
    }
}
