import SwiftUI
import SwiftData

/// Choose a local physical count or a TCGTracking snapshot as the source for show stock.
@MainActor struct CardShowInventoryView: View {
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
    @State private var rescan: ShowInventoryScanDraft?
    @State private var completedReplacement = false
    @State private var hasPendingScan = false
    @State private var pendingScanMode: ShowInventoryScanDraft.Mode?
    @State private var confirmingDiscard = false
    @State private var handledScannerShortcut = false
    private let initialGame: String?
    private let openScannerOnAppear: Bool
    @State private var importMode: ShowInventoryImportMode = .merge
    @State private var confirmingReplace = false

    init(provider: (any CardShowInventoryProviding)? = nil, workingStore: ShowBudgetStore = .shared,
         initialGame: String? = nil, openScannerOnAppear: Bool = false) {
        self.initialGame = initialGame
        self.openScannerOnAppear = openScannerOnAppear
        _model = State(initialValue: CardShowInventoryModel(provider: provider, workingStore: workingStore))
    }

    private var savedList: CardList? { lists.first { $0.isCardShowInventory } }

    private var isPrinting: Bool {
        LabelPrintQueue.shared.isPrinting || NiimbotPrinter.shared.isPrinting || NiimbotPrinter.shared.isConfiguringPaper
    }
    private var canRescan: Bool {
        model.workingStore.isLoaded && !model.workingStore.isSaving && !model.isRefreshing && !isPrinting
    }

