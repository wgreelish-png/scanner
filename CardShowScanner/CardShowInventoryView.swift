import SwiftUI
import SwiftData

enum ShowInventorySourceEntry {
    case sources, website, scanLists, scanner, newScan, pendingList, postShow

    var showsWebsite: Bool { self == .sources || self == .website }
    var showsScans: Bool { self != .website }

    var title: String {
        switch self {
        case .sources: "Card Show Inventory"
        case .website: "Source from TCGTracking"
        case .scanLists, .scanner, .newScan, .pendingList: "Scan Lists"
        case .postShow: "Post-Show Count"
        }
    }
}

/// Choose a local physical count or a TCGTracking snapshot as the source for show stock.
@MainActor struct CardShowInventoryView: View {
    @Environment(\.dismiss) private var dismiss
    private let websiteLocations: ShowWebsiteLocations
    private let provider: (any CardShowInventoryProviding)?
    private let workingStore: ShowBudgetStore
    private let initialGame: String?
    private let entry: ShowInventorySourceEntry
    private let homeResume: ShowInventoryScanDraft.HomeResume?
    private let onWebsiteImportCompleted: ((ShowInventoryLocation) -> Void)?
    @State private var inventoryLocation: ShowInventoryLocation
    @State private var choosingWebsiteSource = false
    @State private var choosingCountLocation = false
    @State private var sourceWasExcluded = false

    init(provider: (any CardShowInventoryProviding)? = nil, workingStore: ShowBudgetStore? = nil,
         initialGame: String? = nil, entry: ShowInventorySourceEntry = .sources,
         inventoryLocation: ShowInventoryLocation? = nil, websiteLocations: ShowWebsiteLocations? = nil,
         homeResume: ShowInventoryScanDraft.HomeResume? = nil,
         onWebsiteImportCompleted: ((ShowInventoryLocation) -> Void)? = nil) {
        self.websiteLocations = websiteLocations ?? .shared
#if DEBUG
        self.provider = provider ?? ShowTransactionFixtureScreen.inventoryExportWebsiteProvider()
#else
        self.provider = provider
#endif
        self.workingStore = workingStore ?? .shared
        self.initialGame = initialGame
        self.entry = entry
        self.homeResume = homeResume
        self.onWebsiteImportCompleted = onWebsiteImportCompleted
        _inventoryLocation = State(initialValue: inventoryLocation ?? (entry == .postShow
            ? Self.initialCountLocation(store: workingStore ?? .shared, registry: websiteLocations ?? .shared)
            : .legacyDefault))
    }

    private static func initialCountLocation(store: ShowBudgetStore, registry: ShowWebsiteLocations) -> ShowInventoryLocation {
        let locations = registry.availableLocations
        if let pending = locations.first(where: {
            ShowInventoryScanDraft.hasSavedDraft(store: store, location: $0) &&
                ShowInventoryScanDraft.savedMode(store: store, location: $0) == .replace
        }) { return pending }
        if let last = registry.lastBrowsedInventory, locations.contains(last) { return last }
        let stocked = Set(store.inventory.flatMap(\.allocatedLocations))
        return locations.first(where: { stocked.contains($0) }) ?? locations.first ?? .unassigned
    }

    private var websiteIDs: [ShowInventoryLocation: Int] {
        websiteLocations.includedDestinations.mapValues(\.id)
    }

    var body: some View {
        let scope = inventoryLocation
        InventoryLocationSourceView(provider: provider, workingStore: workingStore, initialGame: initialGame,
            entry: entry, inventoryLocation: scope, websiteLocations: websiteLocations, homeResume: homeResume,
            onChooseWebsiteSource: entry == .website ? { choosingWebsiteSource = true } : nil,
            onChooseCountLocation: { choosingCountLocation = true },
            onWebsiteImportCompleted: { onWebsiteImportCompleted?(scope) })
            .id(scope)
            .sheet(isPresented: $choosingCountLocation) {
                NavigationStack {
                    ShowInventoryLocationBrowser(store: workingStore, registry: websiteLocations,
                        locations: websiteLocations.availableLocations, selected: scope, title: "Count Location") { location in
                        inventoryLocation = location
                        choosingCountLocation = false
                    }.toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { choosingCountLocation = false } }
                    }
                }
            }
            .sheet(isPresented: $choosingWebsiteSource, onDismiss: { if sourceWasExcluded { dismiss() } }) {
                NavigationStack {
                    CardShowInventoryWebsiteLocationsView(workingStore: workingStore, provider: provider, registry: websiteLocations,
                        selected: inventoryLocation) { location in
                        guard websiteIDs[location] != nil, !sourceWasExcluded else { return }
                        choosingWebsiteSource = false
                        inventoryLocation = location
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { choosingWebsiteSource = false } }
                    }
                }
            }
            .onChange(of: websiteIDs) { previous, current in
                guard entry == .website, let id = previous[inventoryLocation], current[inventoryLocation] != id else { return }
                if choosingWebsiteSource {
                    sourceWasExcluded = true
                    choosingWebsiteSource = false
                } else { dismiss() }
            }
    }
}

/// A website folder can open only a registered source and its paired local inventory.
@MainActor struct CardShowInventoryWebsiteLocationsView: View {
    let workingStore: ShowBudgetStore
    private let provider: (any CardShowInventoryProviding)?
    private let registry: ShowWebsiteLocations
    private let selected: ShowInventoryLocation?
    private let onSelect: ((ShowInventoryLocation) -> Void)?
    @State private var openedSource: ShowInventoryLocation?

    init(workingStore: ShowBudgetStore, provider: (any CardShowInventoryProviding)? = nil,
         registry: ShowWebsiteLocations? = nil, selected: ShowInventoryLocation? = nil,
         onSelect: ((ShowInventoryLocation) -> Void)? = nil) {
        self.workingStore = workingStore
        self.provider = provider
        self.registry = registry ?? .shared
        self.selected = selected
        self.onSelect = onSelect
    }

