import SwiftUI
import SwiftData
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

    private var availableQuantity: Int {
        let included = Set(ShowWebsiteLocations.shared.availableLocations)
        return store.inventory.reduce(0) { total, item in
            total + item.allocatedLocations.intersection(included).reduce(0) { $0 + item.quantity(in: $1) }
        }
    }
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
                        if store.isLoaded && store.eligibleActiveShow == nil {
                            ShowRecordingSetupAction(store: store)
                        }
                        NavigationLink { ShowTransactionHistoryView(store: store) } label: {
                            ShowHomeRouteCard(title: "Transaction History", subtitle: "Receipts, card movements, and Undo",
                                              symbol: "clock.arrow.circlepath", color: .orange)
                        }.buttonStyle(.plain).accessibilityIdentifier("show.history")
                        NavigationLink { ShowProfitView(store: store) } label: {
                            ShowHomeRouteCard(title: "Sales & Profit", subtitle: "Sales, costs, and profit by show",
                                              symbol: "chart.bar.fill", color: .green)
                        }.buttonStyle(.plain).accessibilityIdentifier("show.profit")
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
    @State private var selectedLocation: ShowInventoryLocation
    @State private var selectedSourceID: ShowInventorySource.ID?
    @State private var selectedSourceName: String?
    @AppStorage("showInventorySort") private var sortPreference = ShowInventorySort.nameAscending.rawValue
    @State private var gamePreferences = InventoryGamePreferences.shared
    @State private var seedError: String?
    @State private var showingTransaction = false
    @State private var selectingTransaction = false
    @State private var pendingScans: [ShowInventoryLocation: Int] = [:]
    @State private var choosingMove = false
    @State private var movingItem: ShowInventoryItem?
    @State private var expandedGroups: Set<ShowInventoryGroup.ID> = []
    @State private var transactionQuantities: [UUID: Int] = [:]

    init(store: ShowBudgetStore = .shared, initialGame: String? = nil, initialSourceID: ShowInventorySource.ID? = nil,
         initialSourceName: String? = nil, initialLocation: ShowInventoryLocation = .topLoaders) {
        _store = State(initialValue: store)
        _initialGameOverride = State(initialValue: initialGame)
        _selectedLocation = State(initialValue: initialLocation)
        _selectedSourceID = State(initialValue: initialSourceID)
        _selectedSourceName = State(initialValue: initialSourceName)
    }

    private var available: [ShowInventoryItem] {
        store.availableInventory(forSource: selectedSourceID, location: selectedLocation)
    }

    private var hasSavedScan: Bool { pendingScans[selectedLocation] != nil }
    private var pendingQuantity: Int { pendingScans[selectedLocation] ?? 0 }
    private var locations: [ShowInventoryLocation] { ShowWebsiteLocations.shared.availableLocations }
    private var moveDestinations: [ShowInventoryLocation] { locations.filter { $0 != selectedLocation } }
    private var fullCount: Int { store.inventory.reduce(0) { $0 + $1.quantity(in: selectedLocation) } }
    private enum InventoryRoute: Hashable { case scan, scans }
    @State private var actionRoute: InventoryRoute?
    @State private var choosingLocation = false
    @State private var manualAdd = false
    private struct ClearReview {
        let location: ShowInventoryLocation
        let count: Int
        let revision: ShowInventorySyncRevision
    }
    @State private var clearTarget: ClearReview?
    @State private var confirmingClear = false
    @State private var actionError: String?
    private var selectedSort: ShowInventorySort { ShowInventorySort(preference: sortPreference) }
    private var selectedInventoryGame: String { initialGameOverride ?? gamePreferences.selectedGame }
    private var gameInventory: [ShowInventoryItem] {
        InventoryGameFilter.filtered(available, game: selectedInventoryGame)
    }

    private var activityState: DiagnosticActivityState {
        .init(selectedCount: transactionQuantities.values.reduce(0, +),
            canProceed: store.isLoaded && !store.isSaving && store.eligibleActiveShow != nil && (!selectingTransaction || selectionIsAvailable),
            blockReason: !store.isLoaded ? .unavailable : store.isSaving ? .saving
                : store.eligibleActiveShow == nil ? .notActive : selectingTransaction && !selectionIsAvailable ? .invalidInput : .ready,
            cardCount: available.reduce(0) { $0 + $1.quantity })
    }

    var body: some View {
        Group {
            if locations.contains(selectedLocation) { inventoryList }
            else {
                ContentUnavailableView {
                    Label("Choose an inventory", systemImage: "shippingbox")
                } actions: {
                    NavigationLink("Choose Website Locations") { WebsiteLocationSettingsView(store: store) }
                }
            }
        }
        .accessibilityIdentifier("showInventory.screen")
        .navigationTitle("Show Inventory").navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .top, spacing: 0) { if locations.contains(selectedLocation) { inventorySummary } }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            TimelineView(ForegroundMinuteSchedule(enabled: visible && scenePhase == .active)) { _ in
                if choosingMove {
                    HStack {
                        Text("Choose a card to move.").font(.subheadline)
                        Spacer()
                        Button("Cancel") { choosingMove = false }.frame(minHeight: 44)
                    }.padding(.horizontal).background(.bar)
                } else if locations.contains(selectedLocation) {
                    transactionAction
                }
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
                NavigationLink {
                    CardShowInventoryView(workingStore: store, initialGame: selectedInventoryGame, inventoryLocation: selectedLocation)
                } label: { Label("Scan Lists", systemImage: "list.bullet.rectangle") }
                    .disabled(!locations.contains(selectedLocation))
                    .accessibilityLabel("Scan Lists and Rescan")
                    .accessibilityIdentifier("showInventory.importSnapshot")
            }
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { sourcePriceTags } label: {
                    Label("Price Tags", systemImage: "printer")
                }.disabled(!locations.contains(selectedLocation)).accessibilityIdentifier("showInventory.priceTags")
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { endSearchEditing() }.fixedSize().frame(minWidth: 64, minHeight: 44)
                    .accessibilityIdentifier("showInventory.keyboardDone")
            }
        }
        .onChange(of: store.lastInventoryRescanID(in: selectedLocation)) { _, _ in
            showingTransaction = false
            selectingTransaction = false
            transactionQuantities.removeAll()
            movingItem = nil
        }
        .sheet(isPresented: $showingTransaction) {
            ShowTransactionForm(store: store, initialQuantities: transactionQuantities, confirmingSelection: true,
                                inventoryLocation: selectedLocation,
                                onSelectionChanged: { transactionQuantities = $0 }) {
                transactionQuantities.removeAll(); selectingTransaction = false
            }
        }
        .sheet(item: $movingItem) { item in
            if let first = moveDestinations.first {
                ShowInventoryMoveSheet(item: item, store: store, from: selectedLocation, source: selectedSourceID,
                                       onMoved: { choosingMove = false }, to: first)
            }
        }
        .onAppear {
            visible = true
            let mirrors = (try? CardShowInventoryService.importedLists(context: context)) ?? []
            ShowWebsiteLocations.shared.restoreBindings(store: store, mirrors: mirrors)
            if let first = locations.first, !locations.contains(selectedLocation) { selectedLocation = first }
            if locations.contains(selectedLocation) { seedInventory() }
            refreshPendingScans()
            DiagnosticLog.shared.activity(.screen, screen: .inventory, state: activityState)
        }
        .onChange(of: locations) { _, choices in
            if !choices.contains(selectedLocation) {
                choosingMove = false
                movingItem = nil
                transactionQuantities.removeAll()
                selectingTransaction = false
                if let first = choices.first { selectedLocation = first }
            }
            refreshPendingScans()
        }
        .navigationDestination(item: $actionRoute) { route in
            switch route {
            case .scan:
                CardShowInventoryView(workingStore: store, initialGame: selectedInventoryGame, entry: .newScan,
                                      inventoryLocation: selectedLocation)
            case .scans:
                CardShowInventoryView(workingStore: store, initialGame: selectedInventoryGame, inventoryLocation: selectedLocation)
            }
        }
        .sheet(isPresented: $choosingLocation) { locationBrowser }
        .sheet(isPresented: $manualAdd) {
            ShowInventoryManualAddView(store: store, location: selectedLocation, destinationName: selectedLocation.title,
                                       game: selectedInventoryGame)
        }
        .confirmationDialog("Clear \(clearTarget?.location.title ?? "inventory")?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear Inventory", role: .destructive) {
                guard let review = clearTarget, review.location == selectedLocation, locations.contains(review.location) else { return }
                guard ShowInventorySyncRevision(store: store, websiteLocation: review.location) == review.revision else {
                    actionError = "This inventory changed. Review its current count before clearing it."
                    return
                }
                do { try store.clearInventory(in: review.location) }
                catch { actionError = showViewError(error) }
            }.accessibilityIdentifier("showInventory.confirmClearInventory")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Remove all \((clearTarget?.count ?? 0).formatted()) copies from this inventory on this iPhone, across every game and source. Your TCGTracking stock and saved lists are kept.")
        }
        .failureAlert($actionError)
        .onChange(of: activityState) { _, state in DiagnosticLog.shared.activity(.state, screen: .inventory, state: state) }
        .onDisappear { visible = false; DiagnosticLog.shared.activity(.exit, screen: .inventory) }
    }

    private var inventoryList: some View {
        let groups = selectedSort.groups(gameInventory, search: search)
        let lastPrinted = InventoryLabelBatch.lastPrintedTexts(in: store, location: selectedLocation, sourceID: selectedSourceID,
            items: groups.flatMap(\.lots), approvals: .shared, queueEntries: LabelPrintQueue.shared.entries)
        return List {
            if !selectingTransaction && !choosingMove && store.isLoaded { inventoryActions }
            if hasSavedScan && pendingQuantity > 0 {
                Section("Unfinished scan") {
                    NavigationLink {
                        CardShowInventoryView(workingStore: store, initialGame: selectedInventoryGame, entry: .pendingList,
                                              inventoryLocation: selectedLocation)
                    } label: {
                        LabeledContent("View Scan List", value: "\(pendingQuantity.formatted()) pending")
                    }
                    .accessibilityIdentifier("showInventory.pendingList")
                }
            }
            if !selectingTransaction && !choosingMove && store.isLoaded {
                Section("Export and print") {
                    if selectedSourceID != nil {
                        NavigationLink { sourcePriceTags } label: {
                            Label("Print Price Tags for This Source", systemImage: "tag")
                        }.accessibilityIdentifier("showInventory.printSourceTags")
                    }
                    NavigationLink {
                        ShowInventoryExportView(store: store, pendingQuantity: pendingScans[selectedLocation],
                                                inventoryLocation: selectedLocation)
                    } label: {
                        Label("Export \(selectedLocation.title) CSV", systemImage: "doc")
                    }.accessibilityIdentifier("showInventory.exportLocation")
                    NavigationLink {
                        ShowInventoryExportView(store: store, pendingQuantity: pendingScans[selectedLocation],
                                                inventoryLocation: selectedLocation, format: .tcgTracking)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Label("Export for TCGTracking", systemImage: "square.and.arrow.up")
                            Text(selectedLocation.title).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("showInventory.exportTCGTracking")
                    .accessibilityHint("Review stock across all games for \(selectedLocation.title).")
                }
            }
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
            if store.isLoaded && available.isEmpty && selectedSourceID != nil {
                Section {
                    ContentUnavailableView("No available copies in this source", systemImage: "tray",
                        description: Text("Choose another source or All Working Inventory to see other cards."))
                }
            } else if store.isLoaded && available.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("No cards in \(selectedLocation.title)", systemImage: "shippingbox")
                    } description: {
                        Text("Source an existing inventory or add your first card.")
                    }
                }
            } else if store.isLoaded && groups.isEmpty {
                Section {
                    if gameInventory.isEmpty {
                        ContentUnavailableView("No cards for this game", systemImage: "rectangle.stack",
                            description: Text("Choose another game or All Games to view your available stock."))
                    } else { ContentUnavailableView.search(text: search) }
                }
            } else if store.isLoaded {
                Section {
                    ForEach(groups) { group in
                        if group.lots.count == 1 {
                            lotRow(group.representative, skuLabel: group.skuLabel, lastPrinted: lastPrinted[group.representative.id])
                        } else {
                            groupHeader(group, lastPrinted: lastPrinted)
                            if expandedGroups.contains(group.id) {
                                ForEach(group.lots) { item in
                                    lotRow(item, skuLabel: nil, lastPrinted: lastPrinted[item.id], showsLotDetails: true)
                                }
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("Available cards")
                        Spacer()
                        if !selectingTransaction && !moveDestinations.isEmpty {
                            Button(choosingMove ? "Done" : "Move Cards") {
                                endSearchEditing()
                                choosingMove.toggle()
                            }.frame(minHeight: 44).buttonStyle(.borderless).textCase(nil)
                                .accessibilityIdentifier("showInventory.moveCards")
                        }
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

    private var inventoryActions: some View {
        Section {
            NavigationLink {
                CardShowInventoryView(workingStore: store, initialGame: selectedInventoryGame, entry: .website,
                                      inventoryLocation: selectedLocation) { location in
                    if locations.contains(location), location != selectedLocation { switchLocation(to: location) }
                }
            } label: { Label("Source from TCGTracking", systemImage: "arrow.down.circle") }
                .accessibilityIdentifier("showInventory.fromWebsite")
            NavigationLink {
                ShowInventorySourceFromListView(store: store, location: selectedLocation, destinationName: selectedLocation.title)
            } label: { Label("Source from List", systemImage: "list.bullet") }
                .accessibilityIdentifier("showInventory.fromList")
            Menu {
                Button("Add Manually", systemImage: "magnifyingglass") { manualAdd = true }
                Button(hasSavedScan ? "Continue Scanning" : "Scan Cards", systemImage: "viewfinder") { actionRoute = .scan }
                    .accessibilityIdentifier("showInventory.scanMore")
                Button("Scan Lists and Rescan") { actionRoute = .scans }
            } label: { Label("Add New Cards", systemImage: "plus.circle") }
                .accessibilityIdentifier("showInventory.addCards")
            Button(role: .destructive) {
                clearTarget = .init(location: selectedLocation, count: fullCount,
                                    revision: ShowInventorySyncRevision(store: store, websiteLocation: selectedLocation))
                confirmingClear = true
            } label: {
                Label("Clear Inventory", systemImage: "trash")
            }.disabled(fullCount == 0 || store.isSaving).accessibilityIdentifier("showInventory.clearInventory")
        }
    }

    private func groupHeader(_ group: ShowInventoryGroup, lastPrinted: [UUID: String]) -> some View {
        let expanded = expandedGroups.contains(group.id)
        let selected = group.lots.reduce(0) { $0 + (transactionQuantities[$1.id] ?? 0) }
        let selectedText = selectingTransaction && selected > 0 ? " · \(selected.formatted()) selected" : ""
        let tags = group.lots.compactMap { lastPrinted[$0.id] }
        let commonTag = tags.count == group.lots.count && Set(tags).count == 1 ? tags.first : nil
        let sticker = commonTag ?? (tags.isEmpty ? nil : "See acquisition lots")
        return Button {
            if expanded { expandedGroups.remove(group.id) } else { expandedGroups.insert(group.id) }
        } label: {
            HStack(spacing: 10) {
                ShowWorkingInventoryRow(item: group.representative,
                    origin: "\(group.lots.count.formatted()) acquisition lots" + selectedText,
                    lastPrinted: sticker, lastPrintedTitle: "Last printed per lot", skuLabel: group.skuLabel, displayedQuantity: group.quantity,
                    accessibilitySuffix: "group." + group.accessibilityID)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityHint(expanded ? "Hide the acquisition lots." : "Show each acquisition lot and its available copies.")
            .accessibilityIdentifier("showInventory.group." + group.accessibilityID)
    }

    @ViewBuilder private func lotRow(_ item: ShowInventoryItem, skuLabel: String?, lastPrinted: String?, showsLotDetails: Bool = false) -> some View {
        let row = ShowWorkingInventoryRow(item: item, origin: store.inventorySource(forLotID: item.id)?.name ?? item.originTitle,
                                          lastPrinted: lastPrinted, skuLabel: skuLabel, showsLotDetails: showsLotDetails)
        if selectingTransaction {
            transactionSelectionRow(item, row: row)
        } else if choosingMove {
            Button { movingItem = item } label: { row }.buttonStyle(.plain)
                .accessibilityHint("Choose a destination and how many copies to move.")
                .accessibilityIdentifier("showInventory.item." + item.id.uuidString)
        } else {
            NavigationLink {
                CardResearchView(card: item.recountCard, initialSection: .market, context: .showInventory(item.id, store, selectedLocation))
            } label: { row }.accessibilityIdentifier("showInventory.item." + item.id.uuidString)
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if !moveDestinations.isEmpty {
                        Button { movingItem = item } label: { Label("Move", systemImage: "arrow.left.arrow.right") }.tint(.indigo)
                    }
                }
        }
    }

    private var sourcePriceTags: some View {
        PriceTagsView(store: store, initialSourceID: selectedSourceID, initialGame: selectedInventoryGame,
                      initialSourceName: selectedSourceName, inventoryLocation: selectedLocation)
    }

    private var inventorySummary: some View {
        VStack(alignment: .leading, spacing: 4) {
            locationPicker
            if fullCount > 0 || selectedSourceID != nil || !search.isEmpty { inventoryFilters }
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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    @ViewBuilder private var inventoryFilters: some View {
        Picker("Game", selection: Binding(get: { selectedInventoryGame }, set: { game in
            endSearchEditing()
            expandedGroups.removeAll()
            initialGameOverride = nil
            gamePreferences.selectedGame = game
        })) {
            Text("All Games").tag("")
            ForEach(InventoryGameFilter.games(in: available, including: selectedInventoryGame), id: \.self) { game in
                Text(game).tag(game)
            }
        }.pickerStyle(.menu).accessibilityIdentifier("showInventory.game")
        InventorySourcePicker(sources: store.availableInventorySources(in: selectedLocation), selection: Binding(get: { selectedSourceID }, set: { id in
            endSearchEditing()
            expandedGroups.removeAll()
            selectedSourceName = id.flatMap { store.inventorySource(id: $0)?.name }
            selectedSourceID = id
        }), unavailableName: selectedSourceName, identifier: "showInventory.sourceFilter")
            .disabled(selectingTransaction)
        inventoryLookup
    }

    @ViewBuilder private var locationPicker: some View {
        if locations.count > 2 || ShowWebsiteLocations.shared.hasConfiguredWebsiteLocations {
            Button {
                endSearchEditing()
                choosingLocation = true
            } label: {
                HStack {
                    Label(selectedLocation.title, systemImage: "folder")
                        .font(.headline)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold))
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .disabled(selectingTransaction)
            .accessibilityLabel("Choose inventory")
            .accessibilityValue(selectedLocation.title)
            .accessibilityIdentifier("showInventory.chooseLocation")
        } else {
            HStack(spacing: 6) {
                ForEach(locations) { location in
                    let selected = selectedLocation == location
                    let count = store.inventory.reduce(0) { $0 + $1.quantity(in: location) }
                    Button {
                        switchLocation(to: location)
                    } label: {
                        VStack(spacing: 1) {
                            Text(location.title).font(.subheadline.weight(.semibold))
                            Text("\(count.formatted()) \(count == 1 ? "card" : "cards")").font(.caption).monospacedDigit()
                        }.frame(maxWidth: .infinity, minHeight: 44)
                            .foregroundStyle(selected ? Color.white : Color.primary)
                            .background(selected ? Color.indigo : Color(uiColor: .tertiarySystemFill),
                                        in: RoundedRectangle(cornerRadius: 9))
                    }.buttonStyle(.plain)
                        .accessibilityLabel(location.title)
                        .accessibilityValue("\(count.formatted()) \(count == 1 ? "card" : "cards")")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("showInventory.location." + location.rawValue)
                }
            }.disabled(selectingTransaction)
        }
    }

    private var locationBrowser: some View {
        NavigationStack {
            ShowInventoryLocationBrowser(store: store, locations: locations, selected: selectedLocation) { location in
                guard !selectingTransaction, locations.contains(location) else { return }
                switchLocation(to: location)
                choosingLocation = false
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { choosingLocation = false } }
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        WebsiteLocationSettingsView(store: store)
                    } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Manage Website Locations")
                        .accessibilityIdentifier("showInventory.manageLocations")
                }
            }
        }
    }

    private func switchLocation(to location: ShowInventoryLocation) {
        endSearchEditing()
        choosingMove = false
        expandedGroups.removeAll()
        selectedLocation = location
        seedInventory()
    }

    private var inventoryLookup: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Name, set, card number, or SKU", text: $search)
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
            if hasSavedScan && !selectingTransaction {
                NavigationLink {
                    CardShowInventoryView(workingStore: store, initialGame: selectedInventoryGame, entry: .scanner,
                                          inventoryLocation: selectedLocation)
                } label: {
                    Label("Continue Scanning", systemImage: "viewfinder")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }.buttonStyle(.bordered)
                    .disabled(!store.isLoaded || store.isSaving || LabelPrintQueue.shared.isPrinting ||
                              NiimbotPrinter.shared.isPrinting || NiimbotPrinter.shared.isConfiguringPaper)
                    .accessibilityIdentifier("showInventory.resumeScan")
                    .accessibilityHint("Resume your unfinished \(selectedLocation.title) scan.")
            }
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
            if !store.isLoaded {
                Text("Load your show data to record transactions.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if store.eligibleActiveShow == nil {
                ShowRecordingSetupAction(store: store)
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
            quantity > 0 && store.availableInventoryQuantity(forLotID: id, source: selectedSourceID, location: selectedLocation) >= quantity
        }
    }

    private func transactionSelectionRow(_ item: ShowInventoryItem, row: ShowWorkingInventoryRow) -> some View {
        let selected = transactionQuantities[item.id] ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                if transactionQuantities[item.id] != nil { transactionQuantities.removeValue(forKey: item.id) }
                else { transactionQuantities[item.id] = 1 }
                DiagnosticLog.shared.activity(.action, screen: .inventory, action: .selectCard, state: activityState)
            } label: {
                HStack(spacing: 12) {
                    row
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

    private func seedInventory() {
        do {
            try ShowInventoryBridge.seedFromImportedList(context: context, store: store, websiteLocation: selectedLocation)
            seedError = nil
        } catch { seedError = showViewError(error) }
    }

    private func refreshPendingScans() {
        var counts: [ShowInventoryLocation: Int] = [:]
        for location in locations {
            do { counts[location] = try ShowInventoryScanDraft.savedPreview(store: store, location: location)?.newQuantity }
            catch {
                if ShowInventoryScanDraft.hasSavedDraft(store: store, location: location) { counts[location] = 0 }
            }
        }
        pendingScans = counts
    }
}

@MainActor private struct ShowInventoryMoveSheet: View {
    @Environment(\.dismiss) private var dismiss
    let item: ShowInventoryItem
    let store: ShowBudgetStore
    let from: ShowInventoryLocation
    let source: ShowInventorySource.ID?
    let onMoved: () -> Void
    @State var to: ShowInventoryLocation
    @State private var quantityText = "1"
    @State private var error: String?

    private var available: Int {
        store.availableInventoryQuantity(forLotID: item.id, source: source, location: from)
    }

    private var quantity: Int? {
        guard let value = Int(quantityText), value > 0, value <= available else { return nil }
        return value
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(item.card.name).font(.headline)
                    Text([showCardSetLabel(item.card), item.card.identity.printing, item.card.identity.condition,
                          item.card.identity.language].joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                    LabeledContent("From", value: from.title)
                    Picker("To", selection: $to) {
                        ForEach(ShowWebsiteLocations.shared.availableLocations.filter { $0 != from }) { place in
                            Text(place.title).tag(place)
                        }
                    }.accessibilityIdentifier("showInventory.move.destination")
                    LabeledContent("Acquisition lot", value: String(item.id.uuidString.prefix(8)))
                    LabeledContent("Source", value: store.inventorySource(forLotID: item.id)?.name ?? item.originTitle)
                    LabeledContent("Available to move", value: available.formatted())
                }
                Section("Copies to move") {
                    TextField("Quantity", text: $quantityText)
                        .keyboardType(.numberPad).accessibilityIdentifier("showInventory.move.quantity")
                    if available > 1 {
                        HStack {
                            Button("Move all \(available.formatted())") { quantityText = String(available) }
                                .buttonStyle(.borderless)
                            Spacer()
                            Stepper("Adjust quantity", value: Binding(get: { quantity ?? 1 }, set: { quantityText = String($0) }),
                                    in: 1...available).labelsHidden()
                        }
                    }
                }
                if let error { Text(error).foregroundStyle(.orange) }
            }
            .navigationTitle("Move Cards").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Move") {
                        guard let quantity, ShowWebsiteLocations.shared.availableLocations.contains(from),
                              ShowWebsiteLocations.shared.availableLocations.contains(to) else { return }
                        do {
                            try store.moveInventory(itemID: item.id, quantity: quantity, from: from, to: to)
                            onMoved()
                            dismiss()
                        } catch { self.error = showViewError(error) }
                    }.disabled(!store.isLoaded || store.isSaving || quantity == nil)
                        .accessibilityIdentifier("showInventory.move.confirm")
                }
            }
        }
    }
}

private struct ShowInventoryTransactionSelectionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

@MainActor private struct ShowWorkingInventoryRow: View {
    let item: ShowInventoryItem
    let origin: String
    let lastPrinted: String?
    var lastPrintedTitle = "Last printed"
    var skuLabel: String? = nil
    var displayedQuantity: Int? = nil
    var accessibilitySuffix: String? = nil
    var showsLotDetails = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ShowInventoryArtwork(card: item.card, width: 48, context: .thumbnail)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.card.name).font(.subheadline.weight(.semibold))
                Text(showCardSetLabel(item.card)).font(.caption).foregroundStyle(.secondary)
                Text([item.card.identity.printing, item.card.identity.condition, item.card.identity.language, skuLabel]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption2).foregroundStyle(.secondary)
                Text(origin)
                    .font(.caption2.weight(.medium)).foregroundStyle(.indigo)
                    .accessibilityIdentifier("showInventory.origin." + (accessibilitySuffix ?? item.id.uuidString))
                if showsLotDetails {
                    let cost = item.remainingCostCents.map { "Cost " + ShowBudgetMoney.decimal($0).money + " for these copies" } ?? "Cost unknown"
                    Text("Lot \(String(item.id.uuidString.prefix(8))) · \(item.acquiredAt.formatted(date: .abbreviated, time: .shortened)) · \(cost)")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                HStack {
                    Text(item.card.marketPrice?.money ?? "Market unavailable").font(.caption.weight(.medium)).monospacedDigit()
                    Spacer(minLength: 8)
                    Text("Qty \((displayedQuantity ?? item.quantity).formatted())").font(.caption.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(.indigo)
                }
                if let lastPrinted {
                    Label("\(lastPrintedTitle): \(lastPrinted)", systemImage: "tag")
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary).monospacedDigit()
                        .accessibilityIdentifier("showInventory.lastPrintedTag." + (accessibilitySuffix ?? item.id.uuidString))
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 5).padding(.leading, showsLotDetails ? 16 : 0)
    }
}

