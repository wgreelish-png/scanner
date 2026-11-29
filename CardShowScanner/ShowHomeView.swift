import SwiftUI
import SwiftData
import Observation
import UIKit

/// Show activity uses local working stock; the imported website list remains a source snapshot.
@MainActor struct ShowHomeView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @State private var store: ShowBudgetStore
    @State private var showingTransaction = false
    @State private var seedError: String?
    @State private var isVisible = false

    init(store: ShowBudgetStore = .shared) { _store = State(initialValue: store) }

    private var availableQuantity: Int { store.inventory.reduce(0) { $0 + max(0, $1.quantity) } }
    private var activityState: DiagnosticActivityState {
        .init(canProceed: store.isLoaded && store.eligibleActiveShow != nil,
            blockReason: !store.isLoaded ? .unavailable : store.eligibleActiveShow == nil ? .notActive : .ready,
            cardCount: availableQuantity)
    }

    var body: some View {
        TimelineView(ForegroundMinuteSchedule(enabled: isVisible && scenePhase == .active)) { _ in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ShowBudgetSummaryCard(store: store)
                    VStack(spacing: 12) {
                        NavigationLink { ShowWorkingInventoryView(store: store) } label: {
                            ShowHomeRouteCard(title: "Inventory", subtitle: "\(availableQuantity.formatted()) cards in local stock",
                                              symbol: "shippingbox.fill", color: .indigo)
                        }.buttonStyle(.plain).accessibilityIdentifier("show.inventory")
                        NavigationLink { LeftoverStockView() } label: {
                            ShowHomeRouteCard(title: "Count Leftover Stock", subtitle: "Compare with Card Show and export replacement CSV",
                                              symbol: "checklist", color: .teal)
                        }.buttonStyle(.plain).accessibilityIdentifier("show.leftoverStock")
                        NavigationLink { PriceTagsView(store: store) } label: {
                            ShowHomeRouteCard(title: "Price Tags", subtitle: "Print all, changed prices, or custom tags",
                                              symbol: "tag.fill", color: .indigo)
                        }.buttonStyle(.plain).accessibilityIdentifier("show.priceTags")
                        Button {
                            DiagnosticLog.shared.activity(.action, screen: .showHome, action: .recordTransaction, state: activityState)
                            showingTransaction = true
                        } label: {
                            ShowHomeRouteCard(title: "Record Transaction", subtitle: "Sell, trade, or buy cards",
                                              symbol: "arrow.left.arrow.right", color: .teal)
                        }.buttonStyle(.plain).disabled(!store.isLoaded || store.eligibleActiveShow == nil)
                            .accessibilityIdentifier("show.recordTransaction")
                        NavigationLink { ShowTransactionHistoryView(store: store) } label: {
                            ShowHomeRouteCard(title: "Transaction History", subtitle: "Receipts, card movements, and Undo",
                                              symbol: "clock.arrow.circlepath", color: .orange)
                        }.buttonStyle(.plain).accessibilityIdentifier("show.history")
                        NavigationLink { ShowProfitView(store: store) } label: {
                            ShowHomeRouteCard(title: "Sales & Profit", subtitle: "Sales, costs, and profit by show",
                                              symbol: "chart.bar.fill", color: .green)
                        }.buttonStyle(.plain).accessibilityIdentifier("show.profit")
                    }
                    if store.isLoaded && store.eligibleActiveShow == nil {
                        Label(store.activeShow == nil
                              ? "Set up or choose a show budget to record transactions."
                              : "Recording opens on your show's dates. Open Show Budget to review the schedule.",
                              systemImage: "calendar")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Label("Local stock and saved receipts work offline.", systemImage: "iphone")
                        .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("show.offline")
                    if let seedError {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(seedError).font(.footnote).foregroundStyle(.orange)
                            Button("Retry Preparing Inventory") { seedInventory() }
                        }.accessibilityIdentifier("show.inventoryError")
                    }
                }.padding(16)
            }.background(Color(uiColor: .systemGroupedBackground))
        }
        .navigationTitle("Show")
        .sheet(isPresented: $showingTransaction) { ShowTransactionForm(store: store, initialKind: .sale) }
        .onAppear {
            isVisible = true; seedInventory()
            DiagnosticLog.shared.activity(.screen, screen: .showHome, state: activityState)
        }
        .onChange(of: activityState) { _, state in DiagnosticLog.shared.activity(.state, screen: .showHome, state: state) }
        .onDisappear { isVisible = false; DiagnosticLog.shared.activity(.exit, screen: .showHome) }
    }

    private func seedInventory() {
        do { try ShowInventoryBridge.seedFromImportedList(context: context, store: store); seedError = nil }
        catch { seedError = showViewError(error) }
    }
}

private struct ShowHomeRouteCard: View {
    let title: String
    let subtitle: String
    let symbol: String
    let color: Color

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.title3.weight(.semibold)).foregroundStyle(color)
                .frame(width: 46, height: 46).background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 13))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).foregroundStyle(.primary)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
            .contentShape(RoundedRectangle(cornerRadius: 20))
    }
}