    private var locations: [ShowInventoryLocation] {
        let included = registry.includedDestinations
        return registry.availableLocations.filter { included[$0] != nil }
    }

    var body: some View {
        ShowInventoryLocationBrowser(store: workingStore, registry: registry, locations: locations, selected: selected,
                                     title: "Website Locations") { location in
            guard locations.contains(location) else { return }
            if let onSelect { onSelect(location) }
            else { openedSource = location }
        }
        .navigationDestination(item: $openedSource) { location in
            CardShowInventoryView(provider: provider, workingStore: workingStore, entry: .website,
                                  inventoryLocation: location, websiteLocations: registry)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    WebsiteLocationSettingsView(store: workingStore, provider: provider, registry: registry)
                } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Manage Website Locations")
            }
        }
    }
}

@MainActor private struct InventoryLocationSourceView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Query private var lists: [CardList]
    @State private var model: CardShowInventoryModel
    @State private var visible = false
    @State private var showingConnection = false
    @State private var resumeImportAfterSignIn = false
    @State private var copyMessage: String?
    @State private var removingSnapshot = false
    @State private var actionError: String?
    @AppStorage("showRescanCheckPriceTags") private var checkPriceTags = true
    @AppStorage("defaultGame") private var defaultGame = "Pokémon"
    @State private var showingManualChecklist = false
    @State private var selectedCountGame: String?
    @State private var reviewAfterPreview = false
    @State private var rescan: ShowInventoryScanPresentation?
    @State private var showingScanner = false
    @State private var finishedScanAwaitingDismissal: FinishedScanRoute?
    @State private var presentedSummary: FinishedScanRoute?
    @State private var hasPendingScan = false
    @State private var pendingPriceTagPreference: Bool?
    @State private var pendingList: ShowInventoryPendingScanPreview?
    @State private var savedSources: [ShowInventoryScanSource] = []
    @State private var viewedList: SourceListSelection?
    @State private var continueAfterPreview: SourceListSelection?
    @State private var confirmingDiscard = false
    @State private var handledScannerShortcut = false
    @State private var resumeFailure: String?
    private let initialGame: String?
    private let provider: (any CardShowInventoryProviding)?
    private let entry: ShowInventorySourceEntry
    private let homeResume: ShowInventoryScanDraft.HomeResume?
    private let inventoryLocation: ShowInventoryLocation
    private let onChooseWebsiteSource: (() -> Void)?
    private let onChooseCountLocation: () -> Void
    private let onWebsiteImportCompleted: () -> Void
    @State private var importMode: ShowInventoryImportMode = .merge

    init(provider: (any CardShowInventoryProviding)? = nil, workingStore: ShowBudgetStore? = nil,
         initialGame: String? = nil, entry: ShowInventorySourceEntry = .sources,
         inventoryLocation: ShowInventoryLocation = .legacyDefault, websiteLocations: ShowWebsiteLocations? = nil,
         homeResume: ShowInventoryScanDraft.HomeResume? = nil,
         onChooseWebsiteSource: (() -> Void)? = nil, onChooseCountLocation: @escaping () -> Void,
         onWebsiteImportCompleted: @escaping () -> Void) {
        self.provider = provider
        self.initialGame = initialGame
        self.entry = entry
        self.homeResume = entry == .scanner ? homeResume : nil
        self.inventoryLocation = inventoryLocation
        self.onChooseWebsiteSource = onChooseWebsiteSource
        self.onChooseCountLocation = onChooseCountLocation
        self.onWebsiteImportCompleted = onWebsiteImportCompleted
        _model = State(initialValue: CardShowInventoryModel(provider: provider, workingStore: workingStore,
            inventoryLocation: inventoryLocation, websiteLocations: websiteLocations))
    }

    private var savedList: CardList? { lists.first { $0.cardShowInventory?.websiteLocation == inventoryLocation } }
    private var previousCombinedList: CardList? {
        lists.first { list in
            guard let link = list.cardShowInventory else { return false }
            return link.websiteLocation == nil
        }
    }

    private var isPrinting: Bool {
        LabelPrintQueue.shared.isPrinting || NiimbotPrinter.shared.isPrinting || NiimbotPrinter.shared.isConfiguringPaper
    }
    private var canRescan: Bool {
        model.workingStore.isLoaded && !model.workingStore.isSaving && !model.isRefreshing && !isPrinting
    }
    private var hasWebsiteLocations: Bool { !model.websiteLocations.includedDestinations.isEmpty }
    private var locationName: String {
        guard let destination = model.destination else { return inventoryLocation.title }
        return model.websiteLocations.displayName(for: destination)
    }
    private var websiteDestinationText: String? {
        model.destination.map { "\($0.name) (#\($0.id))" }
    }
    private var localStockQuantity: Int {
        model.workingStore.inventory(in: inventoryLocation).reduce(0) { $0 + $1.quantity }
    }

    private struct SourceListSelection: Identifiable {
        let id: UUID
        let title: String
        let saved: ShowInventoryScanSource?
        let pending: ShowInventoryPendingScanPreview?
    }

    private struct FinishedScanRoute: Identifiable {
        let id: UUID
        let location: ShowInventoryLocation
        let labelCleanupFailed: Bool
    }

    @ViewBuilder private var scanLists: some View {
        if pendingList != nil || !savedSources.isEmpty {
            Section("Saved scans") {
                if let pendingList {
                    Button { showPendingList(pendingList) } label: {
                        LabeledContent(pendingList.name, value: "\(pendingList.newQuantity.formatted()) pending")
                    }
                    .accessibilityIdentifier("cardShowInventory.pendingList")
                }
                ForEach(savedSources.filter { $0.id != pendingList?.sourceID }) { source in
                    Button {
                        viewedList = SourceListSelection(id: source.id, title: source.name, saved: source, pending: nil)
                    } label: {
                        LabeledContent {
                            Text("\(source.quantity.formatted()) scanned")
                        } label: {
                            Text(source.name)
                            if source.isRecoveredCount {
                                Text(source.recordedAt.formatted(date: .abbreviated, time: .shortened))
                            }
                        }
                    }
                    .accessibilityIdentifier("cardShowInventory.scanSource." + source.id.uuidString)
                }
            }
        }
    }

    private var scanActions: some View {
        Section {
            LabeledContent("Inventory", value: locationName)
            if hasPendingScan {
                Button("Discard Unfinished Scan", role: .destructive) { confirmingDiscard = true }
                    .accessibilityIdentifier("cardShowInventory.discardScan")
            } else {
                Button {
                    openScan(mode: .add)
                } label: {
                    Label(savedSources.isEmpty ? "Scan More Cards" : "Start New Scan List", systemImage: "plus.viewfinder")
                }
                .disabled(!canRescan)
                .accessibilityIdentifier("cardShowInventory.scanMore")
            }
            Toggle("Read printed price tags", isOn: priceTagPreference)
                .disabled(pendingList?.stockChanged == true)
                .accessibilityIdentifier("cardShowInventory.checkPriceTags")
            if model.workingStore.hasInventoryTagResults(in: inventoryLocation) {
                NavigationLink {
                    RescanTagResultsView(store: model.workingStore, paperPreferences: .shared,
                        inventoryLocation: inventoryLocation)
                } label: {
                    Label(model.workingStore.book.rescanTagReport(in: inventoryLocation) == nil ? "Scanned Price Tags" : "Latest Rescan Tags",
                          systemImage: "tag")
                }
                .accessibilityIdentifier("cardShowInventory.rescanTags")
            }
        }
    }

    private var startingGame: String {
        let selected = initialGame ?? InventoryGamePreferences.shared.selectedGame
        let preferred = selected.isEmpty ? defaultGame : selected
        return TCGGameRegistry.scannerKey(for: preferred) == nil ? "Pokémon" : preferred
    }

    @ViewBuilder private var countSetup: some View {
        Section {
            Button(action: onChooseCountLocation) {
                LabeledContent("Location") {
                    Text(locationName)
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
            }.accessibilityIdentifier("postShow.location")
            if let pendingList {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        countMetric(pendingList.mode == .replace ? "Counted so far" : "Waiting to add",
                                    count: pendingList.newQuantity, id: "postShow.counted").fixedSize()
                        Spacer(minLength: 8)
                        countMetric("In inventory", count: localStockQuantity, id: "postShow.inStock").fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        countMetric(pendingList.mode == .replace ? "Counted so far" : "Waiting to add",
                                    count: pendingList.newQuantity, id: "postShow.counted")
                        countMetric("In inventory", count: localStockQuantity, id: "postShow.inStock")
                    }
                }
            } else {
                LabeledContent("In inventory", value: localStockQuantity.formatted())
                    .accessibilityIdentifier("postShow.inStock")
            }
        } footer: {
            if pendingList?.mode == .add {
                Text("You have an unfinished inventory addition here. Finish it or discard that scan before starting a post-show count.")
            } else if pendingList?.stockChanged != true {
                Text("Scan every game here for a full count, or just the extra cards to add. Review changes before you add or replace stock.")
                    .accessibilityIdentifier("postShow.instructions")
            }
        }
        if pendingList?.stockChanged != true {
            countOptions
        }
        if hasPendingScan {
            Section {
                Button(pendingList?.mode == .replace ? "Start Over" : "Discard Unfinished Scan",
                       role: .destructive) { confirmingDiscard = true }
                    .accessibilityIdentifier("cardShowInventory.discardScan")
            }
        }
    }

    private func countMetric(_ label: String, count: Int, id: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            Text(count.formatted()).font(.title.bold()).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }

    private var countOptions: some View {
        Section {
            if !hasPendingScan {
                Picker("Starting game", selection: Binding(get: { selectedCountGame ?? startingGame },
                                                           set: { selectedCountGame = $0 })) {
                    ForEach(CatalogOptions.games(including: selectedCountGame ?? startingGame), id: \.self) { Text($0) }
                }.accessibilityIdentifier("postShow.game")
            }
            Toggle("Read printed price tags", isOn: priceTagPreference)
                .accessibilityIdentifier("cardShowInventory.checkPriceTags")
        } footer: {
            if pendingList?.mode != .add {
                if model.websiteLocations.isBinderLocation(inventoryLocation) {
                    Text("Use Photo Scan to scan a whole binder page. Only single-card scans read price tags.")
                }
                Text("Switch games in the scanner menu. Matches keep their condition. You choose if several conditions match.")
            }
        }
    }

    private var sourceList: some View {
        List {
            if pendingList?.stockChanged == true {
                Section {
                    Label("Inventory changed in \(locationName)", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).font(.headline).accessibilityIdentifier("postShow.stockChanged")
                    Text("This count can’t be resumed or applied. Inspect or export your saved cards before starting over.")
                        .font(.subheadline)
                }
            }
            if entry == .postShow {
                countSetup
            } else if entry.showsScans {
                scanActions
                scanLists
            }
            if entry.showsWebsite {
                websiteSource
                websiteSnapshot
            }
        }
    }

    private var websiteSource: some View {
        Section {
            websiteLocationRow
            if model.destination != nil {
                Picker("Import mode", selection: $importMode) {
                    Text("Merge").tag(ShowInventoryImportMode.merge)
                    Text("Replace").tag(ShowInventoryImportMode.replace)
                }
                .pickerStyle(.segmented).disabled(model.isRefreshing)
                .accessibilityIdentifier("cardShowInventory.importMode")
            }
            if let message = model.message, model.lastImportedListID == nil {
                Text(message).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("cardShowInventory.status")
            }
            if model.needsSignIn {
                Button("Sign In to TCGTracking", systemImage: "person.crop.circle", action: connectToWebsite)
                    .disabled(model.isRefreshing).accessibilityIdentifier("cardShowInventory.connect")
            }
        } footer: {
            if model.destination != nil {
                Text(importMode == .merge ? "Keeps unmatched local copies." : "Matches website counts, removing unmatched local copies.")
            }
        }
    }

    @ViewBuilder private var websiteLocationRow: some View {
        if let onChooseWebsiteSource, hasWebsiteLocations {
            Button(action: onChooseWebsiteSource) {
                if let websiteDestinationText {
                    HStack {
                        LabeledContent("Inventory", value: websiteDestinationText)
                        Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                } else {
                    Label("Choose Inventory", systemImage: "folder")
                }
            }
            .disabled(model.isRefreshing)
            .accessibilityLabel(websiteDestinationText == nil ? "Choose Inventory" : "Inventory")
            .accessibilityValue(websiteDestinationText ?? "")
            .accessibilityIdentifier("cardShowInventory.browseLocations")
        } else if let websiteDestinationText {
            LabeledContent("Website inventory", value: websiteDestinationText)
                .accessibilityIdentifier("cardShowInventory.websiteDestination")
        } else if hasWebsiteLocations {
            NavigationLink {
                CardShowInventoryWebsiteLocationsView(workingStore: model.workingStore, provider: provider, registry: model.websiteLocations)
            } label: {
                Label("Choose Inventory", systemImage: "folder")
            }.accessibilityIdentifier("cardShowInventory.browseLocations")
        } else {
            NavigationLink {
                WebsiteLocationSettingsView(store: model.workingStore, provider: provider, registry: model.websiteLocations)
            } label: {
                Label("Choose Website Locations", systemImage: "folder")
            }.accessibilityIdentifier("cardShowInventory.chooseLocations")
        }
    }

    @ViewBuilder private var websiteSnapshot: some View {
        if let list = savedList {
            Section {
                LabeledContent("Physical cards", value: list.quantity.formatted()).accessibilityIdentifier("cardShowInventory.quantity")
                LabeledContent("Available in local stock", value: localStockQuantity.formatted())
                    .accessibilityIdentifier("cardShowInventory.workingQuantity")
                NavigationLink { CardListView(list: list, transactionStore: model.workingStore) } label: {
                    Label("Open Imported Snapshot", systemImage: "rectangle.stack")
                }.accessibilityIdentifier("cardShowInventory.open")
            } footer: {
                if let link = list.cardShowInventory {
                    Text("Updated \(link.refreshedAt.formatted(date: .abbreviated, time: .shortened))")
                        .accessibilityIdentifier("cardShowInventory.updated")
                }
            }
        }
        if let previous = previousCombinedList {
            Section {
                NavigationLink { CardListView(list: previous, transactionStore: model.workingStore) } label: {
                    Label("Previous Combined Snapshot", systemImage: "archivebox")
                }.accessibilityIdentifier("cardShowInventory.previousCombined")
            } footer: {
                if let link = previous.cardShowInventory {
                    Text("Updated \(link.refreshedAt.formatted(date: .abbreviated, time: .shortened))")
                        .accessibilityIdentifier("cardShowInventory.previousCombinedUpdated")
                }
            }
        }
        if let copyMessage {
            Section { Text(copyMessage).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    private var openingScanner: Bool {
        homeResume != nil || (entry == .newScan && (!handledScannerShortcut || rescan != nil || presentedSummary != nil))
    }

    @ViewBuilder private var sourceContent: some View {
        if openingScanner {
            if let resumeFailure {
                ContentUnavailableView {
                    Label("Scan unavailable", systemImage: "viewfinder")
                } description: {
                    Text(resumeFailure)
                } actions: {
                    Button("Back to Scan") { dismiss() }
                }
            } else {
                ProgressView(homeResume == nil ? "Opening scanner…" : "Opening saved scan…")
            }
        } else {
            sourceList
        }
    }

    var body: some View {
        sourceContent
        .navigationTitle(openingScanner ? (homeResume == nil ? "Scan into Inventory" : "Resume Scanning") : entry.title)
        .navigationBarTitleDisplayMode(.inline)
        .quickFeedback(.inventory, screen: "Inventory source and count")
        .safeAreaInset(edge: .bottom, spacing: 0) { if !openingScanner { importActions } }
        .toolbar {
            if entry == .postShow {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Manual Checklist", systemImage: "checklist") { showingManualChecklist = true }
                            .accessibilityIdentifier("postShow.manual")
                        if LeftoverStockStore.shared.active != nil || !LeftoverStockStore.shared.isLoaded {
                            NavigationLink { LeftoverStockView() } label: {
                                Label("Resume TCGTracking Comparison", systemImage: "arrow.clockwise")
                            }
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("Count options").accessibilityIdentifier("postShow.options")
                }
            }
            if entry.showsWebsite && (!model.needsSignIn || savedList != nil || previousCombinedList != nil) {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if let savedList {
                            Button("Make an Editable Copy", systemImage: "doc.on.doc") { duplicate(savedList) }
                                .disabled(model.isRefreshing).accessibilityIdentifier("cardShowInventory.copy")
                            Button("Remove Imported Snapshot", systemImage: "trash", role: .destructive) { removingSnapshot = true }
                                .disabled(model.isRefreshing)
                        }
                        if let previous = previousCombinedList {
                            Button("Copy Previous Snapshot", systemImage: "doc.on.doc") { duplicate(previous) }
                                .disabled(model.isRefreshing).accessibilityIdentifier("cardShowInventory.copyPrevious")
                        }
                        if !model.needsSignIn {
                            Button("TCGTracking Account", systemImage: "person.crop.circle", action: connectToWebsite)
                                .disabled(model.isRefreshing).accessibilityIdentifier("cardShowInventory.connect")
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("Website options").accessibilityIdentifier("cardShowInventory.options")
                }
            }
        }
        .confirmationDialog("Remove the imported snapshot?", isPresented: $removingSnapshot, titleVisibility: .visible) {
            Button("Remove Snapshot", role: .destructive) {
                guard let savedList else { return }
                do { _ = try ListBulkDeletionService.delete(ids: [savedList.id], context: context) }
                catch { actionError = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Your local working stock, transactions and budget are kept. Website inventory is unchanged.") }
        .sheet(isPresented: $showingManualChecklist, onDismiss: refreshPendingScan) {
            InventoryCheckView(store: model.workingStore)
        }
        .confirmationDialog("Discard this unfinished scan?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("Discard Unfinished Scan", role: .destructive) {
                do { try ShowInventoryScanDraft.discardSavedDraft(store: model.workingStore, location: inventoryLocation) }
                catch { actionError = error.localizedDescription }
                refreshPendingScan()
            }
            Button("Keep Saved Scan", role: .cancel) {}
                .accessibilityIdentifier("postShow.keepSaved")
        } message: { Text("This deletes the unfinished scan in \(locationName). Cards already in inventory are kept.") }
        .failureAlert($actionError)
        .sheet(item: Binding(get: { model.preview }, set: { value in
            if value == nil { model.discardPreview() }
        })) { preview in
            WebsiteInventoryImportPreview(preview: preview, onCancel: model.discardPreview, onApply: {
                model.applyPreview(id: preview.id, context: context)
            })
        }
        .sheet(item: $viewedList, onDismiss: sourceListClosed) { selection in
            scanListDetail(selection)
        }
        .fullScreenCover(isPresented: $showingScanner, onDismiss: scannerClosed) {
            ShowInventoryScanScreen(presentation: $rescan, store: model.workingStore, websiteLocations: model.websiteLocations,
                onFinish: commitScan,
                savedScanModeAtLocation: { location in
                    ShowInventoryScanDraft.savedMode(store: model.workingStore, location: location)
                }, onSwitchInventoryLocation: switchScan)
        }
        .sheet(item: $presentedSummary, onDismiss: returnFromScan) { route in
            NavigationStack {
                FinishedInventoryScanSummaryView(store: model.workingStore, operationID: route.id,
                    paperPreferences: .shared, inventoryLocation: route.location, onClose: { presentedSummary = nil })
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if route.labelCleanupFailed {
                            Text("Stock was saved. Open the print queue to review outdated inventory labels. Printing those labels is blocked.")
                                .font(.footnote).padding().frame(maxWidth: .infinity, alignment: .leading)
                                .background(.bar)
                        }
                    }
            }
        }
        .fullScreenCover(isPresented: $showingConnection, onDismiss: {
            visible = true; model.setActive(scenePhase == .active)
            if resumeImportAfterSignIn && scenePhase == .active { requestRefresh() }
            resumeImportAfterSignIn = false
        }) {
            TCGTrackingConnectionView(continueTitle: "Return to Inventory") { showingConnection = false }
        }
        .onAppear {
            visible = true
            if entry.showsWebsite { model.websiteLocations.restoreBindings(store: model.workingStore, mirrors: lists) }
            // Direct scanner shortcuts restore their staging store once. Only
            // load the full source preview if a conflict needs recovery.
            if homeResume == nil && (entry != .newScan || !canRescan) { refreshPendingScan() }
            activateSource()
        }
        .onDisappear { visible = false; model.setActive(false) }
        .onChange(of: scenePhase) { _, _ in activateSource() }
        .onChange(of: importMode) { _, _ in model.discardPreview() }
        .onChange(of: model.destination?.id) { _, _ in model.cancel() }
        .onChange(of: model.lastImportedListID) { _, id in
            if id != nil { onWebsiteImportCompleted() }
        }
    }

    private var importActions: some View {
        VStack(spacing: 8) {
            if entry.showsWebsite && model.destination != nil {
                if model.isRefreshing {
                    HStack {
                        ProgressView("Preparing inventory preview…")
                            .accessibilityIdentifier("cardShowInventory.loading")
                        Spacer()
                        Button("Cancel", role: .cancel, action: model.cancel)
                            .frame(minHeight: 44).accessibilityIdentifier("cardShowInventory.cancelDownload")
                    }
                } else {
                    Button(action: requestRefresh) {
                        Label("Preview Import", systemImage: "arrow.down.circle")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("cardShowInventory.refresh")
                }
            }
            if entry == .postShow || (entry.showsScans && hasPendingScan) {
                if let pendingList, pendingList.stockChanged {
                    Button { showPendingList(pendingList) } label: {
                        Label("Inspect Saved Count", systemImage: "list.clipboard")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("postShow.inspectSaved")
                } else if let pendingList {
                    let replacing = pendingList.mode == .replace
                    Button {
                        openScan(mode: pendingList.mode, expectedDraftID: pendingList.draftID)
                    } label: {
                        Label(replacing ? "Resume Count" : "Continue Adding Cards", systemImage: "viewfinder")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canRescan)
                    .accessibilityIdentifier(entry == .postShow && replacing ? "postShow.resume" : "cardShowInventory.continueScan")
                    if entry == .postShow && replacing {
                        Button {
                            openScan(mode: .replace, expectedDraftID: pendingList.draftID, reviewFirst: true)
                        } label: {
                            Label("Review Count", systemImage: "list.clipboard")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!canRescan)
                        .accessibilityIdentifier("postShow.reviewSaved")
                    }
                } else if entry == .postShow && !hasPendingScan {
                    Button { openScan(mode: .replace) } label: {
                        Label("Start Scanning", systemImage: "viewfinder")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canRescan || !model.websiteLocations.availableLocations.contains(inventoryLocation))
                    .accessibilityIdentifier("postShow.start")
                }
            }
            if entry.showsWebsite, let link = savedList?.cardShowInventory,
               link.pendingWorkingSync == true && !model.requiresFreshInventoryRefresh {
                Text("Pending \(link.effectiveImportMode.title) · \(link.effectiveWorkingDestination.title)")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("cardShowInventory.pendingMode")
                Button("Retry Inventory Update", systemImage: "arrow.triangle.2.circlepath") {
                    model.retryWorkingInventory(context: context)
                }.disabled(model.isRefreshing || model.destination == nil).accessibilityIdentifier("cardShowInventory.retryWorkingSync")
            }
        }.padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(entry == .postShow ? "postShow.actions" : "cardShowInventory.importActions")
    }

    private func refreshPendingScan() {
        guard entry.showsScans, rescan == nil else { return }
        savedSources = model.workingStore.scanSources.filter { $0.location == inventoryLocation }
        hasPendingScan = ShowInventoryScanDraft.hasSavedDraft(store: model.workingStore, location: inventoryLocation)
        pendingList = nil
        if hasPendingScan {
            do {
                pendingList = try ShowInventoryScanDraft.savedPreview(store: model.workingStore, location: inventoryLocation)
                hasPendingScan = pendingList != nil
            }
            catch { actionError = error.localizedDescription }
        }
        pendingPriceTagPreference = hasPendingScan ? ShowInventoryScanDraft.savedPriceTagPreference(
            store: model.workingStore, location: inventoryLocation) : nil
    }

    private var priceTagPreference: Binding<Bool> {
        Binding(get: { pendingPriceTagPreference ?? checkPriceTags }, set: { enabled in
            if hasPendingScan {
                do {
                    try ShowInventoryScanDraft.setSavedPriceTagPreference(enabled, store: model.workingStore, location: inventoryLocation)
                    pendingPriceTagPreference = enabled
                } catch {
                    actionError = error.localizedDescription
                    return
                }
            }
            checkPriceTags = enabled
        })
    }

    private func activateSource() {
        let active = visible && scenePhase == .active && !showingConnection && rescan == nil && presentedSummary == nil
        model.setActive(active && entry.showsWebsite)
        if active && !handledScannerShortcut {
            handledScannerShortcut = true
            switch entry {
            case .scanner:
                if let homeResume {
                    guard homeResume.location == inventoryLocation else {
                        resumeFailure = "This scan’s location changed. Go back and choose a saved scan."
                        return
                    }
                    openScan(mode: homeResume.mode, expectedDraftID: homeResume.id)
                } else if let pendingList { openScan(mode: pendingList.mode, expectedDraftID: pendingList.draftID) }
                else if actionError == nil { actionError = ShowInventoryRescanFailure.draftUnavailable.localizedDescription }
            case .newScan: openScan(mode: .add)
            case .pendingList:
                if let pendingList { showPendingList(pendingList) }
                else if actionError == nil { actionError = ShowInventoryRescanFailure.draftUnavailable.localizedDescription }
            case .sources, .website, .scanLists, .postShow: break
            }
        }
    }

    private func showPendingList(_ pending: ShowInventoryPendingScanPreview) {
        viewedList = SourceListSelection(id: pending.sourceID, title: pending.name,
            saved: savedSources.first { $0.id == pending.sourceID }, pending: pending)
    }

    private func scanListDetail(_ selection: SourceListSelection) -> some View {
        let stock = model.workingStore
        let savedRows = selection.saved.map { stock.scanSourceRows(for: $0.id) } ?? []
        let tags = stock.scanSourcePrices(for: selection.id).merging(selection.pending?.printedTags ?? [:]) { _, pending in pending }
        return ShowInventoryScanSourceView(title: selection.title, savedRows: savedRows, pending: selection.pending,
            printedTags: tags, inventoryLocation: inventoryLocation,
            labelStore: stock, labelSourceID: selection.saved?.id,
            canContinue: canRescan && (!hasPendingScan || selection.pending != nil), onContinue: {
                continueAfterPreview = selection
                viewedList = nil
            }, onFinish: {
                guard let pending = selection.pending, pending.location == inventoryLocation else {
                    throw ShowInventoryRescanFailure.draftUnavailable
                }
                if pending.mode == .replace {
                    reviewAfterPreview = true
                    continueAfterPreview = selection
                    viewedList = nil
                    return
                }
                guard let draft = try ShowInventoryScanDraft.restore(store: stock, legacyAdditivePriceTagPreference: checkPriceTags,
                          location: inventoryLocation),
                      draft.mode == .add, draft.id == pending.draftID, try draft.rows() == pending.rows else {
                    throw ShowInventoryRescanFailure.draftUnavailable
                }
                try commitScan(draft, reviewed: nil, action: .add)
                viewedList = nil
            })
    }

    private func sourceListClosed() {
        if let next = continueAfterPreview {
            continueAfterPreview = nil
            let reviewFirst = reviewAfterPreview
            reviewAfterPreview = false
            openScan(mode: next.pending?.mode ?? .add, continuing: next.saved, expectedDraftID: next.pending?.draftID,
                     reviewFirst: reviewFirst)
        } else {
            finishRescan()
        }
    }

    private func openScan(mode: ShowInventoryScanDraft.Mode, continuing source: ShowInventoryScanSource? = nil,
                          expectedDraftID: UUID? = nil, reviewFirst: Bool = false) {
        let preferred = source?.game ?? selectedCountGame ?? startingGame
        let game = TCGGameRegistry.scannerKey(for: preferred) == nil ? "Pokémon" : preferred
        do {
            guard model.websiteLocations.availableLocations.contains(inventoryLocation) else {
                let message = "This inventory location is no longer available. Go back and choose another location."
                if homeResume != nil { resumeFailure = message } else { actionError = message }
                return
            }
            guard model.workingStore.isLoaded else { throw ShowBudgetStoreFailure.notLoaded }
            guard !isPrinting else { throw ShowInventoryRescanFailure.printing }
            guard canRescan else { throw ShowBudgetStoreFailure.saving }
            let draft: ShowInventoryScanDraft
            if let saved = try ShowInventoryScanDraft.restore(store: model.workingStore, legacyAdditivePriceTagPreference: checkPriceTags,
                location: inventoryLocation, expectedDraftID: expectedDraftID, expectedMode: mode) {
                guard source == nil || saved.batch.list.id == source?.id else {
                    try saved.pause()
                    refreshPendingScan()
                    actionError = "Finish the pending scan before adding to a different list."
                    return
                }
                draft = saved
            } else {
                guard expectedDraftID == nil else { throw ShowInventoryRescanFailure.draftUnavailable }
                draft = try ShowInventoryScanDraft.start(game: game, store: model.workingStore,
                    checkPriceTags: checkPriceTags, mode: mode, continuing: source, location: inventoryLocation)
            }
            if reviewFirst {
                do { presentScan(draft, initialReview: try draft.review(in: model.workingStore)) }
                catch {
                    try draft.pause()
                    throw error
                }
            } else {
                presentScan(draft)
            }
        } catch ShowInventoryRescanFailure.stockChanged {
            refreshPendingScan()
            if let pendingList, pendingList.stockChanged, expectedDraftID == nil || expectedDraftID == pendingList.draftID {
                showPendingList(pendingList)
            } else if homeResume != nil {
                resumeFailure = ShowInventoryRescanFailure.stockChanged.localizedDescription
            } else {
                actionError = ShowInventoryRescanFailure.stockChanged.localizedDescription
            }
        } catch {
            if homeResume != nil {
                switch error as? ShowInventoryRescanFailure {
                case .draftExists, .draftUnavailable:
                    resumeFailure = "The saved scan changed or is unavailable. Go back to refresh your scans."
                default: resumeFailure = error.localizedDescription
                }
                return
            }
            refreshPendingScan()
            if error as? ShowInventoryRescanFailure == .draftExists, let pendingList {
                actionError = pendingList.mode == .replace
                    ? "This location has an unfinished post-show count. Resume it before adding cards."
                    : "Finish adding the pending cards before starting a fresh count."
            } else {
                actionError = error.localizedDescription
            }
        }
    }

    private func presentScan(_ draft: ShowInventoryScanDraft, initialReview: ShowRescanReview? = nil) {
        rescan = ShowInventoryScanPresentation(draft: draft, initialReview: initialReview,
            previousSourceRows: draft.continuedSourceID.map { model.workingStore.scanSourceRows(for: $0) } ?? [],
            previousSourcePrices: draft.continuedSourceID.map { model.workingStore.scanSourcePrices(for: $0) } ?? [:])
        model.setActive(false)
        showingScanner = true
    }

    private func switchScan(_ current: ShowInventoryScanDraft, to location: ShowInventoryLocation,
                            mode: ShowInventoryScanDraft.Mode) throws {
        guard canRescan, showingScanner, rescan?.draft.id == current.id,
              model.websiteLocations.availableLocations.contains(location), current.location != location else { throw ShowInventoryRescanFailure.draftUnavailable }
        let store = model.workingStore
        let next: ShowInventoryScanDraft
        if let saved = try ShowInventoryScanDraft.restore(store: store,
            legacyAdditivePriceTagPreference: current.checkPriceTags, location: location) {
            guard saved.mode == mode else {
                try saved.pause()
                throw ShowInventoryRescanFailure.draftExists
            }
            next = saved
        } else {
            next = try ShowInventoryScanDraft.start(game: current.batch.session.game ?? defaultGame, store: store,
                checkPriceTags: current.checkPriceTags, mode: mode, location: location)
        }
        do { try current.pause() }
        catch {
            try? next.pause()
            throw error
        }
        presentScan(next)
    }

    private func scannerClosed() {
        rescan = nil
        finishRescan()
    }

    private func commitScan(_ draft: ShowInventoryScanDraft, reviewed: ShowRescanReview?,
                            action: ShowInventoryScanDraft.Mode) throws {
        if finishedScanAwaitingDismissal?.id == draft.id { return }
        if let rescan, rescan.draft.id != draft.id { throw ShowInventoryRescanFailure.draftUnavailable }
        guard !isPrinting else { throw ShowInventoryRescanFailure.printing }
        guard !model.isRefreshing else { throw ShowBudgetStoreFailure.saving }
        guard model.websiteLocations.availableLocations.contains(draft.location),
              draft.mode != .replace || reviewed != nil else {
            throw ShowInventoryRescanFailure.draftUnavailable
        }
        try draft.finish(in: model.workingStore, reviewed: reviewed, action: action)
        var labelCleanupFailed = false
        if model.workingStore.lastInventoryRescanID(in: draft.location) == draft.id {
            do { try LabelPrintQueue.shared.discardStaleInventoryLabels(currentRescanID: draft.id, location: draft.location) }
            catch { labelCleanupFailed = true }
        }
        finishedScanAwaitingDismissal = FinishedScanRoute(id: draft.id, location: draft.location, labelCleanupFailed: labelCleanupFailed)
    }

    private func finishRescan() {
        if homeResume == nil && entry != .newScan { refreshPendingScan() }
        // Present only after the scanner or source-detail sheet has fully closed.
        if let completed = finishedScanAwaitingDismissal {
            finishedScanAwaitingDismissal = nil
            model.setActive(false)
            presentedSummary = completed
        } else {
            returnFromScan()
        }
    }

    private func returnFromScan() {
        model.setActive(entry.showsWebsite && visible && scenePhase == .active && !showingConnection)
        if entry != .sources && entry != .scanLists && entry != .postShow { dismiss() }
    }

    private func connectToWebsite() {
        resumeImportAfterSignIn = model.needsSignIn
        model.setActive(false)
        showingConnection = true
    }

    private func requestRefresh() {
        guard !model.isRefreshing else { return }
        copyMessage = nil
        model.refresh(context: context, mode: importMode)
    }

    private func duplicate(_ list: CardList) {
        do {
            try CardListService.duplicate(list, context: context)
            copyMessage = "Editable copy saved in My Lists."
        } catch {
            context.rollback(); copyMessage = "The copy could not be saved. Your imported inventory is kept; try again."
        }
    }
}

private struct ShowInventoryScanPresentation {
    let draft: ShowInventoryScanDraft
    let initialReview: ShowRescanReview?
    let previousSourceRows: [ShowIncomingCard]
    let previousSourcePrices: [UUID: StickerPrice]
}

@MainActor private struct WebsiteInventoryImportPreview: View {
    let preview: CardShowInventoryRefreshPreview
    let onCancel: () -> Void
    let onApply: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Destination", value: "\(preview.location.name) (#\(preview.location.id))")
                        .accessibilityIdentifier("cardShowInventory.preview.destination")
                    LabeledContent("Import mode", value: preview.mode.title)
                        .accessibilityIdentifier("cardShowInventory.preview.mode")
                    LabeledContent("Website copies", value: preview.websiteQuantity.formatted())
                        .accessibilityIdentifier("cardShowInventory.preview.website")
                }
                Section("Local card copies") {
                    LabeledContent("Before import", value: preview.beforeQuantity.formatted())
                        .accessibilityIdentifier("cardShowInventory.preview.before")
                    LabeledContent("Copies to add", value: preview.addedQuantity.formatted())
                        .accessibilityIdentifier("cardShowInventory.preview.added")
                    LabeledContent("Copies to remove", value: preview.removedQuantity.formatted())
                        .accessibilityIdentifier("cardShowInventory.preview.removed")
                    LabeledContent("After import", value: preview.afterQuantity.formatted())
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("cardShowInventory.preview.after")
                }
            }
            .navigationTitle("Review Inventory Import").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel).accessibilityIdentifier("cardShowInventory.preview.cancel")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Button(action: onApply) {
                    Text(preview.mode == .replace ? "Replace Inventory" : "Merge into Inventory")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(preview.removedQuantity > 0 ? Color.red : Color.accentColor)
                .accessibilityIdentifier("cardShowInventory.preview.apply")
                .padding(.horizontal, 16).padding(.vertical, 8).background(.bar)
            }
        }
    }
}

@MainActor private struct ShowInventoryScanScreen: View {
    @Binding var presentation: ShowInventoryScanPresentation?
    let store: ShowBudgetStore
    let websiteLocations: ShowWebsiteLocations
    let onFinish: (ShowInventoryScanDraft, ShowRescanReview?, ShowInventoryScanDraft.Mode) throws -> Void
    let savedScanModeAtLocation: (ShowInventoryLocation) -> ShowInventoryScanDraft.Mode?
    let onSwitchInventoryLocation: (ShowInventoryScanDraft, ShowInventoryLocation, ShowInventoryScanDraft.Mode) throws -> Void

    private func fixtureModel(for draft: ShowInventoryScanDraft) -> ScannerViewModel? {
        #if DEBUG
        ShowTransactionFixtureScreen.inventorySourceScannerModel(draft: draft)
        #else
        nil
        #endif
    }

    var body: some View {
        if let presentation {
            let draft = presentation.draft
            NavigationStack {
                ScannerView(session: draft.batch.session, list: draft.batch.list, draft: draft.batch, model: fixtureModel(for: draft),
                    purpose: draft.mode == .replace ? .inventoryRescan : .inventoryAddition,
                    onFinishRescan: { try onFinish(draft, $0, $1) }, initialCountReview: presentation.initialReview,
                    onReviewCount: { try draft.review(in: store) }, rescanTagCheck: draft, onSaveAndClose: { try draft.pause() },
                    onBackgroundSave: { try draft.persistPendingChanges() }, previousSourceRows: presentation.previousSourceRows,
                    previousSourcePrices: presentation.previousSourcePrices, savedScanModeAtLocation: savedScanModeAtLocation,
                    onSwitchInventoryLocation: { location, mode in try onSwitchInventoryLocation(draft, location, mode) },
                    websiteLocations: websiteLocations)
                    .environment(\.modelContext, draft.container.mainContext)
            }
            .modelContainer(draft.container)
            .interactiveDismissDisabled()
            .onDisappear { draft.cancelTagReads() }
            .id(draft.id)
        }
    }
}

#if DEBUG
/// Explicit synthetic inventory UI destination, never a live-network fallback.
@MainActor struct CardShowInventoryFixtureScreen: View {
    @State private var container: ModelContainer
    @State private var workingStore: ShowBudgetStore
    private let provider = CardShowInventoryFixtureProvider()
    private let websiteLocations: ShowWebsiteLocations
    private static let locationID = 9001
    init() {
        _container = State(initialValue: try! ModelContainer(for: CardList.self, InventoryCard.self, ScanSession.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
        let file = CardShowInventoryFixtureFile()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ShowBudgetStore(url: url, read: { _ in file.data }, write: { data, _ in file.data = data })
        _workingStore = State(initialValue: store)
        let defaults = UserDefaults(suiteName: "SourceFixture." + UUID().uuidString)!
        websiteLocations = ShowWebsiteLocations(defaults: defaults)
        try! websiteLocations.setIncluded(true, destination: .init(id: Self.locationID, name: "Trade Case"), store: store)
    }
    var body: some View {
        NavigationStack {
            CardShowInventoryView(provider: provider, workingStore: workingStore,
                                  inventoryLocation: .website(Self.locationID), websiteLocations: websiteLocations)
        }.modelContainer(container)
    }
}

@MainActor private final class CardShowInventoryFixtureFile { var data: Data? }

@MainActor private final class CardShowInventoryFixtureProvider: CardShowInventoryProviding {
    private var fetchCount = 0

    func fetch(expectedLocationID: Int?) async throws -> CardShowInventorySnapshot {
        throw CardShowInventoryFailure.locationNotFound
    }
    func fetch(locationID: Int) async throws -> CardShowInventorySnapshot {
        try Task.checkCancellation()
        guard locationID == 9001 else { throw CardShowInventoryFailure.locationChanged }
        let quantities = [2, 3, 1]
        let quantity = quantities[min(fetchCount, quantities.count - 1)]
        fetchCount += 1
        let card = CardCandidate(identity: CardIdentity(game: "Pokémon", productID: "p:42", skuID: "100", printing: "Holofoil"),
            name: "Synthetic show inventory", set: "Synthetic test set", number: "42", marketPrice: 10,
            confidence: 100, printings: ["Holofoil"])
        return CardShowInventorySnapshot(location: .init(id: locationID, name: "Trade Case"),
            rows: [.init(inventoryID: 7001, card: card, quantity: quantity)], fetchedAt: .now)
    }
    func cancel() {}
}
#endif