@MainActor struct ShowWorkingInventoryDetailView: View {
    @Environment(\.modelContext) private var context
    let itemID: UUID
    let store: ShowBudgetStore
    var inventoryLocation: ShowInventoryLocation? = nil
    @State private var tagApprovals = TagApprovalStore.shared
    @State private var showingCostEditor = false
    @State private var showingLabel = false
    @State private var returnToPriceTagsAfterPrinting = false
    @State private var showingPriceTagsAfterPrinting = false
    private var item: ShowInventoryItem? { store.inventory.first { $0.id == itemID } }
    private var location: ShowInventoryLocation {
        if let inventoryLocation { return inventoryLocation }
        let allocated = item?.allocatedLocations ?? []
        return ShowWebsiteLocations.shared.availableLocations.first(where: allocated.contains)
            ?? allocated.inDisplayOrder.first ?? .legacyDefault
    }

    private func lastPrinted(for item: ShowInventoryItem) -> String? {
        guard let locatedItem = item.projected(in: location) else { return nil }
        return InventoryLabelBatch.lastPrintedTexts(in: store, location: location, sourceID: nil, items: [locatedItem],
            approvals: tagApprovals, queueEntries: LabelPrintQueue.shared.entries)[item.id]
    }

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
                    LabeledContent("Stock location", value: location.title)
                    if let sku = ShowInventoryCSVExport.storedSKU(for: item.recountCard) {
                        LabeledContent("SKU", value: sku)
                    }
                    LabeledContent("Available quantity", value: item.quantity(in: location).formatted())
                    if let printed = lastPrinted(for: item) {
                        LabeledContent("Last printed tag", value: printed)
                            .monospacedDigit().accessibilityIdentifier("inventory.lastPrintedTag")
                    }
                }
                Section("Cost & acquisition") {
                    LabeledContent("Inventory origin", value: item.originTitle)
                        .accessibilityIdentifier("inventory.origin")
                    if let source = store.inventorySource(forLotID: item.id), source.id != .unattributed {
                        LabeledContent("Source", value: source.name)
                    }
                    LabeledContent("Cost of remaining lot", value: item.remainingCostCents.map { ShowBudgetMoney.decimal($0).money } ?? "Cost unknown")
                        .monospacedDigit().accessibilityIdentifier("inventory.cost")
                    Text("Total cost for \(item.quantity.formatted()) remaining \(item.quantity == 1 ? "copy" : "copies") across all inventories · USD")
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
                        .disabled(!store.isLoaded || !ShowWebsiteLocations.shared.availableLocations.contains(location) || (item?.quantity(in: location) ?? 0) <= 0)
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
            let stock = store.inventory(in: location)
            InventoryLabelFlowView(inventory: stock, initialInventoryID: itemID,
                marketQuotes: TagPricingContext.currentQuotes(inventory: stock, context: context, location: location, store: store),
                inventoryStore: store, inventoryLocation: location,
                onPrintingCompleted: {
                    returnToPriceTagsAfterPrinting = true
                    showingLabel = false
                })
        }
        .navigationDestination(isPresented: $showingPriceTagsAfterPrinting) { PriceTagsView(store: store, inventoryLocation: location) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ShowInventoryQuickSellAction(itemID: itemID, store: store, inventoryLocation: location)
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
    let inventoryLocation: ShowInventoryLocation
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false
    @State private var showingTransaction = false
    private var quantity: Int { store.availableInventoryQuantity(forLotID: itemID, source: nil, location: inventoryLocation) }
    private var locationIsIncluded: Bool { ShowWebsiteLocations.shared.availableLocations.contains(inventoryLocation) }

    var body: some View {
        TimelineView(ForegroundMinuteSchedule(enabled: visible && scenePhase == .active)) { _ in action }
            .sheet(isPresented: $showingTransaction) {
                ShowTransactionForm(store: store, initialKind: .sale, initialInventoryID: itemID, inventoryLocation: inventoryLocation)
            }
            .onAppear { visible = true }
            .onDisappear { visible = false }
    }

    private var action: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                guard locationIsIncluded, store.isLoaded, store.eligibleActiveShow != nil, quantity > 0 else { return }
                showingTransaction = true
            } label: {
                Label("Sell This Card", systemImage: "cart.fill")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!locationIsIncluded || !store.isLoaded || store.eligibleActiveShow == nil || quantity <= 0)
            .accessibilityIdentifier("quickSell.sell")
            if !store.isLoaded {
                Text("Load your show data to record a sale.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if !locationIsIncluded {
                Text("Select this inventory in Settings to record a sale.").font(.caption).foregroundStyle(.secondary)
            } else if quantity <= 0 {
                Text("This card is no longer available in \(inventoryLocation.title).")
                    .font(.caption).foregroundStyle(.secondary)
            } else if store.eligibleActiveShow == nil {
                ShowRecordingSetupAction(store: store)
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