@MainActor struct ShowWorkingInventoryView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false
    @State private var store: ShowBudgetStore
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @State private var initialGameOverride: String?
    @AppStorage("showInventorySort") private var sortPreference = ShowInventorySort.nameAscending.rawValue
    @State private var gamePreferences = InventoryGamePreferences.shared
    @State private var seedError: String?
    @AppStorage("defaultGame") private var defaultGame = "Pokémon"
    @State private var confirmingRescan = false
    @State private var rescan: ShowInventoryRescanDraft?
    @State private var rescanError: String?
    @State private var rescanSaved = false
    @State private var labelQueue = LabelPrintQueue.shared
    @State private var printer = NiimbotPrinter.shared
    @State private var showingTransaction = false
    @State private var selectingTransaction = false
    @State private var transactionQuantities: [UUID: Int] = [:]

    init(store: ShowBudgetStore = .shared, initialGame: String? = nil) {
        _store = State(initialValue: store)
        _initialGameOverride = State(initialValue: initialGame)
    }

    private var available: [ShowInventoryItem] {
        store.inventory.filter { $0.quantity > 0 }
    }

    private var selectedSort: ShowInventorySort { ShowInventorySort(preference: sortPreference) }
    private var selectedInventoryGame: String { initialGameOverride ?? gamePreferences.selectedGame }
    private var gameInventory: [ShowInventoryItem] {
        InventoryGameFilter.filtered(available, game: selectedInventoryGame)
    }

    private var filtered: [ShowInventoryItem] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = gameInventory.filter { item in
            query.isEmpty || [item.card.name, item.card.set, item.card.number, item.card.identity.printing,
             item.card.identity.condition, item.card.identity.language].joined(separator: " ")
                .localizedCaseInsensitiveContains(query)
        }
        return selectedSort.sorted(matches)
    }
    private var isPrinting: Bool { labelQueue.isPrinting || printer.isPrinting || printer.isConfiguringPaper }

    private var activityState: DiagnosticActivityState {
        .init(selectedCount: transactionQuantities.values.reduce(0, +),
            canProceed: store.isLoaded && !store.isSaving && store.eligibleActiveShow != nil && (!selectingTransaction || selectionIsAvailable),
            blockReason: !store.isLoaded ? .unavailable : store.isSaving ? .saving
                : store.eligibleActiveShow == nil ? .notActive : selectingTransaction && !selectionIsAvailable ? .invalidInput : .ready,
            cardCount: available.reduce(0) { $0 + $1.quantity })
    }

    var body: some View {
        inventoryList
        .accessibilityIdentifier("showInventory.screen")
        .navigationTitle("Show Inventory").navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .top, spacing: 0) { inventorySummary }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            TimelineView(ForegroundMinuteSchedule(enabled: visible && scenePhase == .active)) { _ in
                transactionAction
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if selectingTransaction {
                    Button("Cancel") {
                        DiagnosticLog.shared.activity(.action, screen: .inventory, action: .cancel, state: activityState)
                        transactionQuantities.removeAll(); selectingTransaction = false
                    }
                        .accessibilityIdentifier("showInventory.cancelSelection")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { CardShowInventoryView() } label: { Text("Source") }
                    .accessibilityLabel("TCGTracking Source Snapshot")
                    .accessibilityIdentifier("showInventory.importSnapshot")
            }
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { PriceTagsView(store: store) } label: {
                    Label("Price Tags", systemImage: "printer")
                }.accessibilityIdentifier("showInventory.priceTags")
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { endSearchEditing() }.fixedSize().frame(minWidth: 64, minHeight: 44)
                    .accessibilityIdentifier("showInventory.keyboardDone")
            }
        }
        .alert("Clear and rescan local stock?", isPresented: $confirmingRescan) {
            Button("Cancel", role: .cancel) {}
            Button("Start Rescan") { startRescan(checkPriceTags: false) }
            Button("Start with Price Tag Check") { startRescan(checkPriceTags: true) }
        } message: {
            Text("Finish replaces local Card Show Inventory and discards unfinished inventory labels. Cancel keeps current stock. Price Tag Check is optional for this show rescan and compares stickers with approved show prices. View the results in Price Tags.")
        }
        .fullScreenCover(item: $rescan, onDismiss: cleanRescanLabels) { draft in
            ShowInventoryRescanScanner(draft: draft) { rows in
                guard !isPrinting else { throw ShowInventoryRescanFailure.printing }
                try store.replaceWithOwnedCount(rows, expectedInventory: draft.originalInventory,
                    expectedRescanID: draft.originalRescanID, tagCheck: draft.tagCheck())
                rescanSaved = true
            }
        }
        .onChange(of: store.lastInventoryRescanID) { _, _ in
            showingTransaction = false
            selectingTransaction = false
            transactionQuantities.removeAll()
        }
        .failureAlert($rescanError)
        .sheet(isPresented: $showingTransaction) {
            ShowTransactionForm(store: store, initialQuantities: transactionQuantities, confirmingSelection: true,
                                onSelectionChanged: { transactionQuantities = $0 }) {
                transactionQuantities.removeAll(); selectingTransaction = false
            }
        }
        .onAppear {
            visible = true; seedInventory()
            DiagnosticLog.shared.activity(.screen, screen: .inventory, state: activityState)
        }
        .onChange(of: activityState) { _, state in DiagnosticLog.shared.activity(.state, screen: .inventory, state: state) }
        .onDisappear { visible = false; DiagnosticLog.shared.activity(.exit, screen: .inventory) }
    }

    private var inventoryList: some View {
        List {
            if !store.isLoaded {
                Section {
                    Text(store.error ?? "Your saved show data could not be opened.").foregroundStyle(.orange)
                    Button("Retry Loading") { store.reload(); seedInventory() }
                        .accessibilityIdentifier("showInventory.retryLoad")
                }
            }
            if let seedError {
                Section {
                    Text(seedError).font(.footnote).foregroundStyle(.orange)
                    Button("Retry Preparing Inventory") { seedInventory() }
                }.accessibilityIdentifier("showInventory.seedError")
            }
            if store.isLoaded && available.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("No cards in local stock", systemImage: "shippingbox")
                    } description: {
                        Text(store.inventorySourceLocationID == nil
                             ? "Import your TCGTracking Card Show snapshot to start, or record a purchase."
                             : "Your available stock is empty. Record a purchase or a trade to add cards. Previous cards stay in transaction history.")
                    }
                }
            } else if store.isLoaded && filtered.isEmpty {
                Section {
                    if gameInventory.isEmpty {
                        ContentUnavailableView("No cards for this game", systemImage: "rectangle.stack",
                            description: Text("Choose another game or All Games to view your available stock."))
                    } else { ContentUnavailableView.search(text: search) }
                }
            } else if store.isLoaded {
                Section {
                    ForEach(filtered) { item in
                        if selectingTransaction {
                            transactionSelectionRow(item)
                        } else {
                            NavigationLink {
                                CardResearchView(card: item.card, initialSection: .market,
                                    context: .showInventory(item.id, store))
                            } label: {
                                ShowWorkingInventoryRow(item: item)
                            }.accessibilityIdentifier("showInventory.item." + item.id.uuidString)
                        }
                    }
                } header: {
                    HStack {
                        Text("Available cards")
                        Spacer()
                        Menu {
                            Picker("Sort available cards", selection: Binding(
                                get: { selectedSort }, set: { sortPreference = $0.rawValue })) {
                                ForEach(ShowInventorySort.allCases) { option in
                                    Text(option.title).tag(option)
                                        .accessibilityIdentifier("showInventory.sort." + option.rawValue)
                                }
                            }
                        } label: {
                            Label("Sort", systemImage: "arrow.up.arrow.down")
                                .font(.caption.weight(.semibold)).frame(minHeight: 44)
                        }.textCase(nil).buttonStyle(.borderless)
                            .accessibilityLabel("Sort available cards")
                            .accessibilityValue(selectedSort.title)
                            .accessibilityIdentifier("showInventory.sort")
                    }
                }
            }
        }
    }

    private var inventorySummary: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("Game", selection: Binding(get: { selectedInventoryGame }, set: { game in
                endSearchEditing()
                initialGameOverride = nil
                gamePreferences.selectedGame = game
            })) {
                Text("All Games").tag("")
                ForEach(InventoryGameFilter.games(in: available, including: selectedInventoryGame), id: \.self) { game in
                    Text(game).tag(game)
                }
            }.pickerStyle(.menu).accessibilityIdentifier("showInventory.game")
            inventoryLookup
            if selectingTransaction {
                HStack {
                    Text("\(transactionQuantities.values.reduce(0, +).formatted()) selected")
                        .font(.headline).accessibilityIdentifier("showInventory.selectedQuantity")
                    Spacer()
                    Button("Clear") {
                        transactionQuantities.removeAll()
                        DiagnosticLog.shared.activity(.action, screen: .inventory, action: .clearSelection, state: activityState)
                    }
                        .frame(minHeight: 44).disabled(transactionQuantities.isEmpty)
                        .accessibilityIdentifier("showInventory.clearSelection")
                }
            }
            Text("\(gameInventory.reduce(0) { $0 + $1.quantity }.formatted()) cards available")
                .font(.headline).monospacedDigit().accessibilityIdentifier("showInventory.quantity")
            Text("\(gameInventory.count.formatted()) acquisition lots · Quantities count physical cards")
                .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("showInventory.lots")
            Label("Local stock · Works offline", systemImage: "iphone")
                .font(.caption).foregroundStyle(.indigo).accessibilityIdentifier("showInventory.localStock")
                .accessibilityHint("Sales remove cards from this stock. Purchases and trades add the cards you receive. Artwork and research may need internet.")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var inventoryLookup: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Name, set, or card number", text: $search)
                .frame(minHeight: 44)
                .focused($searchFocused)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.search).onSubmit { endSearchEditing() }
                .accessibilityLabel("Look up inventory")
                .accessibilityIdentifier("showInventory.search")
            if !search.isEmpty {
                Button {
                    search = ""
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                }.buttonStyle(.plain)
                    .accessibilityLabel("Clear inventory search")
                    .accessibilityIdentifier("showInventory.clearSearch")
            }
        }
        .padding(.horizontal, 10).frame(minHeight: 44)
        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
    }

    private var transactionAction: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                guard store.isLoaded, store.eligibleActiveShow != nil else { return }
                endSearchEditing()
                if selectingTransaction {
                    guard selectionIsAvailable else { return }
                    DiagnosticLog.shared.activity(.action, screen: .inventory, action: .confirmTransaction, state: activityState)
                    showingTransaction = true
                } else {
                    DiagnosticLog.shared.activity(.action, screen: .inventory, action: .recordTransaction, state: activityState)
                    selectingTransaction = true
                }
            } label: {
                Label(selectingTransaction ? "Confirm Transaction" : "Record Transaction",
                      systemImage: selectingTransaction ? "checkmark.circle" : "arrow.left.arrow.right")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!store.isLoaded || store.isSaving || store.eligibleActiveShow == nil ||
                      (selectingTransaction && !selectionIsAvailable))
            .accessibilityIdentifier("showInventory.recordTransaction")
            if !selectingTransaction {
                Button {
                    endSearchEditing()
                    confirmingRescan = true
                } label: {
                    Label("Clear and Rescan", systemImage: "viewfinder")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(!store.isLoaded || store.isSaving || isPrinting || showingTransaction)
                .accessibilityIdentifier("showInventory.clearAndRescan")
            }
            if !store.isLoaded {
                Text("Load your show data to record transactions.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if store.eligibleActiveShow == nil {
                Text(store.activeShow == nil
                     ? "Choose an active show in Show Budget to record."
                     : "Recording opens on your show's dates.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if selectingTransaction && !selectionIsAvailable {
                Text("Selected stock changed. Review quantities or clear your selection.")
                    .font(.caption).foregroundStyle(.orange)
            } else if selectingTransaction && transactionQuantities.isEmpty {
                Text("Choose cards for a sale or trade. Purchases can continue without outgoing cards.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private var selectionIsAvailable: Bool {
        transactionQuantities.allSatisfy { id, quantity in
            quantity > 0 && available.contains { $0.id == id && $0.quantity >= quantity }
        }
    }

    private func transactionSelectionRow(_ item: ShowInventoryItem) -> some View {
        let selected = transactionQuantities[item.id] ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                if transactionQuantities[item.id] != nil { transactionQuantities.removeValue(forKey: item.id) }
                else { transactionQuantities[item.id] = 1 }
                DiagnosticLog.shared.activity(.action, screen: .inventory, action: .selectCard, state: activityState)
            } label: {
                HStack(spacing: 12) {
                    ShowWorkingInventoryRow(item: item)
                    Image(systemName: selected > 0 ? "checkmark.circle.fill" : "circle")
                        .font(.title2).foregroundStyle(.indigo).accessibilityHidden(true)
                        .contentTransition(.identity)
                        .transaction { transaction in
                            transaction.animation = nil; transaction.disablesAnimations = true
                        }
                }.contentShape(Rectangle())
            }.buttonStyle(ShowInventoryTransactionSelectionStyle())
                .accessibilityIdentifier("showInventory.item." + item.id.uuidString)
                .accessibilityAddTraits(selected > 0 ? .isSelected : [])
            if selected > 0 {
                Stepper("Quantity: \(selected)", value: Binding(get: { transactionQuantities[item.id] ?? 1 },
                    set: {
                        transactionQuantities[item.id] = $0
                        DiagnosticLog.shared.activity(.action, screen: .inventory, action: .changeQuantity, state: activityState)
                    }), in: 1...item.quantity)
                    .accessibilityIdentifier("showInventory.selectionQuantity." + item.id.uuidString)
            }
        }
    }

    private func endSearchEditing() {
        searchFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func startRescan(checkPriceTags: Bool) {
        guard store.isLoaded, !store.isSaving, !showingTransaction else { return }
        do {
            guard !isPrinting else { throw ShowInventoryRescanFailure.printing }
            let preferred = selectedInventoryGame.isEmpty ? defaultGame : selectedInventoryGame
            let game = TCGGameRegistry.scannerKey(for: preferred) == nil ? "Pokémon" : preferred
            rescan = try ShowInventoryRescanDraft(game: game, store: store, checkPriceTags: checkPriceTags)
        } catch { rescanError = showViewError(error) }
    }

    private func cleanRescanLabels() {
        guard rescanSaved, let id = store.lastInventoryRescanID else { return }
        rescanSaved = false
        do { try labelQueue.discardStaleInventoryLabels(currentRescanID: id) }
        catch {
            rescanError = "Stock was saved. Outdated inventory labels are blocked from printing. Open the print queue to review them."
        }
    }

    private func seedInventory() {
        do { try ShowInventoryBridge.seedFromImportedList(context: context, store: store); seedError = nil }
        catch { seedError = showViewError(error) }
    }
}

/// The regular scanner saves and edits its rows in this disposable context.
@MainActor @Observable final class ShowInventoryRescanDraft: Identifiable {
    nonisolated let id = UUID()
    let container: ModelContainer
    let batch: ScanBatchDraft
    let originalInventory: [ShowInventoryItem]
    let originalRescanID: UUID?
    let checkPriceTags: Bool
    private var pendingTagReads: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var tagReadings: [UUID: ScannerPriceTagReading] = [:]

    var isReadingTags: Bool { !pendingTagReads.isEmpty }

    init(game: String, store: ShowBudgetStore, checkPriceTags: Bool = false) throws {
        let schema = Schema(versionedSchema: ScannerSchemaV4.self)
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        container = try ModelContainer(for: schema, configurations: [config])
        batch = try SessionService.prepareDraft(game: game, rememberGame: false)
        originalInventory = store.inventory
        originalRescanID = store.lastInventoryRescanID
        self.checkPriceTags = checkPriceTags
    }

    func readTag(for rowID: UUID, image: Data) {
        guard checkPriceTags, pendingTagReads[rowID] == nil, pendingTagReads.count < 4 else { return }
        pendingTagReads[rowID] = Task { [weak self] in
            let reading = await ScannerPriceTagRecognizer.read(image)
            guard let self, !Task.isCancelled else { return }
            self.tagReadings[rowID] = reading
            self.pendingTagReads.removeValue(forKey: rowID)
        }
    }

    func cancelTagReads() {
        for task in pendingTagReads.values { task.cancel() }
        pendingTagReads.removeAll()
    }

    func tagCheck(approvals: TagApprovalStore = .shared) -> ShowRescanTagCheck? {
        guard checkPriceTags else { return nil }
        let tags = approvals.isLoaded ? Dictionary(uniqueKeysWithValues: approvals.records.map { ($0.id, $0.approvedTag) }) : [:]
        return ShowRescanTagCheck(readings: tagReadings, approvedTags: tags)
    }

    func rows() throws -> [ShowIncomingCard] {
        try batch.list.orderedCards.map {
            ShowIncomingCard(id: $0.id, card: try JSONDecoder().decode(CardCandidate.self, from: $0.data),
                quantity: $0.quantity)
        }
    }
}

@MainActor private struct ShowInventoryRescanScanner: View {
    let draft: ShowInventoryRescanDraft
    let onFinish: ([ShowIncomingCard]) throws -> Void

    var body: some View {
        NavigationStack {
            ScannerView(session: draft.batch.session, list: draft.batch.list, draft: draft.batch,
                purpose: .inventoryRescan, onFinishRescan: { try onFinish(draft.rows()) },
                rescanTagCheck: draft.checkPriceTags ? draft : nil)
        }
        .modelContainer(draft.container)
        .interactiveDismissDisabled()
        .onDisappear { draft.cancelTagReads() }
    }
}

private struct ShowInventoryTransactionSelectionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

@MainActor private struct ShowWorkingInventoryRow: View {
    let item: ShowInventoryItem
    @State private var tagApprovals = TagApprovalStore.shared

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ShowInventoryArtwork(card: item.card, width: 48, context: .thumbnail)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.card.name).font(.subheadline.weight(.semibold))
                Text(showCardSetLabel(item.card)).font(.caption).foregroundStyle(.secondary)
                Text([item.card.identity.printing, item.card.identity.condition, item.card.identity.language].joined(separator: " · "))
                    .font(.caption2).foregroundStyle(.secondary)
                Text(item.originTitle)
                    .font(.caption2.weight(.medium)).foregroundStyle(.indigo)
                    .accessibilityIdentifier("showInventory.origin." + item.id.uuidString)
                HStack {
                    Text(item.card.marketPrice?.money ?? "Market unavailable").font(.caption.weight(.medium)).monospacedDigit()
                    Spacer(minLength: 8)
                    Text("Qty \(item.quantity.formatted())").font(.caption.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(.indigo)
                }
                if let tag = tagApprovals.record(for: item.id)?.lastPrintedTag {
                    Label("Last printed: \(tag.displayText)", systemImage: "tag")
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary).monospacedDigit()
                        .accessibilityIdentifier("showInventory.lastPrintedTag." + item.id.uuidString)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 5)
    }
}

