import SwiftUI
import SwiftData
import CryptoKit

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

/// The physical copy position belongs to the original list row, even when
/// only a subset of a large row is printed in this batch.
struct SavedListLabelProof: Codable, Equatable, Sendable {
    let identity: Data
    let position: Int

    init(card: CardCandidate, position: Int) {
        identity = Self.identity(for: card)
        self.position = position
    }

    static func identity(for card: CardCandidate) -> Data {
        let id = card.identity
        // A refreshed quote or SKU leaves the same physical card in the list.
        let fields = [id.game, id.productID, id.printing, id.language, id.condition]
        let key = fields.map { String($0.utf8.count) + "#" + $0 }.joined()
        return Data(SHA256.hash(data: Data(key.utf8)))
    }

    // Copy positions can exceed a single printer batch on a large list row.
    static let validPositions = 1...ShowBudgetBook.maximumQuantity
    var isValid: Bool { identity.count == 32 && Self.validPositions.contains(position) }
}

/// Stored in the profile's queue journal in the same write as the printer
/// acknowledgement. Receipts may expire without erasing recent price evidence.
struct SavedListLabelHistory: Codable, Equatable, Sendable {
    private struct Record: Codable, Equatable, Sendable {
        let identity: Data
        var prices: [Int: StickerPrice] = [:]
        var updated = Date()
    }

    private static let rowLimit = 1_500
    private static let copyLimit = 5_000
    private var records: [UUID: Record] = [:]

    init() {}

    var isEmpty: Bool { records.isEmpty }
    var isValid: Bool {
        guard records.count <= Self.rowLimit, copyCount <= Self.copyLimit else { return false }
        return records.values.allSatisfy { record in
            guard record.identity.count == 32, !record.prices.isEmpty else { return false }
            return record.prices.allSatisfy { position, price in
                guard SavedListLabelProof.validPositions.contains(position) else { return false }
                guard case let .individual(cents) = price else { return true }
                return cents > 0 && cents % 100 == 0 && ShowBudgetMoney.isValid(cents)
            }
        }
    }

    private var copyCount: Int { records.values.reduce(0) { $0 + $1.prices.count } }

    func contains(_ rowID: UUID) -> Bool { records[rowID] != nil }

    func prices(for rowID: UUID, card: CardCandidate, quantity: Int) -> [Int: StickerPrice] {
        guard let row = records[rowID], row.identity == SavedListLabelProof.identity(for: card) else { return [:] }
        return row.prices.filter { $0.key <= quantity }
    }

    mutating func trim(rowID: UUID, to quantity: Int) {
        guard var record = records[rowID] else { return }
        record.prices = record.prices.filter { $0.key <= quantity }
        records[rowID] = record.prices.isEmpty ? nil : record
    }

    mutating func record(entries: [LabelQueueEntry], previous: [LabelQueueEntry]) {
        // A later commit may still contain an earlier receipt. Only an actual
        // sending -> completed transition can change the price of this copy.
        var inFlight = Set(previous.filter { $0.state == .sending }.map(\.id))
        for entry in entries where entry.state == .completed {
            guard inFlight.remove(entry.id) != nil, entry.source == .custom,
                  let rowID = entry.savedListRowID, let proof = entry.savedListProof, proof.isValid else { continue }
            var row = records[rowID] ?? Record(identity: proof.identity)
            if row.identity != proof.identity { row = Record(identity: proof.identity) }
            // A write-in sticker provides no evidence of a particular price.
            row.prices[proof.position] = entry.stickerTag
            row.updated = Date()
            records[rowID] = row.prices.isEmpty ? nil : row
        }
        var count = copyCount
        guard records.count > Self.rowLimit || count > Self.copyLimit else { return }
        // Dropped history is unknown and never suppresses a needed tag.
        for (id, record) in records.sorted(by: { $0.value.updated < $1.value.updated }) {
            if records.count <= Self.rowLimit && count <= Self.copyLimit { break }
            count -= record.prices.count
            records[id] = nil
        }
    }
}

/// A personal list has no inventory approvals. Keep row identities, destinations,
/// edits and copy counts separate even when two rows hold the same product.
struct SavedListLabelSelection {
    enum Location: Hashable {
        case all
        case destination(ShowInventoryLocation?)