    private var sourceList: some View {
        List {
            Section("Scan your show stock") {
                if hasPendingScan {
                    switch pendingScanMode {
                    case .replace:
                        Text("Continue your saved count. Finish Rescan will replace local stock with the cards you count.")
                    case .add:
                        Text("Continue your saved scan to add more cards to your local stock.")
                    case nil:
                        Text("An unfinished scan is saved on this iPhone.")
                    }
                    Button("Discard Unfinished Scan", role: .destructive) { confirmingDiscard = true }
                        .accessibilityIdentifier("cardShowInventory.discardScan")
                } else {
                    Button {
                        openScan(mode: .add)
                    } label: {
                        Label("Scan More Cards", systemImage: "plus.viewfinder")
                    }
                    .disabled(!canRescan)
                    .accessibilityIdentifier("cardShowInventory.scanMore")
                    Toggle("Read price tags during rescan", isOn: $checkPriceTags)
                        .accessibilityIdentifier("cardShowInventory.checkPriceTags")
                }
                if model.workingStore.book.rescanTagReport != nil {
                    NavigationLink {
                        RescanTagResultsView(store: model.workingStore, paperPreferences: .shared)
                    } label: {
                        Label("Latest Rescan Tags", systemImage: "tag")
                    }
                    .accessibilityIdentifier("cardShowInventory.rescanTags")
                }
            }
            Section {
                Label("Website inventory", systemImage: "arrow.down.doc.fill")
                    .font(.title3.bold()).foregroundStyle(.indigo)
                Text("TCGTracking · Card Show location")
                    .font(.caption).foregroundStyle(.secondary)
                if let list = savedList {
                    LabeledContent("Physical cards", value: list.quantity.formatted()).accessibilityIdentifier("cardShowInventory.quantity")
                    LabeledContent("Inventory rows", value: list.cards.count.formatted()).accessibilityIdentifier("cardShowInventory.rows")
                    LabeledContent("Available in local stock", value: model.workingStore.inventory.reduce(0) { $0 + $1.quantity }.formatted())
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
                    if let copyMessage { Text(copyMessage).font(.caption).foregroundStyle(.secondary) }
                } else {
                    Text("Import a snapshot of your TCGTracking Card Show location. The saved snapshot stays available offline.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Section {
                if let message = model.message {
                    Text(message).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("cardShowInventory.status")
                }
                Button {
                    model.setActive(false); showingConnection = true
                } label: {
                    Label(model.needsSignIn ? "Sign In to TCGTracking" : "TCGTracking Account", systemImage: "person.crop.circle")
                }.buttonStyle(.borderless).disabled(model.isRefreshing).accessibilityIdentifier("cardShowInventory.connect")
            } footer: {
                Text("Merge keeps local cards that are not yet on TCGTracking and reconciles matching website stock. Replace makes available stock match TCGTracking exactly. Transaction history and acquisition costs are retained. Imports do not upload local acquisitions. Saved inventory works offline; artwork and research may need internet.")
            }
        }
    }

    var body: some View {
        sourceList
        .navigationTitle("Card Show Inventory").navigationBarTitleDisplayMode(.inline)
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
        .confirmationDialog("Replace all available inventory?", isPresented: $confirmingReplace, titleVisibility: .visible) {
            Button("Replace All Inventory", role: .destructive) { beginRefresh(mode: .replace) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Available quantities will match TCGTracking. Local cards missing from the website will be removed from available stock. Acquisition costs and transaction history stay recorded.")
        }
        .alert("Clear and rescan local stock?", isPresented: $confirmingRescan) {
            Button("Cancel", role: .cancel) {}
            Button("Start Rescan") { openScan(mode: .replace) }
        } message: {
            Text("Finish Rescan replaces local show stock with your count and clears unfinished inventory labels. You can close the scanner and finish counting later.")
        }
        .confirmationDialog("Discard this unfinished scan?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("Discard Unfinished Scan", role: .destructive) {
                do { try ShowInventoryScanDraft.discardSavedDraft(store: model.workingStore) }
                catch { actionError = error.localizedDescription }
                refreshPendingScan()
            }
            Button("Keep Scanning Later", role: .cancel) {}
        } message: { Text("This deletes the unfinished count. Cards already in show inventory are kept.") }
        .failureAlert($actionError)
        .fullScreenCover(item: $rescan, onDismiss: finishRescan) { draft in
            ShowInventoryScanScreen(draft: draft) {
                guard !isPrinting else { throw ShowInventoryRescanFailure.printing }
                try draft.finish(in: model.workingStore)
                completedReplacement = draft.mode == .replace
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
            refreshPendingScan()
            activateSource()
        }
        .onDisappear { visible = false; model.setActive(false) }
        .onChange(of: scenePhase) { _, _ in activateSource() }
    }

    private var importActions: some View {
        VStack(spacing: 8) {
            Picker("Import mode", selection: $importMode) {
                Text("Merge").tag(ShowInventoryImportMode.merge)
                Text("Replace").tag(ShowInventoryImportMode.replace)
            }.pickerStyle(.segmented).disabled(model.isRefreshing)
                .accessibilityIdentifier("cardShowInventory.importMode")
            Text(importMode == .merge ? "Keep unmatched local cards." : "Use TCGTracking quantities for all available stock.")
                .font(.caption).foregroundStyle(.secondary)
            Button(action: requestRefresh) {
                Label(savedList == nil ? "Import Inventory" : (importMode == .merge ? "Merge Inventory" : "Replace Inventory"),
                      systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.borderedProminent).tint(importMode == .merge ? Color.indigo : Color.red)
                .disabled(model.isRefreshing).accessibilityIdentifier("cardShowInventory.refresh")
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
            if model.isRefreshing {
                ProgressView("Downloading complete inventory…").accessibilityIdentifier("cardShowInventory.loading")
            }
            if savedList?.cardShowInventory?.pendingWorkingSync == true && !model.requiresFreshInventoryRefresh {
                let pendingMode = savedList?.cardShowInventory?.effectiveImportMode ?? .replace
                Text("Pending download: " + (pendingMode == .merge ? "Merge" : "Replace"))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("cardShowInventory.pendingMode")
                Button("Retry Inventory Update", systemImage: "arrow.triangle.2.circlepath") {
                    model.retryWorkingInventory(context: context)
                }.disabled(model.isRefreshing).accessibilityIdentifier("cardShowInventory.retryWorkingSync")
            }
        }.padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial)
    }

    private func refreshPendingScan() {
        guard rescan == nil else { return }
        hasPendingScan = ShowInventoryScanDraft.hasSavedDraft(store: model.workingStore)
        pendingScanMode = hasPendingScan ? ShowInventoryScanDraft.savedMode(store: model.workingStore) : nil
    }

    private func activateSource() {
        let active = visible && scenePhase == .active && !showingConnection && rescan == nil
        model.setActive(active)
        if active && openScannerOnAppear && !handledScannerShortcut {
            handledScannerShortcut = true
            openScan(mode: .add)
        }
    }

    private func openScan(mode: ShowInventoryScanDraft.Mode) {
        guard canRescan else { return }
        let selected = initialGame ?? InventoryGamePreferences.shared.selectedGame
        let preferred = selected.isEmpty ? defaultGame : selected
        let game = TCGGameRegistry.scannerKey(for: preferred) == nil ? "Pokémon" : preferred
        do {
            if let saved = try ShowInventoryScanDraft.restore(store: model.workingStore) {
                rescan = saved
            } else {
                rescan = try ShowInventoryScanDraft.start(game: game, store: model.workingStore,
                    checkPriceTags: mode == .replace && checkPriceTags, mode: mode)
            }
            model.setActive(false)
        } catch {
            refreshPendingScan()
            actionError = error.localizedDescription
        }
    }

    private func finishRescan() {
        refreshPendingScan()
        model.setActive(visible && scenePhase == .active && !showingConnection)
        if completedReplacement, let id = model.workingStore.lastInventoryRescanID {
            completedReplacement = false
            do { try LabelPrintQueue.shared.discardStaleInventoryLabels(currentRescanID: id) }
            catch {
                actionError = "Stock was saved. Outdated inventory labels are blocked from printing. Open the print queue to review them."
                return
            }
        }
        if openScannerOnAppear { dismiss() }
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

@MainActor private struct ShowInventoryScanScreen: View {
    let draft: ShowInventoryScanDraft
    let onFinish: () throws -> Void

    var body: some View {
        NavigationStack {
            ScannerView(session: draft.batch.session, list: draft.batch.list, draft: draft.batch,
                purpose: draft.mode == .replace ? .inventoryRescan : .inventoryAddition, onFinishRescan: onFinish,
                rescanTagCheck: draft.checkPriceTags ? draft : nil, onSaveAndClose: { try draft.pause() },
                onBackgroundSave: { try draft.persistPendingChanges() })
        }
        .modelContainer(draft.container)
        .interactiveDismissDisabled()
        .onDisappear { draft.cancelTagReads() }
    }
}

#if DEBUG
/// Explicit synthetic inventory UI destination, never a live-network fallback.
@MainActor struct CardShowInventoryFixtureScreen: View {
    @State private var container: ModelContainer
    @State private var workingStore: ShowBudgetStore
    private let provider = CardShowInventoryFixtureProvider()
    init() {
        _container = State(initialValue: try! ModelContainer(for: CardList.self, InventoryCard.self, ScanSession.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
        let file = CardShowInventoryFixtureFile()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        _workingStore = State(initialValue: ShowBudgetStore(url: url, read: { _ in file.data }, write: { data, _ in file.data = data }))
    }
    var body: some View {
        NavigationStack { CardShowInventoryView(provider: provider, workingStore: workingStore) }.modelContainer(container)
    }
}

@MainActor private final class CardShowInventoryFixtureFile { var data: Data? }

@MainActor private final class CardShowInventoryFixtureProvider: CardShowInventoryProviding {
    private var count = 0
    func fetch(expectedLocationID: Int?) async throws -> CardShowInventorySnapshot {
        try Task.checkCancellation(); count += 1
        let card = CardCandidate(identity: CardIdentity(game: "Pokémon", productID: "p:42", skuID: "100", printing: "Holofoil"),
            name: "Synthetic show inventory", set: "Synthetic test set", number: "42", marketPrice: 10,
            confidence: 100, printings: ["Holofoil"])
        return CardShowInventorySnapshot(location: .init(id: 9001, name: "Card Show"),
            rows: [.init(inventoryID: 7001, card: card, quantity: count == 1 ? 2 : 3)], fetchedAt: .now)
    }
    func cancel() {}
}
#endif