@MainActor struct ShowWorkingInventoryDetailView: View {
    @Environment(\.modelContext) private var context
    let itemID: UUID
    let store: ShowBudgetStore
    @State private var tagApprovals = TagApprovalStore.shared
    @State private var showingCostEditor = false
    @State private var showingLabel = false
    @State private var returnToPriceTagsAfterPrinting = false
    @State private var showingPriceTagsAfterPrinting = false
    private var item: ShowInventoryItem? { store.inventory.first { $0.id == itemID } }

    var body: some View {
        List {
            if let item {
                Section {
                    HStack(alignment: .top, spacing: 16) {
                        ShowInventoryArtwork(card: item.card, width: 76, context: .detail)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(item.card.name).font(.title3.bold())
                            Text(showCardSetLabel(item.card)).font(.subheadline).foregroundStyle(.secondary)
                            Text(item.card.marketPrice?.money ?? "Market unavailable").font(.headline).monospacedDigit()
                            Text("Last saved market value · USD per card").font(.caption).foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 5)
                    LabeledContent("Available quantity", value: item.quantity.formatted())
                    if let tag = tagApprovals.record(for: item.id)?.lastPrintedTag {
                        LabeledContent("Last printed tag", value: tag.displayText)
                            .monospacedDigit().accessibilityIdentifier("inventory.lastPrintedTag")
                    }
                }
                Section("Cost & acquisition") {
                    LabeledContent("Source", value: item.originTitle).accessibilityIdentifier("inventory.origin")
                    LabeledContent("Cost of remaining lot", value: item.remainingCostCents.map { ShowBudgetMoney.decimal($0).money } ?? "Cost unknown")
                        .monospacedDigit().accessibilityIdentifier("inventory.cost")
                    Text("Total cost for \(item.quantity.formatted()) remaining \(item.quantity == 1 ? "copy" : "copies") · USD")
                        .font(.caption).foregroundStyle(.secondary)
                    Button(item.remainingCostCents == nil ? "Set Cost" : "Edit Cost") { showingCostEditor = true }
                        .disabled(!store.isLoaded || store.isSaving || item.quantity <= 0)
                        .accessibilityIdentifier("inventory.editCost")
                    if let transactionID = item.acquiredByTransactionID ?? item.adoptedFromInventoryID.flatMap({ originID in
                        store.inventory.first { $0.id == originID }?.acquiredByTransactionID
                    }) {
                        NavigationLink { ShowTransactionDetailView(transactionID: transactionID, store: store) } label: {
                            if let receipt = store.transactions.first(where: { $0.id == transactionID }) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Label(receipt.kind == .purchase ? "Purchase Receipt" : "Trade Receipt", systemImage: "receipt")
                                    Text("\(receipt.showName) · \(receipt.recordedAt.formatted(date: .abbreviated, time: .omitted))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            } else {
                                Label("Acquisition Receipt", systemImage: "receipt")
                            }
                        }.accessibilityIdentifier("inventory.acquisitionReceipt")
                    } else if item.sourceInventoryID != nil {
                        Label("Imported source snapshot", systemImage: "shippingbox")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    DisclosureGroup("Card Details") {
                        LabeledContent("Game", value: item.card.identity.game)
                        LabeledContent("Printing", value: item.card.identity.printing)
                        LabeledContent("Condition", value: item.card.identity.condition)
                        LabeledContent("Language", value: item.card.identity.language)
                        Text("Local stock changes with transactions and explicit website inventory refreshes.")
                            .font(.caption).foregroundStyle(.secondary)
                    }.accessibilityIdentifier("inventory.cardDetails")
                }
                Section {
                    NavigationLink { CardResearchView(card: item.card) } label: {
                        Label("Market & Graded Research", systemImage: "magnifyingglass")
                    }.accessibilityIdentifier("showInventory.cardResearch")
                }
            } else { ContentUnavailableView("Card unavailable", systemImage: "shippingbox") }
        }.navigationTitle("Card Details").navigationBarTitleDisplayMode(.inline)
        .onAppear { DiagnosticLog.shared.activity(.screen, screen: .inventoryDetail, state: .init(cardCount: item?.quantity)) }
        .onDisappear { DiagnosticLog.shared.activity(.exit, screen: .inventoryDetail) }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Print Price Tag", systemImage: "printer") { showingLabel = true }
                        .disabled(!store.isLoaded || (item?.quantity ?? 0) <= 0)
                        .accessibilityIdentifier("inventory.printLabel")
                } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 44) }
                    .accessibilityLabel("Card options").accessibilityIdentifier("inventory.options")
            }
        }
        .sheet(isPresented: $showingLabel, onDismiss: {
            guard returnToPriceTagsAfterPrinting else { return }
            returnToPriceTagsAfterPrinting = false
            showingPriceTagsAfterPrinting = true
        }) {
            InventoryLabelFlowView(inventory: store.inventory, initialInventoryID: itemID,
                marketQuotes: TagPricingContext.currentQuotes(inventory: store.inventory, context: context),
                onPrintingCompleted: {
                    returnToPriceTagsAfterPrinting = true
                    showingLabel = false
                })
        }
        .navigationDestination(isPresented: $showingPriceTagsAfterPrinting) { PriceTagsView(store: store) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ShowInventoryQuickSellAction(itemID: itemID, store: store)
        }
        .sheet(isPresented: $showingCostEditor) {
            if let item { ShowInventoryCostEditor(item: item, store: store) }
        }
    }
}