        var title: String {
            switch self {
            case .all: "All Locations"
            case .destination(let value): value?.title ?? "No destination"
            }
        }
    }

    struct Row: Identifiable {
        let card: CardCandidate
        let quantity: Int
        let location: ShowInventoryLocation?
        var selected: Bool
        var draft: InventoryLabelDraft
        var id: UUID { draft.id }
        private let listTag: StickerPrice?
        private var matchingPositions: [Int]?
        private var requestedCopies: Int?
        private(set) var eligible: Int
        var limit: Int { min(eligible, InventoryLabelDraft.maximumCopies) }

        init(card: CardCandidate, quantity: Int, location: ShowInventoryLocation?, selected: Bool, draft: InventoryLabelDraft) {
            self.card = card
            self.quantity = quantity
            self.location = location
            self.selected = selected
            self.draft = draft
            listTag = draft.isBlankPrice ? nil : draft.tag
            eligible = quantity
        }

        mutating func setCopies(_ copies: Int) {
            guard copies > 0, copies <= limit else { return }
            requestedCopies = copies
            draft.copies = copies
        }

        // Compare the saved list price to the last sticker for each slot.
        // A one-batch price override never changes the list or hides its row.
        mutating func apply(_ mode: InventoryLabelBatchMode, history: SavedListLabelHistory) {
            if quantity <= 0 || mode == .all || mode == .custom {
                eligible = quantity
                matchingPositions = nil
            } else {
                let known = history.prices(for: id, card: card, quantity: quantity)
                let changed = known.filter { listTag != nil && $0.value != listTag }
                let includeMissing = mode == .unprinted || mode == .priceChanged
                eligible = (includeMissing ? quantity - known.count : 0) + (mode.usesPriceChanges ? changed.count : 0)
                if !includeMissing {
                    matchingPositions = Array(changed.keys.sorted().prefix(limit))
                } else {
                    // Keep at most a batch's worth of slots, including when a
                    // large row has more than 100 copies left to print.
                    matchingPositions = Array((1...quantity).lazy.filter { position in
                        known[position] == nil || (mode.usesPriceChanges && changed[position] != nil)
                    }.prefix(limit))
                }
            }
            draft.copies = min(requestedCopies ?? limit, limit)
            if eligible == 0 { selected = false }
        }

        var positions: [Int] {
            guard draft.copies > 0, draft.copies <= limit else { return [] }
            if let matchingPositions { return Array(matchingPositions.prefix(draft.copies)) }
            return Array(1...draft.copies)
        }
    }

    struct Summary {
        var matches: [Int] = []
        var totalCopies = 0
        var visibleCopies = 0
        var invalidPrice: String?

        var canPrepare: Bool {
            invalidPrice == nil && visibleCopies == totalCopies && (1...LabelPrintQueue.maximumLabels).contains(totalCopies)
        }
    }

