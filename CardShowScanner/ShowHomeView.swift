import SwiftUI
import SwiftData
import UIKit

/// Show activity uses local working stock; the imported website list remains a source snapshot.
@MainActor struct ShowHomeView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @State private var store: ShowBudgetStore
    @State private var showingTransaction = false
    @State private var recentTransactionID: UUID?
    @State private var seedError: String?
    @State private var isVisible = false

    private let onOpenScan: (() -> Void)?

    init(store: ShowBudgetStore? = nil, onOpenScan: (() -> Void)? = nil) {
        _store = State(initialValue: store ?? .shared)
        self.onOpenScan = onOpenScan
    }

    private var standalone: Bool { ShowWebsiteLocations.shared.usesStandaloneInventory }

    private var availableQuantity: Int {
        store.availableCopies(in: ShowWebsiteLocations.shared.availableLocations)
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
                    recordAction
                    salesRoutes
                    Text("Show tools").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    preparationRoutes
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
        .quickFeedback(.inventory, screen: "Show")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ShowRecentTransaction(store: store, transactionID: $recentTransactionID)
        }
        .sheet(isPresented: $showingTransaction) {
            ShowTransactionForm(store: store, initialKind: .sale, onRecorded: { recentTransactionID = $0 })
        }
        .onAppear {
            isVisible = true; seedInventory()
            DiagnosticLog.shared.activity(.screen, screen: .showHome, state: activityState)
        }
        .onChange(of: activityState) { _, state in DiagnosticLog.shared.activity(.state, screen: .showHome, state: state) }
        .onDisappear { isVisible = false; DiagnosticLog.shared.activity(.exit, screen: .showHome) }
    }

    @ViewBuilder private var recordAction: some View {
        Button {
            DiagnosticLog.shared.activity(.action, screen: .showHome, action: .recordTransaction, state: activityState)
            showingTransaction = true
        } label: {
            Label("Record Transaction", systemImage: "arrow.left.arrow.right")
                .font(.headline).frame(maxWidth: .infinity, minHeight: 44)
        }.buttonStyle(.borderedProminent).tint(.indigo)
            .disabled(!store.isLoaded || store.eligibleActiveShow == nil)
            .accessibilityHint("Sell, trade, or buy cards.")
            .accessibilityIdentifier("show.recordTransaction")
        if store.isLoaded && store.eligibleActiveShow == nil {
            ShowRecordingSetupAction(store: store)
        }
    }

    private var salesRoutes: some View {
        VStack(spacing: 0) {
            NavigationLink { ShowWorkingInventoryView(store: store) } label: {
                ShowHomeRouteCard(title: "Inventory", symbol: "shippingbox",
                                  detail: ShowInventorySelection.copyCount(availableQuantity) + " in local stock")
            }.accessibilityIdentifier("show.inventory")
            Divider()
            NavigationLink { PriceTagsView(store: store) } label: {
                ShowHomeRouteCard(title: "Price Tags", symbol: "tag")
            }.accessibilityIdentifier("show.priceTags")
            Divider()
            NavigationLink { ShowTransactionHistoryView(store: store) } label: {
                ShowHomeRouteCard(title: "Transaction History", symbol: "clock.arrow.circlepath")
            }.accessibilityIdentifier("show.history")
        }.buttonStyle(.plain)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }

    private var preparationRoutes: some View {
        VStack(spacing: 0) {
            NavigationLink { ShowReadinessView(store: store, onOpenScan: onOpenScan) } label: {
                ShowHomeRouteCard(title: "Ready for Show", symbol: "checkmark.circle")
            }.accessibilityIdentifier("show.readiness")
            if !standalone || !ShowPickListStore.shared.lists.isEmpty || !ShowPickListStore.shared.isLoaded {
                Divider()
                NavigationLink { ShowPickListsView() } label: {
                    ShowHomeRouteCard(title: "Pick Lists", symbol: "list.clipboard")
                }.accessibilityIdentifier("show.pickLists")
            }
            Divider()
            NavigationLink {
                CardShowInventoryView(workingStore: store, entry: .postShow)
            } label: {
                ShowHomeRouteCard(title: "Post-Show Count", symbol: "viewfinder")
            }.accessibilityIdentifier("show.postShowCount")
            Divider()
            NavigationLink { ShowProfitView(store: store) } label: {
                ShowHomeRouteCard(title: "Sales & Profit", symbol: "chart.bar")
            }.accessibilityIdentifier("show.profit")
        }.buttonStyle(.plain)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }

    private func seedInventory() {
        do { try ShowInventoryBridge.seedFromImportedList(context: context, store: store); seedError = nil }
        catch { seedError = showViewError(error) }
    }
}