/// The same guarded sale action is available from research and inventory details.
@MainActor struct ShowInventoryQuickSellAction: View {
    let itemID: UUID
    let store: ShowBudgetStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false
    @State private var showingTransaction = false
    private var item: ShowInventoryItem? { store.inventory.first { $0.id == itemID } }

    var body: some View {
        TimelineView(ForegroundMinuteSchedule(enabled: visible && scenePhase == .active)) { _ in action }
            .sheet(isPresented: $showingTransaction) {
                ShowTransactionForm(store: store, initialKind: .sale, initialInventoryID: itemID)
            }
            .onAppear { visible = true }
            .onDisappear { visible = false }
    }

    private var action: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                guard store.isLoaded, store.eligibleActiveShow != nil,
                      let item, item.quantity > 0 else { return }
                showingTransaction = true
            } label: {
                Label("Sell This Card", systemImage: "cart.fill")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!store.isLoaded || store.eligibleActiveShow == nil || (item?.quantity ?? 0) <= 0)
            .accessibilityIdentifier("quickSell.sell")
            if !store.isLoaded {
                Text("Load your show data to record a sale.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if (item?.quantity ?? 0) <= 0 {
                Text("This card is no longer available in local stock.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if store.eligibleActiveShow == nil {
                Text(store.activeShow == nil
                     ? "Choose an active show in Show Budget to record."
                     : "Recording opens on your show's dates.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

@MainActor private struct ShowInventoryCostEditor: View {
    @Environment(\.dismiss) private var dismiss
    let item: ShowInventoryItem
    let store: ShowBudgetStore
    @State private var totalCost: String
    @State private var originalQuantity: Int
    @State private var error: String?
    @FocusState private var editingCost: Bool

    init(item: ShowInventoryItem, store: ShowBudgetStore) {
        self.item = item
        self.store = store
        _originalQuantity = State(initialValue: item.quantity)
        _totalCost = State(initialValue: item.remainingCostCents.map {
            String($0 / 100) + "." + String(format: "%02lld", $0 % 100)
        } ?? "")
    }

    private var currentItem: ShowInventoryItem? { store.inventory.first { $0.id == item.id } }
    private var quantityMatches: Bool { currentItem?.quantity == originalQuantity && originalQuantity > 0 }
    private var canSave: Bool { store.isLoaded && !store.isSaving && quantityMatches && ShowBudgetMoney.parse(totalCost) != nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(item.card.name).font(.headline)
                    LabeledContent("Remaining copies", value: originalQuantity.formatted())
                    TextField("Total cost in USD", text: $totalCost)
                        .keyboardType(.decimalPad).focused($editingCost)
                        .accessibilityLabel("Total cost of remaining lot in USD")
                        .accessibilityIdentifier("inventory.costAmount")
                } header: {
                    Text("Actual cost of remaining lot")
                } footer: {
                    Text("Enter what you paid for all remaining copies in this lot. This updates their cost without changing your cash budget or saved sale profits.")
                }
                if item.remainingCostCents != nil {
                    Section {
                        Button("Mark Cost Unknown") { save(nil) }
                            .disabled(!store.isLoaded || store.isSaving || !quantityMatches)
                            .accessibilityIdentifier("inventory.clearCost")
                    }
                }
                if !quantityMatches {
                    Section {
                        Text("The quantity changed. Close and reopen Set Cost to review the remaining lot.")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                }
                if let error {
                    Section { Text(error).font(.footnote).foregroundStyle(.orange) }
                        .accessibilityIdentifier("inventory.costError")
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(item.remainingCostCents == nil ? "Set Cost" : "Edit Cost")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.accessibilityIdentifier("inventory.cancelCost")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let cents = ShowBudgetMoney.parse(totalCost), canSave else { return }
                        save(cents)
                    }.disabled(!canSave).accessibilityIdentifier("inventory.saveCost")
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { editingCost = false }.frame(minWidth: 64, minHeight: 44)
                }
            }
        }
    }

    private func save(_ cents: Int64?) {
        guard store.isLoaded, !store.isSaving, quantityMatches else { return }
        do {
            try store.setInventoryCost(itemID: item.id, totalCostCents: cents)
            dismiss()
        } catch { self.error = showViewError(error) }
    }
}

private struct ShowInventoryArtwork: View {
    let card: CardCandidate
    let width: CGFloat
    let context: CardImageContext
    var body: some View {
        CardImageView(url: card.imageURL, context: context) { phase in
            if let image = phase.image { image.resizable().scaledToFit() }
            else {
                RoundedRectangle(cornerRadius: 5).fill(.quaternary)
                    .overlay { Image(systemName: "rectangle.portrait").foregroundStyle(.secondary) }
            }
        }.frame(width: width, height: width * 1.4).clipShape(RoundedRectangle(cornerRadius: 5))
            .accessibilityHidden(true)
    }
}

@MainActor struct ShowTransactionHistoryView: View {
    @State private var store: ShowBudgetStore
    @State private var search = ""

    init(store: ShowBudgetStore = .shared) { _store = State(initialValue: store) }

    private var receipts: [ShowHistoryReceipt] {
        let transactions = store.transactions.map(ShowHistoryReceipt.transaction)
        let cash = store.book.shows.flatMap { show in
            show.entries.filter { $0.transactionID == nil }.map { ShowHistoryReceipt.cash(show: show, entry: $0) }
        }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return (transactions + cash).filter { query.isEmpty || $0.searchText.localizedCaseInsensitiveContains(query) }
            .sorted { $0.recordedAt > $1.recordedAt }
    }

    var body: some View {
        List {
            if !store.isLoaded {
                Section {
                    Text(store.error ?? "Your saved transactions could not be opened.").foregroundStyle(.orange)
                    Button("Retry Loading") { store.reload() }.accessibilityIdentifier("showHistory.retryLoad")
                }
            } else if receipts.isEmpty {
                if search.isEmpty {
                    ContentUnavailableView("No transactions yet", systemImage: "receipt",
                                           description: Text("Recorded transactions and cash receipts stay here, including after a show is deleted."))
                } else { ContentUnavailableView.search(text: search) }
            } else {
                Section {
                    ForEach(receipts) { receipt in
                        NavigationLink {
                            switch receipt {
                            case .transaction(let transaction):
                                ShowTransactionDetailView(transactionID: transaction.id, store: store)
                            case .cash(let show, let entry):
                                BudgetEntryDetail(store: store, showID: show.id, entryID: entry.id)
                            }
                        } label: { historyRow(receipt) }
                            .accessibilityIdentifier("showHistory.receipt." + receipt.id)
                    }
                } footer: {
                    Text("Receipts keep their original card and cash details. Undo a card transaction from its receipt. Cash-only entries retain their original Void action.")
                }
            }
        }
        .navigationTitle("Transaction History").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Show or card name")
        .onAppear { DiagnosticLog.shared.activity(.screen, screen: .transactionHistory) }
        .onDisappear { DiagnosticLog.shared.activity(.exit, screen: .transactionHistory) }
    }

    private func historyRow(_ receipt: ShowHistoryReceipt) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(receipt.title).font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                Text(receipt.cashLabel).font(.subheadline.weight(.medium)).monospacedDigit()
                    .strikethrough(receipt.isReversed)
            }
            Text(receipt.showName).font(.caption).foregroundStyle(.secondary)
            if !receipt.cardSummary.isEmpty {
                Text(receipt.cardSummary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack(spacing: 8) {
                Text(receipt.recordedAt.formatted(date: .abbreviated, time: .shortened))
                if let status = receipt.status { Text(status).fontWeight(.medium) }
            }.font(.caption2).foregroundStyle(.secondary)
        }.padding(.vertical, 5)
    }
}