    var rows: [Row] = []
    var mode = InventoryLabelBatchMode.all
    var search = ""
    var location = Location.all
    var selected: [Row] { rows.filter(\.selected) }
    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    var searching: Bool { !query.isEmpty }
    var filtered: Bool { searching || location != .all }
    var locations: [Location] {
        Set(rows.map { Location.destination($0.location) }).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var summary: Summary {
        let needle = query
        var result = Summary()
        for (index, row) in rows.enumerated() {
            let copies = row.selected ? row.draft.copies : 0
            result.totalCopies += copies
            if row.selected, !row.draft.isBlankPrice, row.draft.tag == nil, result.invalidPrice == nil {
                result.invalidPrice = row.card.name
            }
            guard row.eligible > 0, location == .all || location == .destination(row.location) else { continue }
            guard LabelBatchSelection.matches(row.card, search: needle) else { continue }
            result.matches.append(index)
            result.visibleCopies += copies
        }
        return result
    }

    mutating func apply(_ value: InventoryLabelBatchMode, history: SavedListLabelHistory) {
        mode = value
        refresh(history: history)
        selectOnlyResults()
        if summary.totalCopies > LabelPrintQueue.maximumLabels ||
            rows.contains(where: { $0.selected && $0.eligible > InventoryLabelDraft.maximumCopies }) {
            clearSelection()
        }
    }

    mutating func refresh(history: SavedListLabelHistory) {
        for index in rows.indices { rows[index].apply(mode, history: history) }
    }

    mutating func selectOnlyResults() {
        let included = Set(summary.matches)
        for index in rows.indices { rows[index].selected = included.contains(index) }
    }

    mutating func clearSelection() {
        for index in rows.indices { rows[index].selected = false }
    }

    mutating func showAll() {
        search = ""
        location = .all
    }
}

@MainActor struct SavedListPriceTagsView: View {
    let list: CardList
    let store: ShowBudgetStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var queue = LabelPrintQueue.shared
    @State private var printer = NiimbotPrinter.shared
    @State private var paper = LabelPaperPreferences.shared
    private var style: InventoryLabelStyle { PriceTagDesignStore.shared.style }
    private var designChoice: PriceTagDesignChoice { PriceTagDesignStore.shared.choice }
    @State private var printing = LabelDirectPrintController()
    @State private var selection = SavedListLabelSelection()
    @State private var loaded = false
    @State private var showingLayout = false
    @State private var previewID: UUID?
    @State private var showingQueue = false
    @State private var reviewingThisList = false
    @State private var returnToList = false
    @State private var showingPreview = false
    @State private var printFromPreview = false
    @State private var preparation: Task<Void, Never>?
    @State private var error: String?

    private var canPrepare: Bool {
        (designChoice == .builtIn || PriceTagDesignStore.shared.error == nil) &&
            selection.summary.canPrepare && preparation == nil && queue.canPrepareNewBatch &&
            !printing.isBusy && !printer.isReadingRoll
    }

