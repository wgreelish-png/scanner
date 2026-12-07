import SwiftUI
import SwiftData

enum ShowInventorySourceEntry { case sources, website, scanner, newScan, pendingList }

/// Choose a local physical count or a TCGTracking snapshot as the source for show stock.
@MainActor struct CardShowInventoryView: View {
    private let websiteLocations: ShowWebsiteLocations
    private let provider: (any CardShowInventoryProviding)?
    private let workingStore: ShowBudgetStore
    private let initialGame: String?
    private let entry: ShowInventorySourceEntry
    private let inventoryLocation: ShowInventoryLocation

    init(provider: (any CardShowInventoryProviding)? = nil, workingStore: ShowBudgetStore = .shared,
         initialGame: String? = nil, entry: ShowInventorySourceEntry = .sources,
         inventoryLocation: ShowInventoryLocation = .legacyDefault, websiteLocations: ShowWebsiteLocations = .shared) {
        self.websiteLocations = websiteLocations
        self.provider = provider
        self.workingStore = workingStore
        self.initialGame = initialGame
        self.entry = entry
        self.inventoryLocation = inventoryLocation
    }

    var body: some View {
        InventoryLocationSourceView(provider: provider, workingStore: workingStore, initialGame: initialGame,
                                    entry: entry, inventoryLocation: inventoryLocation, websiteLocations: websiteLocations)
            .id(inventoryLocation)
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
    @State private var copyMessage: String?
    @State private var removingSnapshot = false
    @State private var actionError: String?
    @AppStorage("showRescanCheckPriceTags") private var checkPriceTags = true
    @AppStorage("defaultGame") private var defaultGame = "Pokémon"
    @State private var confirmingRescan = false
    @State private var rescan: ShowInventoryScanPresentation?
    @State private var showingScanner = false
    @State private var finishedScanAwaitingDismissal: FinishedScanRoute?
    @State private var presentedSummary: FinishedScanRoute?
    @State private var hasPendingScan = false
    @State private var pendingScanMode: ShowInventoryScanDraft.Mode?
    @State private var pendingPriceTagPreference: Bool?
    @State private var pendingList: ShowInventoryPendingScanPreview?
    @State private var savedSources: [ShowInventoryScanSource] = []
    @State private var viewedList: SourceListSelection?
    @State private var continueAfterPreview: SourceListSelection?
    @State private var confirmingDiscard = false
    @State private var handledScannerShortcut = false
    private let initialGame: String?
    private let provider: (any CardShowInventoryProviding)?
    private let entry: ShowInventorySourceEntry
    private let inventoryLocation: ShowInventoryLocation
    @State private var importMode: ShowInventoryImportMode = .merge
    @State private var confirmingReplace = false

    init(provider: (any CardShowInventoryProviding)? = nil, workingStore: ShowBudgetStore = .shared,
         initialGame: String? = nil, entry: ShowInventorySourceEntry = .sources,
         inventoryLocation: ShowInventoryLocation = .legacyDefault, websiteLocations: ShowWebsiteLocations = .shared) {
        self.provider = provider
        self.initialGame = initialGame
        self.entry = entry
        self.inventoryLocation = inventoryLocation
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
            Section("Scan lists") {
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
        Section("Scan \(inventoryLocation.title)") {
            if hasPendingScan {
                switch pendingScanMode {
                case .replace:
                    Text("Finish Rescan will replace the stock in \(inventoryLocation.title) with the cards you count.")
                case .add:
                    Text("Continue your saved scan to add more cards to \(inventoryLocation.title).")
                case nil:
                    Text("An unfinished scan is saved on this iPhone.")
                }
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

    private var sourceList: some View {
        List {
            if entry != .website {
                scanLists
                scanActions
            }
            Section {
                Label("Website inventory", systemImage: "arrow.down.doc.fill")
                    .font(.title3.bold()).foregroundStyle(.indigo)
                if let destination = model.destination {
                    Text("\(destination.name) (#\(String(destination.id)))")
                        .font(.subheadline).foregroundStyle(.secondary).accessibilityIdentifier("cardShowInventory.websiteDestination")
                } else {
                    NavigationLink {
                        WebsiteLocationSettingsView(store: model.workingStore, provider: provider, registry: model.websiteLocations)
                    } label: {
                        Label("Choose Website Locations", systemImage: "list.bullet")
                    }.accessibilityIdentifier("cardShowInventory.chooseLocations")
                    ForEach(model.websiteLocations.availableLocations) { other in
                        if let selected = model.websiteLocations.destination(for: other) {
                            NavigationLink {
                                CardShowInventoryView(provider: provider, workingStore: model.workingStore,
                                                      entry: .website, inventoryLocation: other, websiteLocations: model.websiteLocations)
                            } label: {
                                Text("Open \(selected.name) (#\(String(selected.id)))")
                            }.accessibilityIdentifier("cardShowInventory.openLocation." + String(selected.id))
                        }
                    }
                }
                if let list = savedList {
                    LabeledContent("Physical cards", value: list.quantity.formatted()).accessibilityIdentifier("cardShowInventory.quantity")
                    LabeledContent("Inventory rows", value: list.cards.count.formatted()).accessibilityIdentifier("cardShowInventory.rows")
                    LabeledContent("Available in local stock", value: model.workingStore.inventory(in: inventoryLocation).reduce(0) { $0 + $1.quantity }.formatted())
                        .accessibilityIdentifier("cardShowInventory.workingQuantity")
                    LabeledContent("Imported market subtotal", value: list.knownValue.money)
                    if list.unpricedQuantity > 0 {
                        Text("\(list.unpricedQuantity) copies have no market price.").font(.caption).foregroundStyle(.secondary)
                    }
                    if let link = list.cardShowInventory {
                        Text("Saved on this iPhone · Updated \(link.refreshedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("cardShowInventory.updated")
                    }
                    NavigationLink { CardListView(list: list, transactionStore: model.workingStore) } label: {
                        Label("Open Imported Snapshot", systemImage: "rectangle.stack")
                    }.accessibilityIdentifier("cardShowInventory.open")
                    Button("Make an Editable Copy", systemImage: "doc.on.doc") { duplicate(list) }
                        .buttonStyle(.borderless).disabled(model.isRefreshing).accessibilityIdentifier("cardShowInventory.copy")
                } else if let destination = model.destination {
                    Text("Import \(destination.name) from TCGTracking to save a copy on this iPhone.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            if let previous = previousCombinedList {
                Section("Earlier website import") {
                    NavigationLink {
                        CardListView(list: previous, transactionStore: model.workingStore)
                    } label: {
                        Label("Previous combined Card Show snapshot", systemImage: "archivebox")
                    }.accessibilityIdentifier("cardShowInventory.previousCombined")
                    Button("Make an Editable Copy", systemImage: "doc.on.doc") { duplicate(previous) }
                        .buttonStyle(.borderless).disabled(model.isRefreshing).accessibilityIdentifier("cardShowInventory.copyPrevious")
                }
            }
            Section {
                if let copyMessage { Text(copyMessage).font(.caption).foregroundStyle(.secondary) }
                if let message = model.message {
                    Text(message).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("cardShowInventory.status")
                }
                Button {
                    model.setActive(false); showingConnection = true
                } label: {
                    Label(model.needsSignIn ? "Sign In to TCGTracking" : "TCGTracking Account", systemImage: "person.crop.circle")
                }.buttonStyle(.borderless).disabled(model.isRefreshing).accessibilityIdentifier("cardShowInventory.connect")
            } footer: {
                if let destination = model.destination {
                    Text("Merge keeps unmatched local cards in \(inventoryLocation.title). Replace uses the quantities from \(destination.name) (#\(String(destination.id))).")
                }
            }
        }
    }

    var body: some View {
        sourceList
        .navigationTitle(entry == .website ? "Source from TCGTracking" : "Card Show Inventory").navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) { importActions }
        .toolbar {
            if savedList != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Remove Imported Snapshot", systemImage: "trash", role: .destructive) { removingSnapshot = true }
                            .disabled(model.isRefreshing)
                    } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("Snapshot options")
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
        .confirmationDialog("Replace available inventory in \(inventoryLocation.title)?", isPresented: $confirmingReplace, titleVisibility: .visible) {
            Button("Replace \(inventoryLocation.title)", role: .destructive) { beginRefresh(mode: .replace) }
                .accessibilityIdentifier("cardShowInventory.confirmReplace")
            Button("Cancel", role: .cancel) {}
        } message: {
            if let destination = model.destination {
                Text("Copies in \(inventoryLocation.title) will match \(destination.name) (#\(String(destination.id))), including removal of local copies missing from that website location.")
            }
        }
        .alert("Clear and rescan \(inventoryLocation.title)?", isPresented: $confirmingRescan) {
            Button("Cancel", role: .cancel) {}
            Button("Start Rescan") { openScan(mode: .replace) }
        } message: {
            Text("Finish Rescan replaces stock and clears outdated print labels only in \(inventoryLocation.title). You can save the count and finish later.")
        }
        .confirmationDialog("Discard this unfinished scan?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("Discard Unfinished Scan", role: .destructive) {
                do { try ShowInventoryScanDraft.discardSavedDraft(store: model.workingStore, location: inventoryLocation) }
                catch { actionError = error.localizedDescription }
                refreshPendingScan()
            }
            Button("Keep Scanning Later", role: .cancel) {}
        } message: { Text("This deletes the unfinished count. Cards already in show inventory are kept.") }
        .failureAlert($actionError)
        .sheet(item: $viewedList, onDismiss: sourceListClosed) { selection in
            scanListDetail(selection)
        }
        .fullScreenCover(isPresented: $showingScanner, onDismiss: scannerClosed) {
            ShowInventoryScanScreen(presentation: $rescan, websiteLocations: model.websiteLocations, onFinish: commitScan,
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
            if scenePhase == .active { requestRefresh() }
        }) {
            TCGTrackingConnectionView(continueTitle: "Return to Inventory") { showingConnection = false }
        }
        .onAppear {
            visible = true
            model.websiteLocations.restoreBindings(store: model.workingStore, mirrors: lists)
            refreshPendingScan()
            activateSource()
        }
        .onDisappear { visible = false; model.setActive(false) }
        .onChange(of: scenePhase) { _, _ in activateSource() }
    }

    private var importActions: some View {
        VStack(spacing: 8) {
            if model.destination != nil {
                Picker("Import mode", selection: $importMode) {
                    Text("Merge").tag(ShowInventoryImportMode.merge)
                    Text("Replace").tag(ShowInventoryImportMode.replace)
                }.pickerStyle(.segmented).disabled(model.isRefreshing)
                    .accessibilityIdentifier("cardShowInventory.importMode")
                Text(importMode == .merge ? "Keep unmatched \(inventoryLocation.title) cards." : "Match \(inventoryLocation.title) to its website counts.")
                    .font(.caption).foregroundStyle(.secondary)
                Button(action: requestRefresh) {
                    Label(savedList == nil ? "Import Inventory" : (importMode == .merge ? "Merge Inventory" : "Replace Inventory"),
                          systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }.buttonStyle(.borderedProminent).tint(importMode == .merge ? Color.indigo : Color.red)
                    .disabled(model.isRefreshing).accessibilityIdentifier("cardShowInventory.refresh")
            }
            if entry != .website {
                Button {
                    if hasPendingScan { openScan(mode: .add) }
                    else { confirmingRescan = true }
                } label: {
                    Label(hasPendingScan ? "Continue Scanning" : "Clear and Rescan", systemImage: "viewfinder")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(!canRescan)
                .accessibilityIdentifier(hasPendingScan ? "cardShowInventory.continueScan" : "showInventory.clearAndRescan")
            }
            if model.isRefreshing {
                ProgressView("Downloading complete inventory…").accessibilityIdentifier("cardShowInventory.loading")
            }
            if let link = savedList?.cardShowInventory, link.pendingWorkingSync == true && !model.requiresFreshInventoryRefresh {
                Text("Pending \(link.effectiveImportMode.title) · \(link.effectiveWorkingDestination.title)")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("cardShowInventory.pendingMode")
                Button("Retry Inventory Update", systemImage: "arrow.triangle.2.circlepath") {
                    model.retryWorkingInventory(context: context)
                }.disabled(model.isRefreshing || model.destination == nil).accessibilityIdentifier("cardShowInventory.retryWorkingSync")
            }
        }.padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial)
    }

    private func refreshPendingScan() {
        guard rescan == nil else { return }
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
        pendingScanMode = hasPendingScan ? ShowInventoryScanDraft.savedMode(store: model.workingStore, location: inventoryLocation) : nil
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
        model.setActive(active)
        if active && !handledScannerShortcut {
            handledScannerShortcut = true
            switch entry {
            case .scanner: openScan(mode: .add, continuing: hasPendingScan ? nil : savedSources.first)
            case .newScan: openScan(mode: .add)
            case .pendingList:
                if let pendingList { showPendingList(pendingList) }
            case .sources, .website: break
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
        return ShowInventoryScanSourceView(title: selection.title, savedRows: savedRows, pendingRows: selection.pending?.rows ?? [],
            printedTags: tags, pendingMode: selection.pending?.mode, inventoryLocation: inventoryLocation,
            labelStore: stock, labelSourceID: selection.saved?.id,
            canContinue: canRescan && (!hasPendingScan || selection.pending != nil), onContinue: {
                continueAfterPreview = selection
                viewedList = nil
            }, onFinish: {
                guard let pending = selection.pending, pending.location == inventoryLocation,
                      let draft = try ShowInventoryScanDraft.restore(store: stock, legacyAdditivePriceTagPreference: checkPriceTags,
                          location: inventoryLocation),
                      draft.id == pending.draftID, try draft.rows() == pending.rows else {
                    throw ShowInventoryRescanFailure.draftUnavailable
                }
                try commitScan(draft)
                viewedList = nil
            })
    }

    private func sourceListClosed() {
        if let next = continueAfterPreview {
            continueAfterPreview = nil
            openScan(mode: .add, continuing: next.saved, expectedDraftID: next.pending?.draftID)
        } else {
            finishRescan()
        }
    }

    private func openScan(mode: ShowInventoryScanDraft.Mode, continuing source: ShowInventoryScanSource? = nil,
                          expectedDraftID: UUID? = nil) {
        guard canRescan else { return }
        let selected = source?.game ?? initialGame ?? InventoryGamePreferences.shared.selectedGame
        let preferred = selected.isEmpty ? defaultGame : selected
        let game = TCGGameRegistry.scannerKey(for: preferred) == nil ? "Pokémon" : preferred
        do {
            let draft: ShowInventoryScanDraft
            if let saved = try ShowInventoryScanDraft.restore(store: model.workingStore, legacyAdditivePriceTagPreference: checkPriceTags,
                location: inventoryLocation) {
                guard expectedDraftID == nil || saved.id == expectedDraftID,
                      source == nil || saved.batch.list.id == source?.id else { throw ShowInventoryRescanFailure.draftExists }
                draft = saved
            } else {
                guard expectedDraftID == nil else { throw ShowInventoryRescanFailure.draftUnavailable }
                draft = try ShowInventoryScanDraft.start(game: game, store: model.workingStore,
                    checkPriceTags: checkPriceTags, mode: mode, continuing: source, location: inventoryLocation)
            }
            presentScan(draft)
        } catch {
            refreshPendingScan()
            actionError = error.localizedDescription
        }
    }

    private func presentScan(_ draft: ShowInventoryScanDraft) {
        rescan = ShowInventoryScanPresentation(draft: draft,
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

    private func commitScan(_ draft: ShowInventoryScanDraft) throws {
        if finishedScanAwaitingDismissal?.id == draft.id { return }
        if let rescan, rescan.draft.id != draft.id { throw ShowInventoryRescanFailure.draftUnavailable }
        guard !isPrinting else { throw ShowInventoryRescanFailure.printing }
        guard !model.isRefreshing else { throw ShowBudgetStoreFailure.saving }
        try draft.finish(in: model.workingStore)
        var labelCleanupFailed = false
        if draft.mode == .replace, let currentID = model.workingStore.lastInventoryRescanID(in: draft.location) {
            do { try LabelPrintQueue.shared.discardStaleInventoryLabels(currentRescanID: currentID, location: draft.location) }
            catch { labelCleanupFailed = true }
        }
        finishedScanAwaitingDismissal = FinishedScanRoute(id: draft.id, location: draft.location, labelCleanupFailed: labelCleanupFailed)
    }

    private func finishRescan() {
        refreshPendingScan()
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
        model.setActive(visible && scenePhase == .active && !showingConnection)
        if entry != .sources { dismiss() }
    }

    private func requestRefresh() {
        guard !model.isRefreshing else { return }
        if importMode == .replace { confirmingReplace = true }
        else { beginRefresh(mode: .merge) }
    }

    private func beginRefresh(mode: ShowInventoryImportMode) {
        copyMessage = nil; model.refresh(context: context, mode: mode)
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
    let previousSourceRows: [ShowIncomingCard]
    let previousSourcePrices: [UUID: StickerPrice]
}

@MainActor private struct ShowInventoryScanScreen: View {
    @Binding var presentation: ShowInventoryScanPresentation?
    let websiteLocations: ShowWebsiteLocations
    let onFinish: (ShowInventoryScanDraft) throws -> Void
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
                    onFinishRescan: { try onFinish(draft) }, rescanTagCheck: draft, onSaveAndClose: { try draft.pause() },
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
    private var counts: [Int: Int] = [:]

    func fetch(expectedLocationID: Int?) async throws -> CardShowInventorySnapshot {
        throw CardShowInventoryFailure.locationNotFound
    }
    func fetch(locationID: Int) async throws -> CardShowInventorySnapshot {
        try Task.checkCancellation()
        guard locationID == 9001 else { throw CardShowInventoryFailure.locationChanged }
        counts[locationID, default: 0] += 1
        let card = CardCandidate(identity: CardIdentity(game: "Pokémon", productID: "p:42", skuID: "100", printing: "Holofoil"),
            name: "Synthetic show inventory", set: "Synthetic test set", number: "42", marketPrice: 10,
            confidence: 100, printings: ["Holofoil"])
        return CardShowInventorySnapshot(location: .init(id: locationID, name: "Trade Case"),
            rows: [.init(inventoryID: 7001, card: card, quantity: counts[locationID] == 1 ? 2 : 3)], fetchedAt: .now)
    }
    func cancel() {}
}
#endif