private enum ShowHistoryReceipt: Identifiable {
    case transaction(ShowTransactionReceipt)
    case cash(show: ShowBudgetEvent, entry: ShowBudgetEntry)

    var id: String {
        switch self { case .transaction(let value): return value.id.uuidString; case .cash(_, let entry): return "cash." + entry.id.uuidString }
    }
    var title: String {
        switch self { case .transaction(let value): return value.kind.title; case .cash(_, let entry): return entry.kind.title + " · Cash only" }
    }
    var showName: String {
        switch self { case .transaction(let value): return value.showName; case .cash(let show, _): return show.name }
    }
    var recordedAt: Date {
        switch self { case .transaction(let value): return value.recordedAt; case .cash(_, let entry): return entry.recordedAt }
    }
    var isReversed: Bool {
        switch self { case .transaction(let value): return value.reversedAt != nil; case .cash(_, let entry): return entry.voidedAt != nil }
    }
    var status: String? {
        guard isReversed else { return nil }
        switch self { case .transaction: return "Undone"; case .cash: return "Voided" }
    }
    var cashLabel: String {
        let received: Int64
        let paid: Int64
        switch self {
        case .transaction(let value): received = value.receivedCents; paid = value.paidCents
        case .cash(_, let entry): received = entry.grossReceivedCents; paid = entry.paidCents
        }
        if received > 0 { return "+" + ShowBudgetMoney.decimal(received).money }
        if paid > 0 { return "−" + ShowBudgetMoney.decimal(paid).money }
        return "No cash"
    }
    var cardSummary: String {
        switch self {
        case .transaction(let value):
            let incoming = value.incoming.reduce(0) { $0 + $1.quantity }
            let outgoing = value.outgoing.reduce(0) { $0 + $1.quantity }
            return [incoming > 0 ? "\(incoming.formatted()) in" : nil,
                    outgoing > 0 ? "\(outgoing.formatted()) out" : nil].compactMap { $0 }.joined(separator: " · ")
        case .cash(_, let entry): return entry.listName ?? entry.note
        }
    }
    var searchText: String {
        switch self {
        case .transaction(let value):
            return ([value.showName, value.kind.title, value.incomingListName ?? ""] +
                    (value.incoming + value.outgoing).map { $0.card.name }).joined(separator: " ")
        case .cash(let show, let entry): return [show.name, entry.kind.title, entry.listName ?? "", entry.note].joined(separator: " ")
        }
    }
}

private func showCardSetLabel(_ card: CardCandidate) -> String {
    card.number.isEmpty ? card.set : card.set + " · #" + card.number
}

private func showViewError(_ error: Error) -> String {
    (error as? LocalizedError)?.errorDescription ?? "Local show inventory could not be prepared. Your saved stock is kept; retry."
}