    var body: some View {
        let summary = selection.summary
        return List {
            if !selection.searching { options(summary) }
            LabelQueueNotice(queue: queue, identifier: "savedListTags.reviewQueue") { reviewQueue() }
            if !selection.searching { LabelEditorPrinterStatus(controller: printing, printer: printer) }
            Section {
                LabelSelectionControls(totalCopies: summary.totalCopies, visibleCopies: summary.visibleCopies,
                    resultCount: summary.matches.count, filtered: selection.filtered, identifier: "savedListTags",
                    selectOnly: { selection.selectOnlyResults() }, clear: { selection.clearSelection() })
                if summary.matches.isEmpty {
                    if selection.filtered {
                        ContentUnavailableView.search(text: selection.search)
                    } else {
                        ContentUnavailableView("No matching labels", systemImage: "tag",
                            description: Text("Choose All Cards to reprint a label."))
                    }
                }
                ForEach(summary.matches, id: \.self) { index in rowEditor($selection.rows[index]) }
            } header: {
                Text("Cards in this list")
            } footer: {
                Text("Select up to \(LabelPrintQueue.maximumLabels) labels per batch and up to \(InventoryLabelDraft.maximumCopies) copies per card entry. A blank price leaves room to write one in.")
            }
        }
        .disabled(preparation != nil || printing.isBusy)
        .searchable(text: $selection.search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Name, set, number or condition")
        .scrollDismissesKeyboard(.interactively)
        .onSubmit(of: .search) { endEditing() }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { endEditing() }.fixedSize().frame(minWidth: 64, minHeight: 44)
                    .accessibilityIdentifier("savedListTags.keyboardDone")
            }
        }
        .navigationTitle("Price Tags").navigationBarTitleDisplayMode(.inline)
        .quickFeedback(.labels, screen: "List Price Tags")
        .safeAreaInset(edge: .bottom) { footer(summary) }
        .sheet(isPresented: $showingPreview, onDismiss: {
            if printFromPreview {
                printFromPreview = false
                requestPreparation(directPrint: true)
            }
        }) {
            preview
        }
        .sheet(isPresented: $showingQueue, onDismiss: {
            if returnToList { dismiss() }
            else if queue.isLoaded { selection.refresh(history: queue.savedListHistory) }
        }) {
            NavigationStack {
                LabelPrintQueueView(onPrintingCompleted: {
                    returnToList = reviewingThisList
                    showingQueue = false
                })
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Back to Tags") { showingQueue = false }
                            .accessibilityIdentifier("savedListTags.backToTags")
                    }
                }
            }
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
            onSuccess: { dismiss() }, onReview: { reviewQueue() }))
        .failureAlert($error)
    }

    private func options(_ summary: SavedListLabelSelection.Summary) -> some View {
        let locations = selection.locations
        return Section {
            VStack(alignment: .leading, spacing: 12) {
                Text(list.name).font(.title3.bold()).accessibilityAddTraits(.isHeader)
                if let first = summary.matches.first(where: { selection.rows[$0].selected }),
                   !summary.matches.contains(where: { selection.rows[$0].selected && selection.rows[$0].id == previewID }) {
                    InventoryLabelPreview(draft: configured(selection.rows[first]))
                        .frame(maxHeight: 144)
                        .padding(8)
                        .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 14))
                }
                Text("\(paper.size.title) · Scan order").font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }.padding(.vertical, 6)
            if locations.count > 1 {
                Picker("Location", selection: $selection.location) {
                    Text("All Locations").tag(SavedListLabelSelection.Location.all)
                    ForEach(locations, id: \.self) { scope in Text(scope.title).tag(scope) }
                }.pickerStyle(.menu)
                    .accessibilityIdentifier("savedListTags.location")
            }
            Picker("Labels", selection: Binding(get: { selection.mode }, set: { mode in
                selection.apply(mode, history: queue.savedListHistory)
                previewID = nil
            })) {
                Text("All Cards").tag(InventoryLabelBatchMode.all)
                ForEach([InventoryLabelBatchMode.unprinted, .changedOnly, .priceChanged]) { mode in
                    Text(mode.title).tag(mode)
                }
            }.pickerStyle(.menu).disabled(!queue.isLoaded)
                .accessibilityIdentifier("savedListTags.mode")
            if selection.mode != .all {
                Text("Compared with recent labels confirmed for this list on this device. Blank labels and copies without a recorded price count as missing.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !showingLayout, designChoice != .builtIn, PriceTagDesignStore.shared.error != nil {
                Text("Templates unavailable. Open Label layout & copies to retry or choose Built-in.")
                    .font(.footnote).foregroundStyle(.orange)
            }
            layout
        } footer: {
            Text("Printing leaves inventory unchanged.")
        }
    }

    private func endEditing() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func reviewQueue() {
        let ids = Set(selection.rows.map(\.id))
        reviewingThisList = !queue.entries.isEmpty && queue.entries.allSatisfy { entry in
            entry.savedListRowID.map(ids.contains) == true
        }
        showingQueue = true
    }

    @ViewBuilder private var layout: some View {
        let selected = selection.selected
        let locations = selected.isEmpty ? Set(selection.summary.matches.map { selection.rows[$0].location })
                                         : Set(selected.map(\.location))
        let builtIn = locations.isEmpty || locations.contains { designChoice.resolve(for: $0) == nil }
        Button { showingLayout.toggle() } label: {
            HStack {
                Text("Label layout & copies")
                Spacer()
                Image(systemName: showingLayout ? "chevron.down" : "chevron.right")
                    .font(.footnote.bold()).foregroundStyle(Color.accentColor).accessibilityHidden(true)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(showingLayout ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("savedListTags.layout")
        if showingLayout {
            PriceTagDesignPicker(location: locations.first ?? nil,
                                 multipleLocations: locations.count > 1)
            if builtIn {
                PriceTagStylePicker(identifier: "savedListTags.style")
            }
            Picker("Physical paper", selection: Binding(get: { paper.size }, set: { paper.select($0) })) {
                ForEach(paper.availableSizes) { size in Text(size.title).tag(size) }
            }.disabled(paper.detectedProduct != nil)
            if builtIn && style == .priceOnly {
                LabelPricePositionPicker(selection: Binding(get: { paper.pricePosition }, set: { paper.selectPricePosition($0) }),
                    identifier: "savedListTags.pricePosition")
            }
            Text("Use the stepper on each selected card to choose how many labels to print.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func footer(_ summary: SavedListLabelSelection.Summary) -> some View {
        VStack(spacing: 4) {
            if selection.filtered {
                HStack {
                    if summary.visibleCopies < summary.totalCopies {
                        Text("Show all or select only the results to print.").font(.caption)
                    }
                    Spacer()
                    Button("Show All") {
                        selection.showAll()
                        endEditing()
                    }.accessibilityIdentifier("savedListTags.showAll")
                }.padding(.horizontal)
            }
            if let invalid = summary.invalidPrice {
                Text("Use a whole-dollar price for \(invalid) or leave the price blank.")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if summary.totalCopies > LabelPrintQueue.maximumLabels {
                Text("Select \(summary.totalCopies - LabelPrintQueue.maximumLabels) fewer copies for this batch.")
                    .font(.footnote).foregroundStyle(.orange)
            }
            LabelBatchFooter(identifier: "savedListTags", count: summary.totalCopies, canPrepare: canPrepare,
                printerConnected: printer.isConnected || printing.usesFixturePrinter,
                printerReady: printing.printerReady(printer), preparing: preparation != nil,
                preview: { if selection.summary.canPrepare { endEditing(); showingPreview = true } },
                save: { requestPreparation(directPrint: false) },
                printNow: { requestPreparation(directPrint: true) },
                canPreview: summary.canPrepare && !printing.isBusy)
        }.background(.bar)
    }

    private var preview: some View {
        let selected = selection.selected
        let count = selection.summary.totalCopies
        return NavigationStack {
            List {
                ForEach(selected) { row in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(row.card.name).font(.headline)
                        Text([row.card.set, row.card.number, row.card.identity.printing, row.card.identity.condition]
                            .filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        Text(row.draft.copies == 1 ? "1 label" : "\(row.draft.copies) labels").font(.subheadline)
                        let label = configured(row)
                        if let design = label.design {
                            Text([row.location?.title, design.name].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        InventoryLabelPreview(draft: label)
                    }
                }
            }
            .navigationTitle("Preview").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Back to Tags") { showingPreview = false }
                        .accessibilityIdentifier("savedListTags.backToTags")
                }
            }
            .safeAreaInset(edge: .bottom) {
                Group {
                    if !printer.isConnected && !printing.usesFixturePrinter {
                        ConnectLabelPrinterButton(identifier: "savedListTags.previewConnect")
                    } else {
                        Button(count == 1 ? "Print 1 Label" : "Print \(count) Labels") {
                            printFromPreview = true
                            showingPreview = false
                        }.buttonStyle(.borderedProminent)
                            .disabled(!canPrepare || !printing.printerReady(printer))
                            .accessibilityIdentifier("savedListTags.previewPrint")
                    }
                }.controlSize(.large).frame(maxWidth: .infinity).padding().background(.bar)
            }
        }
    }

    private func rowEditor(_ input: Binding<SavedListLabelSelection.Row>) -> some View {
        let row = input.wrappedValue
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.card.name).font(.headline)
                        .accessibilityIdentifier("savedListTags.card." + row.id.uuidString)
                    Text([row.card.identity.game, row.card.set, row.card.number, row.card.identity.printing,
                          row.card.identity.condition, row.card.identity.language, row.location?.title ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Include \(row.card.name)", isOn: input.selected).labelsHidden()
            }
            if row.eligible > InventoryLabelDraft.maximumCopies {
                Text("\(row.eligible.formatted()) matching copies. Select up to \(InventoryLabelDraft.maximumCopies) for this batch.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if row.selected {
                HStack {
                    Text(row.draft.priceDescription).font(.subheadline)
                    Spacer()
                    Button(previewID == row.id ? "Hide Details" : "Edit & Preview") {
                        previewID = previewID == row.id ? nil : row.id
                    }.buttonStyle(.borderless)
                        .accessibilityIdentifier("savedListTags.editor." + row.id.uuidString)
                }
                if row.limit > 1 {
                    Stepper("Copies: \(row.draft.copies) of \(row.eligible)", value: Binding(
                        get: { input.wrappedValue.draft.copies },
                        set: { input.wrappedValue.setCopies($0) }
                    ), in: 1...row.limit)
                } else if row.quantity > 1 {
                    Text("1 matching copy of \(row.quantity)").font(.caption)
                }
                if previewID == row.id {
                    Toggle("2 for $1", isOn: input.draft.isBulk)
                    if !row.draft.isBulk {
                        TextField("Whole-dollar price or blank", text: input.draft.askingPriceText)
                            .keyboardType(.decimalPad).textFieldStyle(.roundedBorder)
                    }
                    InventoryLabelPreview(draft: configured(row))
                }
            }
        }.padding(.vertical, 4)
    }

    private func loadList() {
        let cards = list.orderedCards.filter { $0.quantity > 0 }
        let selectAll = cards.allSatisfy { $0.quantity <= InventoryLabelDraft.maximumCopies } &&
            list.quantity <= LabelPrintQueue.maximumLabels
        let preferences = TagApprovalStore.shared.preferences
        let market = ListMarketPrices.shared.snapshot(for: list)
        selection.rows = cards.map { row in
            let card = row.snapshot
            // Freeze only the suggested label. The source validation below
            // must still compare the original saved card, even after a refresh.
            let priced = market.applying(to: row.id, card: card)
            var draft = InventoryLabelDraft(savedRowID: row.id, card: priced, preferences: preferences)
            draft.copies = min(row.quantity, InventoryLabelDraft.maximumCopies)
            return SavedListLabelSelection.Row(card: card, quantity: row.quantity, location: row.inventoryLocation,
                                               selected: selectAll, draft: draft)
        }
        loaded = true
    }

    private func configured(_ row: SavedListLabelSelection.Row) -> InventoryLabelDraft {
        var result = PriceTagDesignStore.shared.configured(row.draft, for: row.location)
        result.paperSize = paper.size
        result.pricePosition = paper.pricePosition
        return result
    }

    private func requestPreparation(directPrint: Bool) {
        guard canPrepare, !directPrint || printing.printerReady(printer) else { return }
        endEditing()
        printing.prepare(queue: queue) { prepare(directPrint: directPrint) }
    }

    private func prepare(directPrint: Bool) {
        guard canPrepare, !directPrint || printing.printerReady(printer) else { return }
        let selected = selection.selected
        let drafts = selected.map { configured($0) }
        let previousQueue = queue.entries
        preparation = Task {
            defer { preparation = nil }
            do {
                var entries: [LabelQueueEntry] = []
                for (row, draft) in zip(selected, drafts) {
                    try Task.checkCancellation()
                    let raster: LabelRaster
                    do {
                        raster = try InventoryLabelRenderer.renderRaster(draft)
                    } catch {
                        throw PriceTagDesignError("\(draft.cardName) · \(draft.styleTitle)\n\(error.localizedDescription)")
                    }
                    let positions = row.positions
                    guard positions.count == draft.copies else { throw LabelPrintQueueFailure.invalidEntry }
                    for (offset, position) in positions.enumerated() {
                        let proof = SavedListLabelProof(card: row.card, position: position)
                        entries.append(try LabelQueueEntry(savedListDraft: draft, raster: raster, copyNumber: offset + 1,
                                                           proof: proof, destination: row.location))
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
                          guard let live = current[row.id], live.quantity == row.quantity,
                                live.inventoryLocation == row.location, live.snapshot == row.card else { return false }
                          var updated = row
                          updated.apply(selection.mode, history: queue.savedListHistory)
                          return updated.positions == row.positions
                      }), drafts == selected.map({ configured($0) }), !printer.isReadingRoll else {
                    error = "The list, template or paper changed. Reopen Price Tags and review the current copies."
                    return
                }
                guard queue.entries == previousQueue else {
                    error = "The print queue changed. Check the saved labels and try again."
                    return
                }
                try queue.replaceForNewBatch(with: LabelPrintOrder.scanOrder.prepare(entries))
                if directPrint && printing.printerReady(printer), printing.start(queue: queue, printer: printer) { return }
                reviewQueue()
            } catch is CancellationError {
                return
            } catch { self.error = error.localizedDescription }
        }
    }
}