private struct ShowHomeRouteCard: View {
    let title: String
    let symbol: String
    var detail: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.headline).foregroundStyle(.indigo)
                .frame(width: 24).accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(title).fixedSize()
                    Spacer()
                    if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary).fixedSize() }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                    if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                .foregroundStyle(.secondary).accessibilityHidden(true)
        }.padding(.horizontal, 16).padding(.vertical, 10).frame(minHeight: 54)
            .contentShape(Rectangle())
    }
}

@MainActor struct ShowWorkingInventoryView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var visible = false
    @State private var store: ShowBudgetStore
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @State private var initialGameOverride: String?
    @State private var selectedLocation: ShowInventoryLocation?
    @State private var showingLocationBrowser = false
    @State private var showingSettings = false
    @State private var checkingInventory = false
    @State private var restoredScope = false
    private let initialLocation: ShowInventoryLocation?
    @State private var selectedSourceID: ShowInventorySource.ID?
    @State private var selectedSourceName: String?
    @AppStorage("showInventorySort") private var sortPreference = ShowInventorySort.nameAscending.rawValue
    @State private var gamePreferences = InventoryGamePreferences.shared
    @State private var seedError: String?
    @State private var selecting = false
    @State private var choosingMove = false
    @State private var movingItem: ShowInventoryItem?
    @State private var expandedGroups: Set<ShowInventoryGroup.ID> = []
    @State private var quantities: [ShowInventorySelectionKey: Int] = [:]
    @State private var stockVersions: [ShowInventorySelectionKey: Int] = [:]
    @State private var review: Review?
    @State private var recentTransactionID: UUID?

    private enum Review: String, Identifiable {
        case transaction, tags, deletion
        var id: Self { self }
    }

    init(store: ShowBudgetStore? = nil, initialGame: String? = nil, initialSourceID: ShowInventorySource.ID? = nil,
         initialSourceName: String? = nil, initialLocation: ShowInventoryLocation? = nil) {
        _store = State(initialValue: store ?? .shared)
        _initialGameOverride = State(initialValue: initialGame)
        self.initialLocation = initialLocation
        _selectedLocation = State(initialValue: initialLocation ?? ShowWebsiteLocations.shared.lastBrowsedInventory)
        _selectedSourceID = State(initialValue: initialSourceID)
        _selectedSourceName = State(initialValue: initialSourceName)
    }

    private var available: [ShowInventoryItem] {
        if let selectedLocation {
            return store.availableInventory(forSource: selectedSourceID, location: selectedLocation)
        }
        return store.availableInventory(forSource: selectedSourceID, in: locations)
    }

    private var locations: [ShowInventoryLocation] { ShowWebsiteLocations.shared.availableLocations }
    private var moveDestinations: [ShowInventoryLocation] { locations.filter { $0 != selectedLocation } }
    private var browserTitle: String { selectedLocation?.title ?? "All Inventory" }

    private var scope: [ShowInventoryLocation] { selectedLocation.map { [$0] } ?? locations }
    private var selectedSort: ShowInventorySort { ShowInventorySort(preference: sortPreference) }
    private var selectedInventoryGame: String { initialGameOverride ?? gamePreferences.selectedGame }

    private var selectionIsAvailable: Bool {
        !quantities.isEmpty &&
        ShowInventorySelection.isAvailable(quantities, in: store, source: selectedSourceID, locations: Set(scope)) &&
        quantities.keys.allSatisfy { stockVersions[$0] == stockVersion($0) }
    }

    private func stockVersion(_ key: ShowInventorySelectionKey) -> Int {
        store.labelStockVersion(for: key.lotID, location: key.location).index
    }

    private var selection: Binding<[ShowInventorySelectionKey: Int]> {
        Binding(get: { quantities }, set: { updated in
            stockVersions = updated.reduce(into: [:]) { versions, entry in
                versions[entry.key] = stockVersions[entry.key] ?? stockVersion(entry.key)
            }
            quantities = updated
        })
    }

    private var activityState: DiagnosticActivityState {
        .init(selectedCount: quantities.values.reduce(0, +),
              canProceed: store.isLoaded && !store.isSaving && (!selecting || selectionIsAvailable),
              blockReason: !store.isLoaded ? .unavailable : store.isSaving ? .saving
                : selecting && !selectionIsAvailable ? .invalidInput : .ready,
              cardCount: available.reduce(0) { $0 + $1.quantity })
    }

    var body: some View {
        let stock = available
        let gameStock = InventoryGameFilter.filtered(stock, game: selectedInventoryGame)
        let groups = selectedSort.groups(gameStock, search: search)
        let total = gameStock.reduce(0) { $0 + $1.quantity }
        let searching = !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let matched = searching ? groups.reduce(0) { $0 + $1.quantity } : nil
        return Group {
            if !locations.isEmpty {
                VStack(spacing: 0) {
                    inventorySummary(total: total, matched: matched, hasStock: !stock.isEmpty)
                    inventoryList(hasStock: !stock.isEmpty, hasGameStock: !gameStock.isEmpty, groups: groups)
                }
            } else {
                ContentUnavailableView {
                    Label("Choose an inventory", systemImage: "shippingbox")
                } actions: {
                    NavigationLink("Choose Website Locations") { WebsiteLocationSettingsView(store: store) }
                }
            }
        }
        .navigationTitle("Show Inventory").navigationBarTitleDisplayMode(.inline)
        .quickFeedback(.inventory, screen: "Show Inventory")
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if choosingMove {
                HStack {
                    Text("Choose a card to move.").font(.subheadline)
                    Spacer()
                    Button("Cancel") { choosingMove = false }.frame(minHeight: 44)
                }.padding(.horizontal).background(.bar)
            } else if selecting {
                TimelineView(ForegroundMinuteSchedule(enabled: visible && scenePhase == .active)) { _ in
                    selectionActions(hidden: ShowInventorySelection.hiddenCopies(quantities, in: groups))
                }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !selecting && !choosingMove {
                    Button { endSearchEditing(); checkingInventory = true } label: { Image(systemName: "checklist") }
                        .accessibilityLabel("Post-Show Count").accessibilityIdentifier("showInventory.check")
                    Button { endSearchEditing(); showingSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Inventory Settings").accessibilityIdentifier("showInventory.settings")
                }
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { endSearchEditing() }.fixedSize().frame(minWidth: 64, minHeight: 44)
                    .accessibilityIdentifier("showInventory.keyboardDone")
            }
        }
        .navigationDestination(isPresented: $checkingInventory) {
            CardShowInventoryView(workingStore: store, initialGame: selectedInventoryGame, entry: .postShow,
                                  inventoryLocation: selectedLocation)
        }
        .navigationDestination(isPresented: $showingSettings) {
            ShowWorkingInventorySettingsView(store: store, selectedLocation: selectedLocation,
                game: Binding(get: { selectedInventoryGame }, set: { game in
                    initialGameOverride = nil
                    gamePreferences.selectedGame = game
                }), sourceID: $selectedSourceID, sourceName: $selectedSourceName, sortPreference: $sortPreference,
                onImportedAt: { location in
                    if selectedLocation != nil, selectedLocation != location { switchLocation(to: location) }
                }, onMove: { showingSettings = false; choosingMove = true })
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !selecting && !choosingMove {
                ShowRecentTransaction(store: store, transactionID: $recentTransactionID)
            }
        }
        .sheet(item: $review) { action in
            switch action {
            case .transaction:
                ShowTransactionForm(store: store, confirmingSelection: true, inventoryLocation: selectedLocation, pickedQuantities: quantities,
                                    sourceID: selectedSourceID, expectedStockVersions: stockVersions,
                                    onPickedSelectionChanged: checkoutSelectionChanged, onRecorded: { id in
                                        recentTransactionID = id
                                        finishSelection()
                                    })
            case .tags:
                InventoryLabelFlowView(selectedQuantities: quantities, inventoryStore: store, sourceID: selectedSourceID,
                                       sourceName: selectedSourceName, expectedStockVersions: stockVersions,
                                       onPrintingCompleted: finishSelection)
            case .deletion:
                ShowInventoryDeleteReview(store: store, quantities: quantities, sourceID: selectedSourceID,
                                          stockVersions: stockVersions, onDeleted: finishSelection)
            }
        }
        .sheet(item: $movingItem) { item in
            if let selectedLocation, let first = moveDestinations.first {
                ShowInventoryMoveSheet(item: item, store: store, from: selectedLocation, source: selectedSourceID,
                                       onMoved: { choosingMove = false }, to: first)
            }
        }
        .onAppear {
            visible = true
            seedInventory()
            if !restoredScope {
                let target = initialLocation ?? ShowWebsiteLocations.shared.lastBrowsedInventory
                selectedLocation = target.flatMap { locations.contains($0) ? $0 : nil }
                restoredScope = true
            }
            DiagnosticLog.shared.activity(.screen, screen: .inventory, state: activityState)
        }
        .onChange(of: locations) { _, choices in
            if let selectedLocation, !choices.contains(selectedLocation) { switchLocation(to: nil) }
            if !Set(quantities.keys.map(\.location)).isSubset(of: Set(choices)) { finishSelection() }
        }
        .onChange(of: selectedLocation.flatMap { store.lastInventoryRescanID(in: $0) }) { _, _ in
            movingItem = nil
            choosingMove = false
        }
        .sheet(isPresented: $showingLocationBrowser) { locationBrowser }
        .onChange(of: activityState) { _, state in DiagnosticLog.shared.activity(.state, screen: .inventory, state: state) }
        .onDisappear { visible = false; DiagnosticLog.shared.activity(.exit, screen: .inventory) }
    }

    private func inventoryList(hasStock: Bool, hasGameStock: Bool, groups: [ShowInventoryGroup]) -> some View {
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
            if store.isLoaded && !hasStock && selectedSourceID != nil {
                Section {
                    ContentUnavailableView("No available copies in this source", systemImage: "tray",
                        description: Text("Clear the source filter to see other cards."))
                }
            } else if store.isLoaded && !hasStock {
                Section {
                    ContentUnavailableView {
                        Label("No cards in \(browserTitle)", systemImage: "shippingbox")
                    } actions: {
                        Button("Open Inventory Settings") { endSearchEditing(); showingSettings = true }
                            .buttonStyle(.bordered)
                    }
                }
            } else if store.isLoaded && !hasGameStock {
                ContentUnavailableView("No cards for this game", systemImage: "rectangle.stack",
                    description: Text("Clear the game filter to see other cards."))
            } else if selecting && store.isLoaded {
                Section {
                    ShowInventorySelectionRows(store: store, groups: groups, locations: scope,
                                               search: search, showsLocations: selectedLocation == nil,
                                               staleKeys: Set(quantities.keys.filter { stockVersions[$0] != stockVersion($0) }),
                                               usesInventoryRowStyle: true, quantities: selection)
                }
            } else if store.isLoaded, let selectedLocation {
                scopedRows(in: selectedLocation, groups: groups)
            } else if store.isLoaded {
                Section {
                    ShowCombinedInventoryList(store: store, locations: locations, groups: groups,
                                              search: search, sourceID: selectedSourceID, onOpenLocation: { switchLocation(to: $0) })
                }
            }
        }.listStyle(.plain)
        .accessibilityIdentifier("showInventory.screen")
    }

    @ViewBuilder private func scopedRows(in selectedLocation: ShowInventoryLocation, groups: [ShowInventoryGroup]) -> some View {
        if groups.isEmpty { ContentUnavailableView.search(text: search) }
        else {
            let lastPrinted = InventoryLabelBatch.lastPrintedTexts(in: store, location: selectedLocation, sourceID: selectedSourceID,
                items: groups.flatMap(\.lots), approvals: .shared, queueEntries: LabelPrintQueue.shared.entries)
            Section {
                ForEach(groups) { group in
                    if group.lots.count == 1 {
                        lotRow(group.representative, skuLabel: group.skuLabel, lastPrinted: lastPrinted[group.representative.id], location: selectedLocation)
                    } else {
                        groupHeader(group, lastPrinted: lastPrinted)
                        if expandedGroups.contains(group.id) {
                            ForEach(group.lots) { item in
                                lotRow(item, skuLabel: nil, lastPrinted: lastPrinted[item.id], location: selectedLocation, showsLotDetails: true)
                            }
                        }
                    }
                }
            }
        }
    }

    private func groupHeader(_ group: ShowInventoryGroup, lastPrinted: [UUID: String]) -> some View {
        let expanded = expandedGroups.contains(group.id)
        let tags = group.lots.compactMap { lastPrinted[$0.id] }
        let commonTag = tags.count == group.lots.count && Set(tags).count == 1 ? tags.first : nil
        let sticker = commonTag ?? (tags.isEmpty ? nil : "See acquisition lots")
        return Button {
            if expanded { expandedGroups.remove(group.id) } else { expandedGroups.insert(group.id) }
        } label: {
            HStack(spacing: 10) {
                ShowWorkingInventoryRow(item: group.representative,
                    origin: nil,
                    lastPrinted: sticker, lastPrintedTitle: "Last printed per lot", skuLabel: group.skuLabel, displayedQuantity: group.quantity,
                    accessibilitySuffix: "group." + group.accessibilityID, usesInventoryRowStyle: true, lotCount: group.lots.count)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityHint(expanded ? "Hide the acquisition lots." : "Show each acquisition lot and its available copies.")
            .accessibilityIdentifier("showInventory.group." + group.accessibilityID)
    }

    @ViewBuilder private func lotRow(_ item: ShowInventoryItem, skuLabel: String?, lastPrinted: String?, location: ShowInventoryLocation, showsLotDetails: Bool = false) -> some View {
        let row = ShowWorkingInventoryRow(item: item, origin: showsLotDetails ? (store.inventorySource(forLotID: item.id)?.name ?? item.originTitle) : nil,
                                          lastPrinted: lastPrinted, skuLabel: skuLabel, showsLotDetails: showsLotDetails,
                                          usesInventoryRowStyle: true)
        if choosingMove {
            Button { movingItem = item } label: { row }.buttonStyle(.plain)
                .accessibilityHint("Choose a destination and how many copies to move.")
                .accessibilityIdentifier("showInventory.item." + item.id.uuidString)
        } else {
            NavigationLink {
                CardResearchView(card: item.recountCard, initialSection: .market, context: .showInventory(item.id, store, location))
            } label: { row }.accessibilityIdentifier("showInventory.item." + item.id.uuidString)
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if !moveDestinations.isEmpty {
                        Button { movingItem = item } label: { Label("Move", systemImage: "arrow.left.arrow.right") }.tint(.indigo)
                    }
                }
        }
    }

    private func inventorySummary(total: Int, matched: Int?, hasStock: Bool) -> some View {
        let unit = total == 1 ? "copy" : "copies"
        let countText = matched.map { "\($0.formatted()) of \(total.formatted()) \(unit)" }
            ?? "\(total.formatted()) \(unit) available"
        let filtering = selectedSourceID != nil || !selectedInventoryGame.isEmpty
        let showsScope = !dynamicTypeSize.isAccessibilitySize || !searchFocused
        let scopeLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(spacing: 8))
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                inventoryLookup
                if selecting {
                    Button { finishSelection() } label: {
                        Text("Cancel").frame(minWidth: 44, minHeight: 44)
                    }.accessibilityIdentifier("showInventory.cancelSelection")
                } else if !choosingMove && hasStock {
                    Button {
                        endSearchEditing()
                        selecting = true
                    } label: {
                        Text("Select").frame(minWidth: 44, minHeight: 44)
                    }.accessibilityIdentifier("showInventory.select")
                }
            }
            scopeLayout {
                if showsScope {
                    ShowInventoryScopePicker(locations: locations, selection: selectedLocation, onSelect: { switchLocation(to: $0) },
                                             onBrowse: { endSearchEditing(); showingLocationBrowser = true })
                        .tint(.indigo)
                        .disabled(selecting || choosingMove)
                }
                if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                Text(verbatim: countText)
                    .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("showInventory.quantity")
            }
            if filtering && showsScope {
                let source = selectedSourceID.flatMap { store.inventorySource(id: $0)?.name ?? selectedSourceName }
                HStack {
                    Text([selectedInventoryGame.isEmpty ? nil : selectedInventoryGame, source].compactMap { $0 }.joined(separator: " · "))
                        .lineLimit(2)
                        .accessibilityIdentifier("showInventory.activeFilters")
                    Spacer()
                    Button {
                        initialGameOverride = nil
                        gamePreferences.selectedGame = ""
                        selectedSourceID = nil
                        selectedSourceName = nil
                    } label: {
                        Text("Clear Filters").frame(minHeight: 44)
                    }.disabled(selecting || choosingMove)
                }.font(.footnote)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 6)
        .background(Color(uiColor: .systemBackground))
        .overlay(alignment: .bottom) { Divider() }
    }

    private var locationBrowser: some View {
        NavigationStack {
            ShowInventoryLocationBrowser(store: store, locations: locations, selected: selectedLocation,
                title: "Choose Inventory", onSelectAll: { switchLocation(to: nil); showingLocationBrowser = false }) { location in
                    switchLocation(to: location)
                    showingLocationBrowser = false
                }.toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showingLocationBrowser = false } }
                    ToolbarItem(placement: .topBarTrailing) {
                        NavigationLink { WebsiteLocationSettingsView(store: store) } label: { Image(systemName: "gearshape") }
                            .accessibilityLabel("Manage Website Locations").accessibilityIdentifier("showInventory.manageLocations")
                    }
                }
        }
    }

    private func switchLocation(to location: ShowInventoryLocation?) {
        guard location.map(locations.contains) ?? true else { return }
        endSearchEditing()
        choosingMove = false
        expandedGroups.removeAll()
        finishSelection()
        movingItem = nil
        selectedLocation = location
        if initialLocation == nil { ShowWebsiteLocations.shared.rememberBrowsedInventory(location) }
    }

    private var inventoryLookup: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Find a card or SKU", text: $search)
                .frame(minHeight: 44)
                .focused($searchFocused)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.search).onSubmit { endSearchEditing() }
                .accessibilityLabel("Look up inventory")
                .accessibilityHint("Search by name, set, card number or SKU.")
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

    private func selectionActions(hidden: Int) -> some View {
        let selected = quantities.values.reduce(0, +)
        let valid = selectionIsAvailable
        let market = valid ? ShowInventorySelection.marketValue(quantities, inventory: store.inventory) : nil
        return VStack(spacing: 6) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(ShowInventorySelection.copyCount(selected) + " selected")
                        .font(.subheadline.weight(.semibold)).accessibilityIdentifier("showInventory.selectedQuantity")
                    if selected > 0 && valid {
                        Text("Market value · " + (market?.money ?? "Incomplete"))
                            .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                            .accessibilityIdentifier("showInventory.selectedMarket")
                    }
                }
                Spacer(minLength: 0)
                if !dynamicTypeSize.isAccessibilitySize { clearSelectionButton }
                Menu {
                    if dynamicTypeSize.isAccessibilitySize {
                        transactionButton
                        tagButton
                        clearSelectionButton
                        Divider()
                    }
                    Button(role: .destructive) { beginReview(.deletion) } label: {
                        Label("Delete Copies…", systemImage: "trash")
                    }
                    .disabled(!store.isLoaded || store.isSaving || !valid)
                    .accessibilityIdentifier("showInventory.deleteSelected")
                } label: {
                    Image(systemName: "ellipsis.circle").font(.title3).frame(width: 44, height: 44)
                }.accessibilityLabel("Selection actions")
                    .accessibilityIdentifier("showInventory.selectionActions")
            }.padding(.horizontal)
            if hidden > 0 && selectionIsAvailable {
                Button("Show \(hidden.formatted()) hidden " + (hidden == 1 ? "copy" : "copies")) {
                    endSearchEditing()
                    search = ""
                    // Broaden only the local game filter. The chosen source
                    // and the user's global game preference remain untouched.
                    let gameStock = InventoryGameFilter.filtered(available, game: selectedInventoryGame)
                    let visible = Set(gameStock.map(\.id))
                    if quantities.keys.contains(where: { !visible.contains($0.lotID) }) {
                        initialGameOverride = ""
                    }
                }.frame(minHeight: 44)
                    .accessibilityIdentifier("showInventory.revealSelected")
            }
            if !quantities.isEmpty && !selectionIsAvailable {
                Text("Stock changed. Reselect the affected copies before continuing.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if !dynamicTypeSize.isAccessibilitySize {
                HStack(spacing: 12) {
                    tagButton.labelStyle(.iconOnly).buttonStyle(.bordered)
                    transactionButton.buttonStyle(.borderedProminent)
                }.tint(.indigo).padding(.horizontal)
            }
            if !quantities.isEmpty && store.eligibleActiveShow == nil {
                ShowRecordingSetupAction(store: store).padding(.horizontal)
            }
        }
        .padding(.bottom, 4).background(.bar)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("showInventory.selectionBar")
    }

    private var clearSelectionButton: some View {
        Button { selection.wrappedValue = [:] } label: {
            Text("Clear").frame(minWidth: 44, minHeight: 44)
        }.disabled(quantities.isEmpty).accessibilityIdentifier("showInventory.clearSelection")
    }

    private var transactionButton: some View {
        Button { beginReview(.transaction) } label: {
            Text("Start Transaction").font(.headline)
                .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44)
        }.disabled(store.eligibleActiveShow == nil || !store.isLoaded || store.isSaving || !selectionIsAvailable)
            .accessibilityIdentifier("showInventory.recordTransaction")
    }

    private var tagButton: some View {
        Button { beginReview(.tags) } label: {
            Label("Price Tags", systemImage: "tag")
                .frame(minWidth: 44, minHeight: 44)
        }.disabled(!store.isLoaded || store.isSaving || !selectionIsAvailable)
            .accessibilityIdentifier("showInventory.printSelected")
    }

    private func beginReview(_ action: Review) {
        guard store.isLoaded, !store.isSaving, selectionIsAvailable else { return }
        endSearchEditing()
        review = action
    }

    private func checkoutSelectionChanged(_ updated: [ShowInventorySelectionKey: Int]) {
        // Cancelling checkout returns the edited cart to Inventory. Expand
        // its scope without running the normal location-switch reset.
        if let selectedLocation, updated.keys.contains(where: { $0.location != selectedLocation }) {
            self.selectedLocation = nil
            expandedGroups.removeAll()
        }
        selection.wrappedValue = updated
    }

    private func finishSelection() {
        review = nil
        selecting = false
        quantities.removeAll()
        stockVersions.removeAll()
    }

    private func endSearchEditing() {
        searchFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func seedInventory() {
        do {
            try ShowInventoryBridge.seedFromImportedList(context: context, store: store)
            seedError = nil
        } catch { seedError = showViewError(error) }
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

@MainActor struct ShowWorkingInventoryRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let item: ShowInventoryItem
    let origin: String?
    let lastPrinted: String?
    var lastPrintedTitle = "Last printed"
    var skuLabel: String? = nil
    var displayedQuantity: Int? = nil
    var accessibilitySuffix: String? = nil
    var showsLotDetails = false
    var usesInventoryRowStyle = false
    var stockByLocation: (text: String, accessibilityID: String)? = nil
    var lotCount: Int? = nil

    private var quantity: String { "Qty \((displayedQuantity ?? item.quantity).formatted())" }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ShowInventoryArtwork(card: item.card, width: 48, context: .thumbnail)
            if usesInventoryRowStyle { inventoryContent }
            else { standardContent }
        }
        .frame(minHeight: 44, alignment: .leading)
        .padding(.vertical, usesInventoryRowStyle ? 6 : 5)
        .padding(.leading, showsLotDetails ? 16 : 0)
    }

    private var copyCount: some View {
        Text(ShowInventorySelection.copyCount(displayedQuantity ?? item.quantity))
            .font(.caption.weight(.semibold)).monospacedDigit().foregroundStyle(.indigo)
            .accessibilityLabel(quantity)
    }

    private var inventoryContent: some View {
        VStack(alignment: .leading, spacing: 5) {
            if dynamicTypeSize.isAccessibilitySize {
                cardIdentity
                marketPrice
                copyCount
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    cardIdentity.frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .trailing, spacing: 4) {
                        marketPrice
                        copyCount
                    }.frame(maxWidth: 112, alignment: .trailing)
                }
            }
            if let stockByLocation {
                Text(stockByLocation.text).font(.caption).foregroundStyle(.secondary)
                    .accessibilityLabel("Stock by location. \(stockByLocation.text)")
                    .accessibilityIdentifier(stockByLocation.accessibilityID)
            }
            if let lotCount {
                Text("\(lotCount.formatted()) acquisition lots").font(.caption).foregroundStyle(.secondary)
            }
            acquisitionDetails
            sticker
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var cardIdentity: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(item.card.name).font(usesInventoryRowStyle ? .body.weight(.semibold) : .subheadline.weight(.semibold))
            Text(showCardSetLabel(item.card)).font(.caption).foregroundStyle(.secondary)
            Text([item.card.identity.printing, item.card.identity.condition, item.card.identity.language, skuLabel]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var marketPrice: some View {
        let price = item.card.marketPrice?.money
        return Text(price.map { $0 + " each" } ?? "—").font(.subheadline.weight(.semibold)).monospacedDigit()
            .accessibilityLabel(price.map { "Market value \($0) per copy" } ?? "Market unavailable")
    }

    @ViewBuilder private var acquisitionDetails: some View {
        if let origin {
            Text(origin).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                .accessibilityIdentifier("showInventory.origin." + (accessibilitySuffix ?? item.id.uuidString))
        }
        if showsLotDetails {
            let cost = item.remainingCostCents.map { "Cost " + ShowBudgetMoney.decimal($0).money + " for these copies" } ?? "Cost unknown"
            Text("Lot \(String(item.id.uuidString.prefix(8))) · \(item.acquiredAt.formatted(date: .abbreviated, time: .shortened)) · \(cost)")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var sticker: some View {
        if let lastPrinted {
            Label("\(lastPrintedTitle): \(lastPrinted)", systemImage: "tag")
                .font(.caption.weight(.medium)).foregroundStyle(.secondary).monospacedDigit()
                .accessibilityIdentifier("showInventory.lastPrintedTag." + (accessibilitySuffix ?? item.id.uuidString))
        }
    }

    private var standardContent: some View {
        VStack(alignment: .leading, spacing: 4) {
            cardIdentity
            acquisitionDetails
            HStack {
                Text(item.card.marketPrice?.money ?? "Market unavailable").font(.caption.weight(.medium)).monospacedDigit()
                Spacer(minLength: 8)
                Text(quantity).font(.caption.weight(.semibold)).monospacedDigit().foregroundStyle(.indigo)
            }
            sticker
        }.frame(maxWidth: .infinity, alignment: .leading)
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
            .quickFeedback(.inventory, screen: "Card Details")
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
        .sheet(isPresented: $showingLabel) {
            let stock = store.inventory(in: location)
            InventoryLabelFlowView(inventory: stock, initialInventoryID: itemID,
                marketQuotes: TagPricingContext.currentQuotes(inventory: stock, context: context, location: location, store: store),
                inventoryStore: store, inventoryLocation: location,
                onPrintingCompleted: { showingLabel = false })
        }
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
    @State private var recentTransactionID: UUID?
    private var quantity: Int { store.availableInventoryQuantity(forLotID: itemID, source: nil, location: inventoryLocation) }
    private var locationIsIncluded: Bool { ShowWebsiteLocations.shared.availableLocations.contains(inventoryLocation) }

    var body: some View {
        VStack(spacing: 0) {
            ShowRecentTransaction(store: store, transactionID: $recentTransactionID)
            TimelineView(ForegroundMinuteSchedule(enabled: visible && scenePhase == .active)) { _ in action }
        }
            .sheet(isPresented: $showingTransaction) {
                ShowTransactionForm(store: store, initialKind: .sale, initialInventoryID: itemID,
                    inventoryLocation: inventoryLocation, onRecorded: { recentTransactionID = $0 })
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

struct ShowInventoryArtwork: View {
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

    init(store: ShowBudgetStore? = nil) { _store = State(initialValue: store ?? .shared) }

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
        .quickFeedback(.inventory, screen: "Transaction History")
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

func showCardSetLabel(_ card: CardCandidate) -> String {
    card.number.isEmpty ? card.set : card.set + " · #" + card.number
}

func showViewError(_ error: Error) -> String {
    (error as? LocalizedError)?.errorDescription ?? "Local show inventory could not be prepared. Your saved stock is kept; retry."
}
