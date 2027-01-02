import SwiftUI
import SwiftData
import UIKit

enum ScannerPurpose {
    case standard, leftoverStock, inventoryRescan, inventoryAddition

    var updatesShowInventory: Bool { self == .inventoryRescan || self == .inventoryAddition }
}

/// Keep the visible action, VoiceOver description and save path in agreement.
/// A continued inventory source also has old rows. Only pending copies belong here.
struct ScannerFinishAction {
    let purpose: ScannerPurpose
    let pendingQuantity: Int
    let hasSavedList: Bool

    var title: String {
        switch purpose {
        case .standard: return "Finish List"
        case .leftoverStock: return "Finish Game"
        case .inventoryRescan: return "Review Count"
        case .inventoryAddition:
            if pendingQuantity == 0 { return "Add Cards" }
            return pendingQuantity == 1 ? "Add 1 Card" : "Add \(pendingQuantity.formatted()) Cards"
        }
    }

    var isAvailable: Bool {
        purpose.updatesShowInventory ? pendingQuantity > 0 : hasSavedList
    }

    var identifier: String {
        switch purpose {
        case .inventoryAddition: "scanner.addToInventory"
        case .inventoryRescan: "scanner.finishRescan"
        case .standard, .leftoverStock: "scanner.finishSession"
        }
    }

    func hint(location: String) -> String {
        guard isAvailable else { return "Confirm a card first." }
        switch purpose {
        case .standard: return "Opens the saved list. Inventory stays unchanged."
        case .leftoverStock: return "Returns to the count for all games."
        case .inventoryRescan: return "Review \(location) before choosing Add or Replace."
        case .inventoryAddition: return "Adds the pending cards to \(location)."
        }
    }
}

/// Counting needs exact identities and copies, not network market-price work.
struct StockCountPricing: MarketPricing {
    func quote(for card: CardCandidate) async throws -> MarketQuote? { nil }
    func details(for card: CardCandidate, candidates: [CardCandidate], forceRefresh: Bool) async throws -> MarketDetails {
        MarketDetails(quote: nil, printings: card.printings)
    }
}

@MainActor struct LeftoverCountCardsView: View {
    @Bindable var list: CardList
    @Environment(\.modelContext) private var context
    @State private var search = ""
    @State private var error: String?

    private var rows: [InventoryCard] {
        list.orderedCards.reversed().filter {
            search.isEmpty || [$0.snapshot.name, $0.snapshot.set, $0.snapshot.number,
                $0.snapshot.identity.printing, $0.snapshot.identity.condition, $0.snapshot.identity.language]
                .joined(separator: " ").localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        List {
            Section {
                Text("\(list.quantity) physical cards counted")
                Text("Review printing, condition, language and copies. This count does not record a purchase, sale or inventory adjustment.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(rows) { row in
                NavigationLink { CardEditorView(item: row) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.snapshot.name).font(.headline)
                        Text([row.snapshot.set, row.snapshot.number].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        Text("\(row.snapshot.identity.printing) · \(row.snapshot.identity.condition) · \(row.snapshot.identity.language) · Qty \(row.quantity)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.swipeActions {
                    Button("Remove", role: .destructive) {
                        guard !context.hasChanges else { error = "Finish saving your current edits, then remove this counted card."; return }
                        let previousCards = list.cards
                        context.delete(row)
                        do { try context.save() } catch {
                            // The context was clean before this synchronous edit.
                            context.rollback()
                            list.cards = previousCards; row.list = list
                            context.processPendingChanges()
                            self.error = "The counted card could not be removed. Your saved count was kept."
                        }
                    }
                }
            }
        }.navigationTitle("Counted Cards").navigationBarTitleDisplayMode(.inline)
            .quickFeedback(.inventory, screen: "Counted Cards")
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search counted cards")
            .scrollDismissesKeyboard(.interactively)
            .failureAlert($error)
    }
}

@MainActor struct ScannerView: View {
    let session: ScanSession
    let list: CardList
    let draft: ScanBatchDraft?
    let purpose: ScannerPurpose
    @Environment(\.openFinishedScanList) private var openFinishedScanList
    private let onReturnToList: (() -> Void)?
    private let onFinishRescan: ((ShowRescanReview?, ShowInventoryScanDraft.Mode) throws -> Void)?
    private let onReviewCount: (() throws -> ShowRescanReview)?
    @State private var countReview: ShowRescanReview?
    @State private var closingAfterReview = false
    private let onSaveAndClose: (() throws -> Void)?
    private let onBackgroundSave: (() throws -> Void)?
    private let savedScanModeAtLocation: ((ShowInventoryLocation) -> ShowInventoryScanDraft.Mode?)?
    private let onSwitchInventoryLocation: ((ShowInventoryLocation, ShowInventoryScanDraft.Mode) throws -> Void)?
    private let previousSourceRows: [ShowIncomingCard]
    private let previousSourcePrices: [UUID: StickerPrice]
    private let previousSourceQuantity: Int
    private let rescanTagCheck: ShowInventoryScanDraft?
    private let leftoverStockWebsiteLocation: CardShowInventoryLocation?
    private let leftoverStockInventoryScope: ShowInventoryLocation?
    private let leftoverCount: LeftoverStockSession?
    private let websiteLocations: ShowWebsiteLocations
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ScaledMetric(relativeTo: .subheadline) private var conditionWidth: CGFloat = 126
    @Environment(\.dismiss) private var dismiss
    @AppStorage("steadyCardBorder") private var steadyCardBorder = true
    @AppStorage("scannerDetailsCollapsed") private var detailsCollapsed = true
    @AppStorage("scannerCaptureMode") private var captureMode = ScannerCaptureMode.live
    @AppStorage("scannerTextRecognitionEnabled") private var textRecognitionEnabled = false
    @State private var game: String
    @State private var pendingGame: String?
    @State private var confirmGame = false
    @State private var leavingScanner = false
    @State private var nextDraft: ScanBatchDraft?
    @State private var model: ScannerViewModel
    @State private var mode = "Live"
    @State private var showingConnection = false
    @State private var returningFromConnection = false
    @State private var showingListReview = false
    @State private var showingManualSearchPrompt = false
    @State private var comparisonOffer: ScannerComparisonOffer?
    @State private var showingManualSearch = false
    @State private var manualSearchReviewCondition: String?
    @State private var manualQuery = ""
    @State private var manualSearchReviewLocation: ShowInventoryLocation?
    @State private var pendingManualSearchFromReview = false
    @State private var manualSearchTransitionReady = false
    @State private var showingNSPSettings = false
    @State private var showingBinderPages = false
    @State private var savedPagePlacement: BinderPlacement?
    @State private var showingCameraFeedback = false
    @State private var showingReviewFeedback = false
    @State private var comparisonPhoto: NSPPhotoRequest?
    @State private var endingBinderReview: UUID?
    private struct EditionCheck {
        let reviewID: UUID
        let card: CardCandidate
    }
    @State private var editionCheck: EditionCheck?
    @State private var reopenPhotoPreview = false
    @State private var selectedRecentCard: InventoryCard?
    @State private var manualPromptPolicy = ScannerManualSearchPromptPolicy()
    @State private var pendingInventoryDestination: InventoryDestination?

    private struct InventoryDestination {
        let location: ShowInventoryLocation
        let mode: ShowInventoryScanDraft.Mode
    }

    init(session: ScanSession, list: CardList, draft: ScanBatchDraft? = nil, model: ScannerViewModel? = nil,
         purpose: ScannerPurpose = .standard, onReturnToList: (() -> Void)? = nil,
         onFinishRescan: ((ShowRescanReview?, ShowInventoryScanDraft.Mode) throws -> Void)? = nil,
         initialCountReview: ShowRescanReview? = nil,
         onReviewCount: (() throws -> ShowRescanReview)? = nil,
         rescanTagCheck: ShowInventoryScanDraft? = nil, onSaveAndClose: (() throws -> Void)? = nil,
         onBackgroundSave: (() throws -> Void)? = nil,
         previousSourceRows: [ShowIncomingCard] = [], previousSourcePrices: [UUID: StickerPrice] = [:],
         savedScanModeAtLocation: ((ShowInventoryLocation) -> ShowInventoryScanDraft.Mode?)? = nil,
         onSwitchInventoryLocation: ((ShowInventoryLocation, ShowInventoryScanDraft.Mode) throws -> Void)? = nil,
         leftoverStockWebsiteLocation: CardShowInventoryLocation? = nil,
         leftoverStockInventoryScope: ShowInventoryLocation? = nil, leftoverCount: LeftoverStockSession? = nil,
         websiteLocations: ShowWebsiteLocations? = nil) {
        self.session = session; self.list = list; self.draft = draft
        let savedCount = leftoverCount ?? LeftoverStockStore.shared.active
        let continuingCount = savedCount?.countListIDs.contains(list.id) == true
        let purpose: ScannerPurpose = continuingCount ? .leftoverStock : purpose
        self.purpose = purpose
        self.leftoverCount = continuingCount && purpose == .leftoverStock ? savedCount : nil
        self.onReturnToList = onReturnToList
        self.leftoverStockWebsiteLocation = purpose == .leftoverStock
            ? (leftoverStockWebsiteLocation ?? (continuingCount ? savedCount?.baseline.location : nil)) : nil
        self.leftoverStockInventoryScope = purpose == .leftoverStock
            ? (leftoverStockInventoryScope ?? (continuingCount ? savedCount?.baseline.scope : nil)) : nil
        self.websiteLocations = websiteLocations ?? .shared
        self.onFinishRescan = onFinishRescan
        self.onReviewCount = onReviewCount
        _countReview = State(initialValue: initialCountReview)
        self.onSaveAndClose = onSaveAndClose
        self.onBackgroundSave = onBackgroundSave
        self.savedScanModeAtLocation = savedScanModeAtLocation
        self.onSwitchInventoryLocation = onSwitchInventoryLocation
        self.previousSourceRows = previousSourceRows
        self.previousSourcePrices = previousSourcePrices
        self.previousSourceQuantity = previousSourceRows.reduce(0) { $0 + $1.quantity }
        self.rescanTagCheck = purpose.updatesShowInventory ? rescanTagCheck : nil
        _game = State(initialValue: session.game ?? "Pokémon")
        let scannerModel = model ?? Self.makeModel(for: purpose)
        _model = State(initialValue: scannerModel)
        _mode = State(initialValue: scannerModel.liveProvider == nil ? "Mock" : "Live")
    }

    private static func makeModel(for purpose: ScannerPurpose) -> ScannerViewModel {
        #if DEBUG
        if purpose == .standard, ProcessInfo.processInfo.arguments.contains("--uitest-persistent-navigation") {
            return PersistentNavigationFixtureScreen.scannerModel()
        }
        #endif
        return purpose == .leftoverStock ? ScannerViewModel(pricing: StockCountPricing()) : ScannerViewModel()
    }

    @State private var visible = false
    private var scannerPricing: any MarketPricing {
        if purpose == .leftoverStock { return StockCountPricing() }
        return StandardMarketPricing()
    }
    private func prepareRescanConditions() {
        if purpose == .inventoryRescan {
            model.useRescanConditions(rescanTagCheck?.rescanConditions)
        } else if let count = leftoverCount, count.baseline.location.id == leftoverStockWebsiteLocation?.id {
            // A website count may have a separate saved list for each game.
            // Never consult local show stock or another website location.
            let ids = Set(count.countListIDs).subtracting([list.id])
            var otherLists: [CardList] = []
            if !ids.isEmpty {
                guard let lists = try? context.fetch(FetchDescriptor<CardList>()) else { return }
                otherLists = lists.filter { ids.contains($0.id) }
                guard otherLists.count == ids.count else { return }
            }
            model.useRescanConditions(RescanConditionIndex(baseline: count.baseline, otherLists: otherLists))
        }
    }

    private var manualConditionLookup: (@MainActor (CardCandidate) -> [RescanConditionOption])? {
        guard let index = model.rescanConditions else { return nil }
        return { index.options(for: $0) }
    }
    private var activityState: DiagnosticActivityState {
        .init(selectedCount: min(5, model.result?.candidates.count ?? 0), isPreparing: model.saving || model.selectionInProgress,
              canProceed: session.isActive && !model.saving && !model.selectionInProgress && !model.quickActionCoolingDown && !model.paused,
              blockReason: !session.isActive || model.paused ? .notActive
                  : (model.saving || model.selectionInProgress ? .saving : (model.quickActionCoolingDown ? .preparing : .ready)),
              cardCount: list.quantity)
    }
    private var cameraSurface: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let live = model.liveProvider {
                TCGScannerWebView(provider: live)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea(.container).ignoresSafeArea(.keyboard)
                    .accessibilityIdentifier("scanner.cameraSurface")
                    .onReceive(live.$manualSearchSuggested) { suggested in
                        guard suggested else {
                            showingManualSearchPrompt = false
                            comparisonOffer = nil
                            return
                        }
                        // Published sends before its stored value changes. Check
                        // current screen/provider state after that update commits.
                        Task { @MainActor in
                            guard live.manualSearchSuggested else { return }
                            guard visible, session.isActive, !model.paused, model.selected == nil,
                                  !showingListReview, !showingBinderPages, !showingConnection, !showingCameraFeedback,
                                  !returningFromConnection, !showingManualSearch,
                                  !pendingManualSearchFromReview, selectedRecentCard == nil else {
                                live.resumeAfterManualSearchPrompt(); return
                            }
                            guard manualPromptPolicy.shouldPresent(at: ProcessInfo.processInfo.systemUptime) else {
                                // The bridge has paused this attempt for the
                                // suggestion. Suppression must release it too.
                                live.resumeAfterManualSearchPrompt()
                                DiagnosticLog.shared.record("scanner.manual_search_prompt_suppressed", ["reason": "cooldown"], sampleEvery: 15)
                                return
                            }
                            comparisonOffer = live.comparisonOffer
                            showingManualSearchPrompt = true
                        }
                    }
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "viewfinder").font(.system(size: 72))
                    Text("MOCK SCANNER").font(.title2.bold())
                    Text("Sample cards only • No camera or live prices")
                }.foregroundStyle(.orange).padding()
            }
            VStack(spacing: 0) {
                cameraHeader
                if let live = model.liveProvider {
                    ScannerCameraSelector(provider: live) { facing in
                        guard visible, scenePhase == .active, canInterruptCapture, !model.paused,
                              !model.manualSearchSuspended, !showingManualSearchPrompt, !pendingManualSearchFromReview,
                              !showingListReview, !showingCameraFeedback, !showingBinderPages, !showingNSPSettings else { return }
                        live.selectCamera(facing) {
                            model.stop()
                            live.preparePhotoRetry()
                            reopenPhotoPreview = false
                            startIfReady()
                        }
                    }
                    .disabled(!canEditScan || model.paused)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, 12).padding(.top, 6)
                }
                Spacer(minLength: 0)
                    .frame(maxWidth: .infinity)
                    .overlay {
                        if captureMode == .photo, !model.paused, let live = model.liveProvider {
                            ScannerFramingGuide(provider: live)
                        }
                    }
                cameraFooter
                    .padding(.horizontal, 12).padding(.bottom, 8)
                    .alert(comparisonOffer == nil ? "Search for this card manually?" : "Compare possible matches?",
                           isPresented: $showingManualSearchPrompt) {
                        if let comparisonOffer {
                            Button("Compare Matches") {
                                model.liveProvider?.comparePossibleMatches(comparisonOffer)
                            }
                        }
                        Button("Search Manually") { openManualSearch() }
                        Button("Keep Scanning", role: .cancel) {
                            DiagnosticLog.shared.activity(.action, screen: .scanner, action: .continueFlow, state: activityState)
                            manualPromptPolicy.declined(at: ProcessInfo.processInfo.systemUptime)
                            model.liveProvider?.resumeAfterManualSearchPrompt()
                            DiagnosticLog.shared.record("scanner.manual_search_declined")
                        }
                    } message: {
                        Text(comparisonOffer == nil
                             ? "No stable match after four seconds. Search the saved catalog to add this card to the same list, or keep scanning."
                             : "The same two cards keep coming up. Check them side by side, search the catalog, or keep scanning.")
                    }
            }
        }
        .ignoresSafeArea(.keyboard)
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .statusBarHidden(false)
    }

    private var savedBinderPages: some View {
        let current = draft?.list ?? list
        return NavigationStack {
            BinderPageChecklist(rows: SavedBinderPage.rows(in: current), onInsert: { placement in
                let page = current.cards.filter { $0.binderPageID == placement.position.pageID }
                let locations = Set(page.compactMap(\.inventoryLocation))
                manualSearchReviewCondition = model.scanCondition
                manualSearchReviewLocation = rescanTagCheck?.location ??
                    (locations.count == 1 ? locations.first : scanInventoryLocation)
                savedPagePlacement = placement
                showingBinderPages = false
            }, list: current, session: draft?.session ?? session)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { showingBinderPages = false } }
            }
        }
    }

    private var scannerPresentations: some View {
        cameraSurface
        .sheet(isPresented: Binding(get: { model.selected != nil }, set: { _ in }), onDismiss: finishRecognitionReview) {
            confirmationReview
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .interactiveDismissDisabled()
                .sheet(isPresented: $showingReviewFeedback, onDismiss: startIfReady) {
                    QuickFeedbackSheet(area: .scan, screen: "Match review")
                }
        }
        .sheet(isPresented: $showingCameraFeedback, onDismiss: startIfReady) {
            QuickFeedbackSheet(area: .scan, screen: "Scanner")
        }
        .onChange(of: model.selected != nil) { _, presenting in
            guard captureMode == .photo else { return }
            if presenting {
                model.liveProvider?.holdRestoredPhotoReview()
            } else if !pendingManualSearchFromReview, !model.manualSearchSuspended {
                // The saved or discarded review has released its still. Camera
                // startup can overlap the outgoing sheet animation.
                requestPhotoPreview()
            }
        }
        .fullScreenCover(isPresented: $showingConnection, onDismiss: finishConnection) { connectionView }
        .sheet(isPresented: $showingNSPSettings, onDismiss: startIfReady) {
            NavigationStack {
                NSPSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showingNSPSettings = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showingBinderPages, onDismiss: {
            if savedPagePlacement != nil { showingManualSearch = true }
            else { startIfReady() }
        }) {
            savedBinderPages
        }
        .sheet(isPresented: $showingManualSearch, onDismiss: finishManualSearch) {
            ManualCardSearchView(list: list, game: session.game ?? game, allowsGameChange: false, draft: draft,
                                 focusSearchOnAppear: true, pricing: scannerPricing,
                                 usesIsolatedDraft: purpose.updatesShowInventory,
                                 initialCondition: model.rescanConditions == nil ? (manualSearchReviewCondition ?? model.scanCondition) : model.scanCondition,
                                 inventoryLocation: manualSearchReviewCondition == nil ? scanInventoryLocation : manualSearchReviewLocation,
                                 pageScanDate: model.manualPageScanDate, placement: savedPagePlacement ?? model.manualPlacement,
                                 initialQuery: manualQuery,
                                 rescanConditions: manualConditionLookup)
        }
        .sheet(item: $countReview, onDismiss: {
            if closingAfterReview { dismiss() } else { startIfReady() }
        }) { review in
            PostShowCountReviewView(review: review, onDecision: { updated in
                guard let rescanTagCheck else { throw ShowInventoryRescanFailure.draftUnavailable }
                try rescanTagCheck.saveDecisions(updated)
            }, onContinue: { countReview = nil }, onSave: {
                guard let onSaveAndClose else { throw ShowInventoryRescanFailure.draftUnavailable }
                try onSaveAndClose()
                closingAfterReview = true
                countReview = nil
            }, onApply: { updated, action in
                guard let onFinishRescan, !closingAfterReview else { throw ShowInventoryRescanFailure.draftUnavailable }
                try onFinishRescan(updated, action)
                DiagnosticLog.shared.activity(.outcome, screen: .scanner, action: .finishSession, state: activityState)
                closingAfterReview = true
                countReview = nil
            })
        }
        .sheet(item: $selectedRecentCard, onDismiss: finishRecentCard) { item in
            NavigationStack { CardEditorView(item: item) }
        }
    }

    private var scannerLifecycle: some View {
        scannerPresentations
        .onAppear {
            visible = true
            prepareRescanConditions()
            model.updateAvailableInventoryLocations(availableScanLocations)
            DiagnosticLog.shared.activity(.screen, screen: .scanner, state: activityState)
            DiagnosticLog.shared.record("navigation.scanner_appeared")
            startIfReady()
        }
        .onChange(of: availableScanLocations) { _, locations in
            model.updateAvailableInventoryLocations(locations)
        }
        .onDisappear {
            DiagnosticLog.shared.activity(.exit, screen: .scanner, state: activityState)
            visible = false; showingManualSearchPrompt = false; model.stop()
            DiagnosticLog.shared.record("navigation.scanner_disappeared")
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { startIfReady() }
            else if phase == .background {
                showingManualSearchPrompt = false
                model.stop()
                do { try onBackgroundSave?() }
                catch { model.error = error.localizedDescription }
            }
        }
        .onChange(of: game) { _, newGame in
            guard newGame != session.game else { return }
            if purpose.updatesShowInventory {
                guard !model.saving, !model.selectionInProgress, model.selected == nil else {
                    game = session.game ?? "Pokémon"
                    return
                }
                let previousGame = session.game
                session.game = newGame
                do {
                    try onBackgroundSave?()
                    if purpose == .inventoryAddition {
                        UserDefaults.standard.set(newGame, forKey: "defaultGame")
                    }
                    restart()
                } catch {
                    session.game = previousGame
                    game = previousGame ?? "Pokémon"
                    model.error = error.localizedDescription
                }
                return
            }
            guard purpose == .standard else { game = session.game ?? "Pokémon"; return }
            pendingGame = newGame; game = session.game ?? "Pokémon"; confirmGame = true
        }
        .onChange(of: session.isActive) { _, active in if !active { model.stop() } }
        .onChange(of: activityState) { _, state in
            guard visible, !showingManualSearch, !showingListReview, selectedRecentCard == nil else { return }
            DiagnosticLog.shared.activity(.state, screen: model.selected == nil ? .scanner : .scanReview, state: state)
        }
    }

    private var scannerDialogs: some View {
        scannerLifecycle
        .confirmationDialog("Start a new scan for another game?", isPresented: $confirmGame) {
            Button("Start New Scan") {
                guard let pendingGame else { return }
                do {
                    let next = try SessionService.prepareDraft(game: pendingGame)
                    model.stop(); nextDraft = next
                } catch { model.error = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) { pendingGame = nil }
        } message: { Text("Saved cards and offers will be kept. The new list is saved when you confirm its first card.") }
        .confirmationDialog("Switch scan location?", isPresented: Binding(
            get: { pendingInventoryDestination != nil },
            set: { if !$0 { pendingInventoryDestination = nil } }),
            titleVisibility: .visible, presenting: pendingInventoryDestination) { destination in
            Button("Switch to \(locationTitle(destination.location))") { switchInventoryLocation(to: destination) }
            Button("Cancel", role: .cancel) {}
        } message: { destination in
            if destination.mode == .replace {
                Text("Your current draft is saved separately. At review, you can add cards to \(locationTitle(destination.location)) or replace its inventory.")
            } else {
                Text("Your current count is saved separately. Scan cards to add to \(locationTitle(destination.location)).")
            }
        }
    }

    private var scannerNavigation: some View {
        scannerDialogs
        .navigationDestination(item: $nextDraft) { draft in
            DraftScannerDestination(draft: draft)
        }
        .onChange(of: nextDraft?.session.listID) { previous, current in
            if previous != nil && current == nil && nextDraft?.isCommitted == true { nextDraft = nil }
        }
        .navigationDestination(isPresented: $showingListReview) {
            if purpose == .leftoverStock {
                LeftoverCountCardsView(list: list)
                    .toolbar(.visible, for: .navigationBar)
            } else {
                SessionReviewView(session: session, list: list, onContinueScanning: {
                    model.paused = false
                    showingListReview = false
                }, onFinishScanning: finishScanning).toolbar(.visible, for: .navigationBar)
                    .toolbar(.visible, for: .tabBar)
            }
        }
        .onChange(of: showingListReview) { _, showing in
            if !showing { startIfReady() }
        }
    }

    var body: some View {
        scannerNavigation
        .onChange(of: mode) { _, _ in restart() }
        .onChange(of: captureMode) { _, selection in
            if let live = model.liveProvider, !live.setCaptureMode(selection) {
                captureMode = live.captureMode
                return
            }
            reopenPhotoPreview = false
            startIfReady()
        }
        .onChange(of: textRecognitionEnabled) { _, enabled in model.liveProvider?.setTextRecognitionEnabled(enabled) }
        .onChange(of: steadyCardBorder) { _, enabled in model.liveProvider?.setSteadyCardBorder(enabled) }
        .overlay {
            if let live = model.liveProvider {
                ScannerDownloadPreviewOverlay(provider: live, game: session.game ?? game, onCancelInitial: closeScanner)
            }
        }
        .failureAlert(Binding(get: { model.selected == nil ? model.error : nil }, set: { model.error = $0 }))
    }
    // Both the camera and list review persist the session before navigating.
    private func finishScanning() {
        guard !leavingScanner else { return }
        leavingScanner = true
        DiagnosticLog.shared.activity(.outcome, screen: .scanner, action: .finishSession, state: activityState)
        model.stop()
        if purpose == .standard, let onReturnToList {
            onReturnToList()
        } else if purpose == .standard, let openFinishedScanList {
            openFinishedScanList(draft?.list.id ?? list.id)
        } else {
            dismiss()
        }
    }

    private func closeScanner() {
        guard !leavingScanner else { return }
        do {
            try onSaveAndClose?()
            leavingScanner = true
            DiagnosticLog.shared.activity(.action, screen: .scanner, action: .close, state: activityState)
            model.stop()
            dismiss()
        } catch { model.error = error.localizedDescription }
    }

    private var hasProgress: Bool {
        purpose.updatesShowInventory ? list.quantity > 0 : draft?.isCommitted != false
    }

    private var closeScannerLabel: String {
        if hasProgress { return "Save and Close" }
        return purpose == .inventoryRescan ? "Cancel rescan" : "Close scanner"
    }

    private var cameraHeader: some View {
        HStack(spacing: 4) {
            Button(action: closeScanner) {
                if hasProgress {
                    ViewThatFits(in: .horizontal) {
                        Text("Save & Close").font(.subheadline.weight(.semibold)).fixedSize().padding(.horizontal, 4)
                        Image(systemName: "square.and.arrow.down")
                    }
                    .frame(minWidth: 44, minHeight: 44)
                } else {
                    Image(systemName: "chevron.left").frame(width: 44, height: 44)
                }
            }
            .accessibilityLabel(closeScannerLabel)
            .accessibilityHint(hasProgress ? "Keeps this scan available to resume later." : "Closes this empty scan.")
            .accessibilityIdentifier("scanner.close")

            VStack(alignment: .leading, spacing: 2) {
                Text(session.game ?? game).font(.subheadline.weight(.semibold)).lineLimit(1)
                    .accessibilityIdentifier("scanner.game")
                HStack(spacing: 5) {
                    Circle().fill(model.paused ? Color.secondary : (mode == "Live" ? .green : .orange))
                        .frame(width: 5, height: 5).accessibilityHidden(true)
                    Text(model.paused ? "Paused" : (mode == "Live" ? captureMode.title : "Mock · testing"))
                        .font(.caption2.weight(.semibold)).lineLimit(1).layoutPriority(1)
                        .accessibilityIdentifier("scanner.mode")
                    if !model.paused, let live = model.liveProvider {
                        ScannerCompactCameraStatus(provider: live)
                    }
                }.foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading).layoutPriority(1)

            Button {
                DiagnosticLog.shared.activity(.action, screen: .scanner,
                    action: model.paused ? .resumeScanner : .pauseScanner, state: activityState)
                model.paused.toggle()
                if model.paused { model.stop() } else { startIfReady() }
            } label: {
                Image(systemName: model.paused ? "play.fill" : "pause.fill").frame(width: 44, height: 44)
            }
            .accessibilityLabel(model.paused ? "Resume camera" : "Pause camera")
            .accessibilityIdentifier("scanner.pause")
            cameraOptions
            cameraFeedbackButton
        }.foregroundStyle(.primary).tint(.primary)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Color(red: 0.06, green: 0.08, blue: 0.12), ignoresSafeAreaEdges: .top)
            .environment(\.colorScheme, .dark)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("scanner.header")
    }

    private var cameraOptions: some View {
        Menu {
            Section {
                if let live = model.liveProvider {
                    ScannerCaptureModeMenu(provider: live, selection: $captureMode, blocked: !canEditScan || model.paused)
                }
                if purpose != .leftoverStock {
                    Picker("Game", selection: $game) {
                        ForEach(CatalogOptions.games(including: game), id: \.self) { Text($0) }
                    }.disabled(!canInterruptCapture)
                }
                if !purpose.updatesShowInventory, hasSavedBinderPages {
                    Button("Binder Pages", systemImage: "square.grid.3x3", action: openBinderPages)
                        .disabled(!canInterruptCapture || model.paused)
                        .accessibilityIdentifier("scanner.binderPages")
                }
            }
            if let live = model.liveProvider {
                recognitionOptions
                Section {
                    Button("New Scan Plus", systemImage: "icloud") {
                        guard canInterruptCapture, model.suspendForManualSearch() else { return }
                        showingNSPSettings = true
                    }.disabled(model.paused || !canInterruptCapture)
                    Button("TCGTracking Account", systemImage: "person.crop.circle", action: openConnection)
                        .disabled(!canInterruptCapture)
                    Button("Check Database Updates", systemImage: "arrow.down.circle") {
                        live.refreshDatabase()
                    }.disabled(model.paused || !canInterruptCapture)
                }
            }
            #if DEBUG
            Menu("Developer Testing") {
                Picker("Scanner source", selection: $mode) {
                    Text("Live Camera").tag("Live")
                    Text("Mock — sample cards").tag("Mock")
                }
            }
            #endif
        } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }
        .accessibilityLabel("Scanner options")
        .accessibilityIdentifier("scanner.options")
    }

    private var recognitionOptions: some View {
        Section("Recognition") {
            Toggle("Text Recognition Fallback", isOn: $textRecognitionEnabled)
                .accessibilityIdentifier("scanner.textRecognitionOption")
                .accessibilityHint("Reads card text once after a photo has no match. Live Scan offers Read Card Text.")
            if captureMode == .live {
                Toggle("Steady Card Border", isOn: $steadyCardBorder)
                    .disabled(!canInterruptCapture)
                    .accessibilityHint("Briefly retries a recently matched card border after small movements.")
                Button("Reset Card Recognition", systemImage: "arrow.clockwise") {
                    guard canInterruptCapture else { return }
                    DiagnosticLog.shared.activity(.action, screen: .scanner, action: .resetRecognition, state: activityState)
                    model.scanNextCard()
                }
                .disabled(!canInterruptCapture || model.paused)
                .accessibilityIdentifier("scanner.resetRecognition")
            }
            Button("Retry Live Scanner", systemImage: "arrow.triangle.2.circlepath") {
                model.stop()
                model.paused = false
                startIfReady()
            }
            scanIssueMenu
        }
    }

    @ViewBuilder private var cameraFeedbackButton: some View {
        let button = QuickFeedbackButton {
            guard visible, scenePhase == .active, canInterruptCapture, !showingManualSearchPrompt,
                  !pendingManualSearchFromReview, !model.manualSearchSuspended else { return }
            // A resting still already holds capture. Suspending it would discard
            // the photo available for a hosted retry after a missed match.
            if !model.paused, model.liveProvider?.photoState.isResting != true {
                guard model.suspendForManualSearch() else { return }
            }
            showingCameraFeedback = true
        }.disabled(reviewActionsBlocked || model.selected != nil || rescanTagCheck?.isReadingTags == true)
        if let live = model.liveProvider {
            button.modifier(ScanPreferenceCaptureAvailability(provider: live))
        } else {
            button
        }
    }

    private var reviewFeedbackButton: some View {
        // Keep the held recognition, condition choices and remaining binder
        // pockets intact while the feedback sheet covers this review.
        QuickFeedbackButton { showingReviewFeedback = true }
            .disabled(reviewActionsBlocked)
    }

    private var scanIssueMenu: some View {
        Menu {
            ForEach(ScannerIssueKind.allCases, id: \.rawValue) { issue in
                Button(issue.label) { model.liveProvider?.markScanIssue(issue) }
            }
        } label: { Label("Mark Scan Issue", systemImage: "flag") }
            .disabled(model.liveProvider == nil || model.paused || model.selectionInProgress || model.saving)
    }

    private var photoControlsVisible: Bool { captureMode == .photo && model.liveProvider != nil }

    private var cameraFooter: some View {
        let latestAddition = model.lastAddedItem
        return VStack(spacing: 5) {
            scannerSummary
            latestCardRow(last: latestAddition)
            binderPhotoShortcut
            if let leftoverStockWebsiteLocation {
                Text("Counting \(leftoverStockWebsiteLocation.name)")
                    .font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("scanner.leftoverStockLocation")
            }
            if !detailsCollapsed {
                ScannerRecentCards(list: list, usesListMarket: purpose == .standard, onSelect: openRecentCard, onDelete: deleteRecentCard,
                    rescanTagCheck: rescanTagCheck, previousRows: previousSourceRows, previousPrices: previousSourcePrices)
                    .disabled(model.selectionInProgress || model.saving || model.selected != nil || !session.isActive)
                    .layoutPriority(-1)
            }
            captureActions { scanPreferenceMenus }
            if textRecognitionEnabled, let live = model.liveProvider {
                ScannerTextRecognitionControls(provider: live,
                    enabled: session.isActive && !model.paused && model.selected == nil && !model.saving && !model.selectionInProgress)
            }
            if captureMode == .photo, let live = model.liveProvider {
                ScannerPhotoCaptureControls(provider: live, model: model, game: session.game ?? game,
                    enabled: session.isActive && !model.paused && model.selected == nil && !model.saving && !model.selectionInProgress,
                    isReadingTags: rescanTagCheck?.isReadingTags == true, searchEnabled: canEditScan,
                    onRetry: {
                        model.stop(); live.preparePhotoRetry(); model.paused = false; startIfReady()
                    }, onSearch: openManualSearch)
            } else {
                footerNavigationActions
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color(red: 0.06, green: 0.08, blue: 0.12).opacity(reduceTransparency ? 1 : 0.96),
                    in: RoundedRectangle(cornerRadius: 20))
    }

    private var scannerSummary: some View {
        let totals = purpose == .standard ? ListMarketPrices.shared.offers(for: list, rates: session.rates) : nil
        let layout = dynamicTypeSize >= .xxLarge || !previousSourceRows.isEmpty
            ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
        return layout {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(scannerTotal(totals))
                        .font(photoControlsVisible ? .footnote.bold() : .subheadline.bold()).monospacedDigit()
                        .minimumScaleFactor(0.9).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("scanner.totals")
                    if let totals, totals.unpricedQuantity > 0 && totals.unpricedQuantity < totals.quantity {
                        Text("\(totals.unpricedQuantity) unpriced")
                            .font(.caption).foregroundStyle(.orange)
                            .accessibilityIdentifier("scanner.unpriced")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { detailsCollapsed.toggle() }
                } label: {
                    Image(systemName: detailsCollapsed ? "chevron.up" : "chevron.down")
                        .font(.subheadline.weight(.semibold)).frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(detailsCollapsed ? "Show scanned cards" : "Hide scanned cards")
                    .accessibilityValue(detailsCollapsed ? "Collapsed" : "Expanded")
                    .accessibilityHint("Card totals and scan actions stay visible.")
                    .accessibilityIdentifier("scanner.detailsToggle")
            }
            if photoControlsVisible {
                captureActions {
                    HStack(spacing: 4) {
                        navigationShortcut
                        finishButton
                    }.disabled(!canEditScan)
                }
            }
        }
    }

    @ViewBuilder private func latestCardRow(last: InventoryCard?) -> some View {
        // Reserve the very same row on an empty collapsed photo scan. Adding,
        // copying or undoing a card must not move the framing corners or shutter.
        let reserved = photoControlsVisible && detailsCollapsed && purpose == .standard
        if let last {
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 6))
            layout {
                lastScanStatus(last: last)
                captureActions { scannerQuickActions(for: last.snapshot).disabled(!canEditScan) }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .trailing)
        } else if reserved {
            if list.cards.isEmpty {
                Label("No cards added yet", systemImage: "rectangle.stack")
                    .font(.subheadline).foregroundStyle(.white.opacity(0.84))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            } else {
                lastScanStatus(last: nil).frame(minHeight: 44)
            }
        } else {
            lastScanStatus(last: nil)
        }
    }

    private var scanPreferenceMenus: some View {
        let showsLocation = purpose != .leftoverStock && (!purpose.updatesShowInventory || onSwitchInventoryLocation != nil)
        let stacked = dynamicTypeSize >= .xxLarge
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            scanConditionMenu
                .frame(width: showsLocation && !stacked ? conditionWidth : nil)
            if showsLocation { scanInventoryLocationMenu }
        }
    }

    private func scanPreferenceLabel(_ title: String, value: String, abbreviation: String? = nil) -> some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.caption2).foregroundStyle(.white.opacity(0.8))
                ViewThatFits(in: .horizontal) {
                    Text(value).fixedSize(horizontal: true, vertical: false)
                    Text(abbreviation ?? value).truncationMode(.middle)
                }
                .font(.subheadline.weight(.semibold))
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.down").font(.caption2.weight(.bold)).accessibilityHidden(true)
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
    }

    private var scanInventoryLocation: ShowInventoryLocation? {
        rescanTagCheck?.location ?? leftoverStockInventoryScope ?? model.scanInventoryLocation
    }

    private var availableScanLocations: [ShowInventoryLocation] {
        purpose == .leftoverStock ? [] : websiteLocations.availableLocations
    }

    private var scanLocationOptions: [ShowInventoryLocation] {
        let options = availableScanLocations
        guard let current = scanInventoryLocation, !options.contains(current) else { return options }
        return options + [current]
    }

    private var scanLocationLabel: String { scanInventoryLocation.map(locationTitle) ?? "Unassigned" }

    private func locationTitle(_ scope: ShowInventoryLocation) -> String {
        guard let destination = websiteLocations.destination(for: scope) else { return scope.title }
        return websiteLocations.displayName(for: destination)
    }

    private var scanInventoryLocationMenu: some View {
        Menu {
            if let draft = rescanTagCheck {
                ForEach(scanLocationOptions) { location in
                    Button {
                        guard location != draft.location, canInterruptCapture else { return }
                        let mode = savedScanModeAtLocation?(location) ?? draft.mode
                        let destination = InventoryDestination(location: location, mode: mode)
                        if draft.mode == .replace || mode == .replace {
                            pendingInventoryDestination = destination
                        } else {
                            switchInventoryLocation(to: destination)
                        }
                    } label: {
                        if location == draft.location { Label(locationTitle(location), systemImage: "checkmark") }
                        else { Text(locationTitle(location)) }
                    }
                }
            } else {
                Picker("Scan location", selection: Binding(get: { model.scanInventoryLocation }, set: { location in
                    guard canInterruptCapture, let location else { return }
                    model.setScanInventoryLocation(location)
                })) {
                    if scanInventoryLocation == nil { Text("No destination").tag(nil as ShowInventoryLocation?) }
                    ForEach(scanLocationOptions) { Text(locationTitle($0)).tag(Optional($0)) }
                }.pickerStyle(.inline)
            }
        } label: {
            scanPreferenceLabel("Location", value: scanLocationLabel)
        }.buttonStyle(.plain)
            .accessibilityLabel("Scan location")
            .accessibilityValue(scanLocationLabel)
            .accessibilityHint("Sets the destination for upcoming cards.")
            .accessibilityIdentifier("scanner.inventoryLocation")
            .disabled(!canEditScan || scanLocationOptions.isEmpty)
    }

    private var canEditScan: Bool {
        session.isActive && !leavingScanner && model.selected == nil && !model.saving &&
            !model.selectionInProgress && rescanTagCheck?.isReadingTags != true
    }

    private var canInterruptCapture: Bool {
        canEditScan && model.liveProvider?.photoState != .processing &&
            model.liveProvider?.textRecognitionBusy != true && model.liveProvider?.preparingHostedPhoto != true
    }

    private func switchInventoryLocation(to destination: InventoryDestination) {
        guard canInterruptCapture, availableScanLocations.contains(destination.location), let onSwitchInventoryLocation else { return }
        do {
            try onSwitchInventoryLocation(destination.location, destination.mode)
            // Only a deliberate change while adding stock updates the next scan.
            // Opening a saved draft or moving between counts keeps its own scope.
            if purpose == .inventoryAddition, destination.mode == .add {
                InventoryProfile.current.defaults.set(destination.location.rawValue,
                                                      forKey: ScannerViewModel.scanInventoryLocationDefaultsKey)
            }
            model.stop()
        } catch {
            model.error = error.localizedDescription
        }
    }

    private var scanConditionMenu: some View {
        Menu {
            Picker("Preferred scan condition", selection: Binding(get: { model.scanCondition }, set: { condition in
                guard session.isActive, model.selected == nil, !model.saving, !model.selectionInProgress,
                      model.liveProvider?.photoState != .processing, model.liveProvider?.textRecognitionBusy != true else { return }
                model.setScanCondition(condition)
                DiagnosticLog.shared.activity(.action, screen: .scanner, action: .changeCondition, state: activityState)
            })) {
                ForEach(CatalogOptions.conditions, id: \.self) { Text($0).tag($0) }
            }.pickerStyle(.inline)
        } label: {
            scanPreferenceLabel(model.rescanConditions == nil ? "Condition" : "Default condition",
                                value: model.scanCondition, abbreviation: InventoryLabelDraft.shortCondition(model.scanCondition))
        }.buttonStyle(.plain)
            .accessibilityLabel("Preferred scan condition")
            .accessibilityValue(model.scanCondition)
            .accessibilityHint(model.rescanConditions == nil ? "Sets the starting condition for new scans."
                : "Used when no remaining copy matches this printing.")
            .accessibilityIdentifier("scanner.preferredCondition")
            .disabled(!session.isActive || model.selected != nil || model.saving || model.selectionInProgress)
    }

    private func scannerTotal(_ totals: OfferTotals?) -> String {
        if !previousSourceRows.isEmpty {
            let pending = list.quantity
            let total = previousSourceQuantity + pending
            return "\(total.formatted()) \(total == 1 ? "card" : "cards") in this source · \(pending.formatted()) waiting to add"
        }
        let quantity = totals?.quantity ?? list.quantity
        let count = "\(quantity) \(quantity == 1 ? "card" : "cards")"
        guard let totals else { return "\(count) counted" }
        if totals.quantity > 0 && totals.unpricedQuantity == totals.quantity { return "\(count) • unpriced" }
        return "\(count) • \(totals.market.money) \(totals.unpricedQuantity > 0 ? "known" : "market")"
    }

    @ViewBuilder private func lastScanStatus(last: InventoryCard?) -> some View {
        if detailsCollapsed, let latest = last ?? list.orderedCards.last {
            if let rescanTagCheck, rescanTagCheck.checkPriceTags || rescanTagCheck.hasRecordedTag(for: latest.id) {
                ScannerPriceTagFeedback(item: latest, draft: rescanTagCheck, includesCardName: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                let card = latest.snapshot
                let grade = InventoryLabelDraft.shortCondition(card.identity.condition)
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.mint).accessibilityHidden(true)
                    Text(card.name).lineLimit(1).truncationMode(.tail)
                    Text(grade).layoutPriority(1)
                    if purpose == .standard, last == nil, let price = ListMarketPrices.shared.value(for: card).price {
                        Text(price.money).layoutPriority(1)
                    }
                }
                .font(.caption.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("scanner.lastAdded")
            }
        } else if detailsCollapsed, list.cards.isEmpty, let latest = previousSourceRows.last,
                  let price = previousSourcePrices[latest.id] {
            Text("\(latest.card.name) · Tag read \(price.displayText)")
                .font(.caption.weight(.semibold)).frame(maxWidth: .infinity, alignment: .leading)
        } else if let rescanTagCheck, rescanTagCheck.checkPriceTags, list.cards.isEmpty,
                  !websiteLocations.isBinderLocation(rescanTagCheck.location) {
            Text("Keep the price tag in the frame.")
                .font(.caption).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var binderPhotoShortcut: some View {
        if let rescanTagCheck, websiteLocations.isBinderLocation(rescanTagCheck.location),
           captureMode == .live, model.liveProvider != nil {
            captureActions {
                Button("Use Photo Scan for Binder Pages", systemImage: "rectangle.grid.3x2") {
                    guard canInterruptCapture else { return }
                    captureMode = .photo
                }
                .buttonStyle(ScannerControlStyle(.secondary))
                .disabled(model.paused || !canEditScan)
                .accessibilityIdentifier("scanner.binderPhotoMode")
            }
        }
    }

    private var hasSavedBinderPages: Bool {
        (draft?.list ?? list).cards.contains { $0.binderPageID != nil }
    }

    private func openBinderPages() {
        guard canInterruptCapture, !model.paused, model.suspendForManualSearch() else { return }
        showingBinderPages = true
    }

    /// Observation of ScannerViewModel alone doesn't track the provider's published
    /// photo state. Hold the buttons while a photo or text read is in flight.
    @ViewBuilder private func captureActions<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if let live = model.liveProvider {
            content().modifier(ScanPreferenceCaptureAvailability(provider: live))
        } else {
            content()
        }
    }

    @ViewBuilder private var navigationShortcut: some View {
        if purpose.updatesShowInventory && hasSavedBinderPages {
            Button(action: openBinderPages) {
                if photoControlsVisible { Image(systemName: "square.grid.3x3") }
                else { navigationLabel("Pages", icon: "square.grid.3x3") }
            }
            .buttonStyle(ScannerControlStyle(.secondary))
            .frame(width: photoControlsVisible ? 44 : navigationButtonWidth)
            .accessibilityLabel("Binder Pages")
            .accessibilityIdentifier("scanner.binderPages")
            .disabled(model.paused)
        } else if !purpose.updatesShowInventory {
            Button(action: openListReview) {
                if photoControlsVisible { Image(systemName: "list.bullet") }
                else { navigationLabel(purpose == .leftoverStock ? "Cards" : "List", icon: "list.bullet") }
            }
            .buttonStyle(ScannerControlStyle(.secondary))
            .frame(width: photoControlsVisible ? 44 : navigationButtonWidth)
            .accessibilityLabel(purpose == .leftoverStock ? "Review counted cards" : "View List")
            .accessibilityIdentifier("scanner.viewList")
            .disabled(draft?.isCommitted == false)
        }
    }

    private var footerNavigationActions: some View {
        captureActions {
            HStack(spacing: 8) {
                finishButton
                navigationShortcut
                Button(action: openManualSearch) {
                    navigationLabel("Search", icon: "magnifyingglass")
                }
                .buttonStyle(ScannerControlStyle(.secondary))
                .frame(width: navigationButtonWidth)
                .accessibilityLabel("Search Manually")
                .accessibilityIdentifier("scanner.manualSearch")
            }
            .disabled(!canEditScan)
        }
    }

    private func openListReview() {
        guard canInterruptCapture, !showingListReview, draft?.isCommitted != false else { return }
        DiagnosticLog.shared.activity(.action, screen: .scanner, action: .openList, state: activityState)
        model.stop()
        showingListReview = true
        DiagnosticLog.shared.record("navigation.review_opened", ["phase": "scanner"])
    }

    // Reserve space for the full outcome label on the left. Secondary controls
    // can use symbols with VoiceOver labels on narrow screens and at large sizes.
    private var navigationButtonWidth: CGFloat { dynamicTypeSize >= .xxLarge ? 52 : 78 }

    private func navigationLabel(_ title: String, icon: String) -> some View {
        ViewThatFits(in: .horizontal) {
            Label(title, systemImage: icon).fixedSize()
            Text(title).fixedSize()
            Image(systemName: icon)
        }
    }

    private var finishAction: ScannerFinishAction {
        ScannerFinishAction(purpose: purpose, pendingQuantity: list.quantity, hasSavedList: draft?.isCommitted != false)
    }

    private var finishButton: some View {
        let action = finishAction
        let reading = rescanTagCheck?.isReadingTags == true
        return Button(action: performFinish) {
            HStack(spacing: 6) {
                if reading { ProgressView().tint(.black) }
                Text(action.title).monospacedDigit().lineLimit(2).minimumScaleFactor(0.8)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .buttonStyle(ScannerControlStyle(photoControlsVisible ? .finishLink : .finish))
        .layoutPriority(1)
        .accessibilityLabel(action.title)
        .accessibilityValue(reading ? "Reading price tags" : "")
        .accessibilityHint(action.hint(location: scanLocationLabel))
        .disabled(!action.isAvailable || reading)
        .accessibilityIdentifier(action.identifier)
    }

    private func performFinish() {
        guard canInterruptCapture, finishAction.isAvailable, !leavingScanner,
              countReview == nil, !closingAfterReview, !showingListReview else { return }
        do {
            switch purpose {
            case .inventoryRescan:
                guard let onReviewCount else { throw ShowInventoryRescanFailure.draftUnavailable }
                let review = try onReviewCount()
                model.stop()
                countReview = review
            case .inventoryAddition:
                guard let onFinishRescan else { throw ShowInventoryRescanFailure.draftUnavailable }
                try onFinishRescan(nil, .add)
                finishScanning()
            case .standard, .leftoverStock:
                try SessionService.finish(draft?.session ?? session, context: context)
                finishScanning()
            }
        } catch {
            model.error = error.localizedDescription
        }
    }

    private func scannerQuickActions(for card: CardCandidate) -> some View {
        let grade = model.rescanConditions == nil ? nil : InventoryLabelDraft.shortCondition(card.identity.condition)
        return HStack(spacing: 6) {
            Button {
                DiagnosticLog.shared.activity(.action, screen: .scanner, action: .undoAdd, state: activityState)
                model.undoLastAdd(list: list, context: context)
            } label: {
                if !dynamicTypeSize.isAccessibilitySize { Text("Undo") }
                else { Image(systemName: "arrow.uturn.backward") }
            }
            .accessibilityLabel("Undo Last Add")
            .accessibilityIdentifier("scanner.undoLastAdd")
            .disabled(!model.canUndoLastAdd)
            Button {
                DiagnosticLog.shared.activity(.action, screen: .scanner, action: .addCopy, state: activityState)
                model.addAnotherCopy(list: list, context: context)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "plus")
                    if !dynamicTypeSize.isAccessibilitySize { Text(grade ?? "Copy").lineLimit(1) }
                }
            }
            .accessibilityLabel("Add Another Copy")
            .accessibilityValue(grade ?? "")
            .accessibilityIdentifier("scanner.addAnotherCopy")
            .disabled(!model.canAddAnotherCopy)
        }
        .buttonStyle(ScannerControlStyle(.quickAction))
        .fixedSize(horizontal: true, vertical: false)
    }

    private var binderPosition: (id: UUID, index: Int, count: Int)? {
        guard let result = model.result, let index = result.binderIndex, let count = result.binderCount else { return nil }
        return (result.id, index, count)
    }

    private var reviewActionsBlocked: Bool {
        model.selectionInProgress || model.saving || !session.isActive
    }

    private func binderProgress(_ index: Int, _ count: Int) -> some View {
        Text("Card \(index) of \(count)")
            .font(.headline).fixedSize().accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("scanReview.binderProgress")
    }

    @ViewBuilder private var insertMissedCard: some View {
        if let page = model.binderPage {
            BinderInsertionMenu(names: page.occupiedNames) { slot in
                openManualSearchFromReview(insertingAt: slot)
            }.disabled(reviewActionsBlocked || model.quickActionCoolingDown || model.conditionRequest != nil)
        }
    }

    private func binderReviewHeader(index: Int, count: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack { binderProgress(index, count); Spacer(); insertMissedCard }
                VStack(alignment: .leading) { binderProgress(index, count); insertMissedCard }
            }
            if let page = model.binderPage, let review = model.result {
                BinderPageNavigator(page: page, active: review.id, compact: !review.hostedBinderPageImage) { id in
                    model.selectBinderPocket(id, from: review.id)
                }
                .disabled(reviewActionsBlocked || model.quickActionCoolingDown)
                let located = page.pockets.first(where: { $0.id == review.id })?.outline != nil
                if !located && review.hostedBinderPageImage {
                    Text("Position unavailable. Check the full photo before adding this match.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            let showSeparateImage = model.result?.hostedBinderPageImage == true ? model.binderPage?.image == nil : !hasSingleMatch
            if showSeparateImage, let data = model.result?.capturedImageData, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFit().frame(height: 148)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("Captured binder card")
                    .accessibilityIdentifier("scanReview.binderCapturedCard")
            }
        }
    }

    private func binderSkip(id: UUID) -> some View {
        Button("Skip This Card") {
            guard model.result?.id == id, !reviewActionsBlocked, !model.quickActionCoolingDown else { return }
            model.skipBinderCard()
        }.frame(minHeight: 44)
            .disabled(reviewActionsBlocked || model.quickActionCoolingDown)
            .accessibilityIdentifier("scanReview.binderSkip")
    }

    @ViewBuilder private var hostedReviewControls: some View {
        if let result = model.result, result.source == .hosted {
            Label("NSP matches · Prices from your selected market source", systemImage: "icloud")
                .font(.caption).foregroundStyle(.secondary)
        } else if captureMode == .photo, NSPAccount.shared.mode == .hybrid,
                  rescanTagCheck?.checkPriceTags != true, rescanTagCheck?.isReadingTags != true,
                  let provider = model.liveProvider, !provider.priceTagCaptureEnabled,
                  let result = model.result, result.source == .visual,
                  let data = result.capturedImageData, let key = TCGGameRegistry.scannerKey(for: session.game ?? game),
                  let pack = NSPCatalog.pack(key: key) {
            Button("Check with NSP", systemImage: "icloud") {
                guard model.result?.id == result.id, !reviewActionsBlocked else { return }
                comparisonPhoto = NSPPhotoRequest(photo: NSPPhoto(jpeg: data, binder: false),
                    pack: pack, mode: .hybrid, sessionID: session.id, reviewID: result.id)
            }
            .buttonStyle(.bordered).accessibilityIdentifier("nsp.checkLocal")
            .disabled(reviewActionsBlocked || model.quickActionCoolingDown)
        }
    }

    private func compareHosted(_ request: NSPPhotoRequest, matches: [NSPDetection]) {
        guard visible, scenePhase == .active, request.sessionID == session.id, session.isActive,
              request.reviewID == model.result?.id, request.reviewID != nil, !reviewActionsBlocked,
              NSPAccount.shared.mode == .hybrid, model.liveProvider?.priceTagCaptureEnabled == false else { return }
        if !model.reviewHosted(matches, photo: request.photo, pack: request.pack, replacing: request.reviewID) {
            model.error = "The comparison could not be applied. Your local matches are unchanged."
        }
    }

    @ViewBuilder private var confirmationReview: some View {
        if let request = model.conditionRequest {
            NavigationStack {
                List {
                    Section {
                        Text(request.card.name).font(.headline)
                        Text([request.card.set, request.card.number, request.card.identity.printing, request.card.identity.language]
                            .filter { !$0.isEmpty }.joined(separator: " · ")).font(.subheadline)
                    }
                    Section {
                        RescanConditionChoices(options: request.options, identifier: "scanReview.conditionChoice") { condition in
                            model.confirmCondition(condition, request: request, list: list, context: context)
                        }
                    } header: { Text("Choose a condition to add this copy") } footer: {
                        Text("Counts show the copies still to check in this location.")
                    }
                }
                .navigationTitle("Choose Condition").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { model.cancelConditionChoice() }
                    }
                    ToolbarItem(placement: .topBarTrailing) { reviewFeedbackButton }
                }
            }
        } else {
            matchReview
        }
    }

    @ViewBuilder private func conditionControl(_ card: CardCandidate) -> some View {
        let options = model.conditionOptions(for: card)
        ScanReviewDropdown(title: "Condition", value: options.count > 1 ? "Choose condition" : card.identity.condition,
            options: CatalogOptions.conditions, accessibilityID: "scanReview.condition", onChange: {
                DiagnosticLog.shared.activity(.action, screen: .scanReview, action: .changeCondition, state: activityState)
                model.changeCondition($0)
            })
            .disabled(model.selectionInProgress || model.saving || model.quickActionCoolingDown || !session.isActive)
        if options.count == 1, let only = options.first {
            Text("Saved as \(only.condition) · \(only.quantity) remaining")
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("scanReview.inheritedCondition")
        } else if options.count > 1 {
            Text("Multiple conditions remain. Choose this copy’s condition before adding it.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text(model.rescanConditions == nil ? "Applies to this card only. New scans start at \(model.scanCondition)."
                 : "Applies to this copy. Rescans use saved conditions when available.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func patternPicker(_ versions: [CardCandidate], current: CardCandidate) -> some View {
        let reviewID = model.result?.id
        let picker = Picker("Card version", selection: Binding(get: { current.identity.productID }, set: { id in
            guard model.result?.id == reviewID, !reviewActionsBlocked,
                  let version = versions.first(where: { $0.identity.productID == id }) else { return }
            model.choose(version)
        })) {
            ForEach(versions) { version in
                Text(PokemonPatternCatalog.label(for: version.identity.productID) ?? version.name)
                    .tag(version.identity.productID)
            }
        }.accessibilityIdentifier("scanReview.patternVersion")
        return VStack(alignment: .leading, spacing: 6) {
            Text("Check the pattern on your card").font(.subheadline.weight(.semibold))
            if dynamicTypeSize.isAccessibilitySize {
                picker.pickerStyle(.menu)
            } else {
                picker.pickerStyle(.segmented)
            }
        }
        .disabled(reviewActionsBlocked || model.quickActionCoolingDown)
    }

    private var hasSingleMatch: Bool {
        model.result?.candidates.count == 1 && model.patternVersions.isEmpty
    }

    private func reviewSettings(_ card: CardCandidate) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            conditionControl(card)
            if hasSingleMatch {
                printingChoice(for: card, draft: card)
                    .disabled(reviewActionsBlocked || model.quickActionCoolingDown)
            }
            if let leftoverStockWebsiteLocation {
                LabeledContent("Website location", value: leftoverStockWebsiteLocation.name)
                    .font(.subheadline).accessibilityIdentifier("scanReview.leftoverStockLocation")
            } else if purpose != .leftoverStock {
                LabeledContent("Inventory destination", value: scanLocationLabel)
                    .font(.subheadline).accessibilityIdentifier("scanReview.inventoryLocation")
            }
        }
    }

    @ViewBuilder private func printingChoice(for candidate: CardCandidate, draft: CardCandidate) -> some View {
        let options = model.printings(for: candidate)
        let productID = candidate.identity.productID
        let missingFinish = draft.identity.printing.isEmpty
        if missingFinish && options.isEmpty {
            if model.loadingHostedPrintings || model.priceLoading {
                ProgressView("Looking up printing…").font(.caption)
            } else {
                Button("Find Printing", systemImage: "magnifyingglass") {
                    manualQuery = candidate.name.components(separatedBy: " - ").first ?? candidate.name
                    openManualSearchFromReview()
                }.font(.subheadline).frame(minHeight: 44)
                    .accessibilityIdentifier("scanReview.findPrinting." + productID)
            }
        } else {
            ScanReviewDropdown(title: "Type / printing", value: missingFinish ? "Choose printing" : draft.identity.printing,
            options: options,
            accessibilityID: "scanReview.printing." + productID,
            accessibilityContext: candidate.name,
            onChange: {
                DiagnosticLog.shared.activity(.action, screen: .scanReview, action: .changePrinting, state: activityState)
                model.changePrinting($0, for: candidate)
            })
        }
    }

    private func confirmMatch(_ candidate: CardCandidate, draft: CardCandidate, reviewID: UUID?) {
        guard let reviewID, reviewID == model.result?.id, !reviewActionsBlocked, !model.quickActionCoolingDown else { return }
        if model.result?.needsVariantReview == true {
            if model.selected?.identity.productID != candidate.identity.productID { model.choose(candidate) }
            editionCheck = EditionCheck(reviewID: reviewID, card: draft)
        } else {
            DiagnosticLog.shared.activity(.action, screen: .scanReview, action: .addCard, state: activityState)
            model.selectAndAdd(candidate, list: list, context: context, reviewID: reviewID)
        }
    }

    private func singleMatch(_ card: CardCandidate) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(spacing: 14))
        let binder = binderPosition != nil
        let captured = model.result?.hostedBinderPageImage == true ? nil :
            model.result?.capturedImageData.flatMap { UIImage(data: $0) }
        let source = model.result?.source
        return VStack(alignment: .leading, spacing: 12) {
            layout {
                if let captured {
                    Image(uiImage: captured).resizable().scaledToFit().frame(width: 88, height: 124)
                        .accessibilityLabel(binder ? "Captured binder card" : "Captured card")
                        .accessibilityIdentifier(binder ? "scanReview.binderCapturedCard" : "Captured card")
                } else {
                    ScannerMatchArtworkView(card: card, cache: model.matchArtwork ?? .shared)
                        .frame(width: 88, height: 124).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(source == .hosted ? "NSP match" : source == .text ? "Text match" : "Closest match")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Text(card.name).font(.title3.bold()).accessibilityIdentifier("scanReview.matchName")
                    Text([card.set, card.number].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.subheadline).foregroundStyle(.secondary)
                    if !model.priceLoading, !card.identity.printing.isEmpty, model.conditionOptions(for: card).count <= 1 {
                        if let price = card.marketPrice {
                            Text(price.money).font(.title2.bold()).monospacedDigit()
                            Text("Market value").font(.caption).foregroundStyle(.secondary)
                        } else if purpose == .standard {
                            Text("Price unavailable").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            }
            if captured != nil, ScannerMatchArtworkRequest(card: card, quality: .defaultValue) != nil {
                DisclosureGroup("Compare with catalog image") {
                    ScannerMatchArtworkView(card: card, cache: model.matchArtwork ?? .shared)
                        .frame(maxWidth: .infinity, maxHeight: 210)
                        .accessibilityLabel("Catalog image of " + card.name)
                }.font(.subheadline).frame(minHeight: 44)
            }
            Divider()
            reviewSettings(card)
        }
        .padding(12).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }

    private func addTitle(_ card: CardCandidate) -> String {
        if card.identity.printing.isEmpty { return "Printing required" }
        if model.result?.needsVariantReview == true { return "Review edition" }
        if model.conditionOptions(for: card).count > 1 { return "Choose condition" }
        if binderPosition != nil {
            if let next = model.nextBinderPocket { return "Add and go to pocket \(next)" }
            return "Add and finish page"
        }
        if let price = card.marketPrice, !model.priceLoading { return "Add card · \(price.money)" }
        return "Add card"
    }

    private func addMatchButton(_ card: CardCandidate, reviewID: UUID) -> some View {
        let title = addTitle(card)
        return Button {
            confirmMatch(card, draft: card, reviewID: reviewID)
        } label: {
            Label(title, systemImage: "plus")
                .font(.headline).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .disabled(reviewActionsBlocked || model.quickActionCoolingDown || card.identity.printing.isEmpty)
        .accessibilityLabel([title, card.name, card.set, card.number, card.identity.printing, card.identity.condition]
            .filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityIdentifier("scanReview.add." + card.identity.productID)
    }

    private var reviewFooter: some View {
        let binder = binderPosition
        let layout = dynamicTypeSize >= .xxLarge
            ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 14))
        return VStack(spacing: 4) {
            if model.selectionInProgress { ProgressView("Adding your card…") }
            if hasSingleMatch, let card = model.selected, let id = model.result?.id {
                addMatchButton(card, reviewID: id)
            }
            layout {
                Button("Search Manually", systemImage: "magnifyingglass") { openManualSearchFromReview() }
                    .frame(minHeight: 44)
                    .disabled(reviewActionsBlocked || (binder != nil && model.quickActionCoolingDown))
                    .accessibilityIdentifier("scanReview.manualSearch")
                if let binder {
                    if model.hasMoreBinderCards {
                        Button("End Binder Scan", role: .destructive) {
                            guard model.result?.id == binder.id, !reviewActionsBlocked, !model.quickActionCoolingDown else { return }
                            endingBinderReview = binder.id
                        }.frame(minHeight: 44)
                            .disabled(reviewActionsBlocked || model.quickActionCoolingDown)
                            .accessibilityIdentifier("scanReview.binderEnd")
                    }
                } else {
                    Button(captureMode == .photo ? "Discard Photo" : "Discard & Scan Again", role: .destructive) {
                        DiagnosticLog.shared.activity(.action, screen: .scanReview, action: .resetRecognition, state: activityState)
                        model.scanNextCard()
                    }.frame(minHeight: 44)
                        .disabled(reviewActionsBlocked)
                }
            }.font(.subheadline.weight(.medium))
            if let binder { binderSkip(id: binder.id) }
        }
        .padding(.horizontal).padding(.top, 8)
        .frame(maxWidth: .infinity).background(.regularMaterial)
    }

    private var matchReview: some View {
        let binder = binderPosition
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let card = model.selected {
                        let matches = model.result?.candidates ?? []
                        let versions = model.patternVersions
                        let showsTopMatches = model.result?.source != .text
                        if let binder {
                            binderReviewHeader(index: binder.index, count: binder.count)
                        }
                        if model.result?.needsVariantReview == true {
                            Label("Check the stamp, set and printing. More than one edition may match.",
                                  systemImage: "exclamationmark.triangle.fill")
                                .font(.subheadline.weight(.medium)).foregroundStyle(.orange)
                                .accessibilityIdentifier("scanReview.variantWarning")
                        }
                        hostedReviewControls
                        if hasSingleMatch {
                            singleMatch(card)
                        } else if let version = versions.first(where: { $0.identity.productID == card.identity.productID })
                            ?? versions.first(where: { $0.identity.productID == matches.first?.identity.productID }) {
                            patternPicker(versions, current: version)
                            matchGrid([version], patternChoice: true)
                        } else if showsTopMatches {
                            if model.result?.requestedComparison == true {
                                Label("Both matches are uncertain. Check the set and card number before adding.",
                                      systemImage: "questionmark.circle")
                                    .font(.subheadline).foregroundStyle(.secondary)
                                    .accessibilityIdentifier("scanReview.uncertainPair")
                            }
                            matchGrid(Array(matches.prefix(2)), showsRank: true)
                        }
                        if model.result?.source == .text {
                            Label("Found from card text. Check the name, number, printing and condition before adding.", systemImage: "text.viewfinder")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .accessibilityIdentifier("scanReview.textSource")
                        }
                        if !hasSingleMatch, binder == nil, let data = model.result?.capturedImageData, let image = UIImage(data: data) {
                            Image(uiImage: image).resizable().scaledToFit().frame(height: 100)
                                .accessibilityLabel("Captured card")
                        }
                        if let metadata = card.marketPriceMetadata {
                            Text(metadata.summary).font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("scanReview.priceMetadata")
                        }
                        if !hasSingleMatch && binder == nil && model.conditionOptions(for: card).count <= 1 && model.result?.needsVariantReview != true {
                            Text(captureMode == .photo
                                 ? "Tap the correct match to add it. The camera reopens after review."
                                 : "Tap the correct match to add it, then scan the next card.")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        if let message = model.priceMessage {
                            Text(message).font(.caption).foregroundStyle(.secondary)
                            Button("Retry Market Price") {
                                DiagnosticLog.shared.activity(.action, screen: .scanReview, action: .retryPrice, state: activityState)
                                model.refreshPrice()
                            }.frame(minHeight: 44).disabled(model.priceLoading || model.selectionInProgress)
                        }
                        if !versions.isEmpty {
                            let other = matches.filter { candidate in
                                !versions.contains { $0.identity.productID == candidate.identity.productID }
                            }
                            if !other.isEmpty {
                                Text("Other matches").font(.headline).accessibilityAddTraits(.isHeader)
                                matchGrid(other)
                            }
                        } else if showsTopMatches {
                            if matches.count > 2 {
                                Text("Other matches").font(.headline).accessibilityAddTraits(.isHeader)
                                matchGrid(Array(matches.dropFirst(2)))
                            }
                        } else if !hasSingleMatch {
                            matchGrid(matches)
                        }
                        if model.priceLoading && !model.selectionInProgress { ProgressView("Checking market value…") }
                        NavigationLink {
                            CardResearchView(card: card)
                        } label: {
                            Label("Market & Graded Research", systemImage: "chart.line.uptrend.xyaxis")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                        }.disabled(model.selectionInProgress || model.saving || card.identity.printing.isEmpty)
                            .accessibilityIdentifier("scanReview.marketDetails")
                    }
                }.padding()
            }.id(binder?.id)
                .background(Color(uiColor: .systemGroupedBackground))
                .navigationTitle("Choose the Card").navigationBarTitleDisplayMode(.inline)
                .onAppear { DiagnosticLog.shared.activity(.screen, screen: .scanReview, state: activityState) }
                .onDisappear { DiagnosticLog.shared.activity(.exit, screen: .scanReview, state: activityState) }
                .toolbar(.visible, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) { scanIssueMenu }
                    ToolbarItem(placement: .topBarTrailing) { reviewFeedbackButton }
                }
                .safeAreaInset(edge: .top) {
                    if !hasSingleMatch, let card = model.selected {
                        reviewSettings(card)
                            .padding(.horizontal).padding(.vertical, 8).frame(maxWidth: .infinity)
                            .background(.regularMaterial)
                    }
                }
                .safeAreaInset(edge: .bottom) { reviewFooter }
                .sheet(item: $comparisonPhoto) { request in
                    NSPUploadPreview(request: request) { compareHosted(request, matches: $0) }
                }
                .confirmationDialog("Confirm the edition", isPresented: Binding(
                    get: { editionCheck != nil }, set: { if !$0 { editionCheck = nil } }),
                    titleVisibility: .visible, presenting: editionCheck) { check in
                        Button(model.conditionOptions(for: check.card).count > 1 ? "Choose Condition" : "Add This Edition") {
                            guard model.result?.id == check.reviewID, !reviewActionsBlocked else { return }
                            model.selectAndAdd(check.card, list: list, context: context, reviewID: check.reviewID)
                        }.accessibilityIdentifier("scanReview.confirmEdition")
                        Button("Keep Comparing", role: .cancel) {}
                    } message: { check in
                        Text([check.card.name, check.card.set, check.card.number, check.card.identity.printing]
                            .filter { !$0.isEmpty }.joined(separator: " · "))
                    }
                .confirmationDialog("End this binder scan?", isPresented: Binding(
                    get: { endingBinderReview != nil },
                    set: { if !$0 { endingBinderReview = nil } }),
                    titleVisibility: .visible, presenting: endingBinderReview) { id in
                        Button("End Binder Scan", role: .destructive) {
                            guard model.result?.id == id, !reviewActionsBlocked else { return }
                            model.scanNextCard()
                        }.accessibilityIdentifier("scanReview.binderEndConfirm")
                        Button("Keep Reviewing", role: .cancel) {}
                    } message: { _ in
                        Text("Cards already added stay in your list. The remaining cards will be skipped.")
                    }
                .failureAlert($model.error)
        }
    }

    private func matchGrid(_ candidates: [CardCandidate], showsRank: Bool = false, patternChoice: Bool = false) -> some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top),
            count: candidates.count == 1 || patternChoice || dynamicTypeSize.isAccessibilitySize ? 1 : 2)
        let reviewID = model.result?.id
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
            ForEach(candidates) { candidate in
                let draft = model.reviewCandidate(candidate)
                let productID = candidate.identity.productID
                let needsCondition = model.conditionOptions(for: draft).count > 1
                let missingFinish = draft.identity.printing.isEmpty
                let checkEdition = model.result?.needsVariantReview == true
                let matchRank = patternChoice ? "Selected version" :
                    (showsRank ? (candidate.id == candidates.first?.id ? "Closest match" : "Second match") : nil)
                VStack(alignment: .leading, spacing: 8) {
                    if let result = model.result, result.source == .hosted, !patternChoice {
                        Text(result.hostedProductIDs.contains(productID) ? "NSP match" : "On-device match")
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    printingChoice(for: candidate, draft: draft)
                    Button {
                        confirmMatch(candidate, draft: draft, reviewID: reviewID)
                    } label: {
                        CandidateMatchTile(card: draft, matchRank: matchRank, artwork: model.matchArtwork ?? .shared,
                            isSelected: model.selected?.identity.productID == productID, priceLoading: model.priceLoading,
                            needsCondition: needsCondition, checkEdition: checkEdition)
                    }.buttonStyle(.plain).disabled(missingFinish)
                        .accessibilityIdentifier("scanReview.add." + productID)
                        .accessibilityElement(children: .combine)
                        .accessibilityHint(missingFinish ? "Choose or find a printing first." :
                            checkEdition ? "Review this edition before adding." :
                            needsCondition ? "Choose this copy’s condition before adding."
                            : "Adds this match using its displayed printing and condition. Use the dropdowns to change them first.")
                    if model.rescanConditions != nil, model.selected?.identity.productID != productID {
                        Menu("Change Condition") {
                            ForEach(CatalogOptions.conditions, id: \.self) { value in
                                Button(value) { model.changeCondition(value, for: candidate) }
                            }
                        }.font(.subheadline).frame(minHeight: 44)
                            .accessibilityLabel("Change condition for " + draft.name)
                            .accessibilityIdentifier("scanReview.changeCondition." + productID)
                    }
                }.disabled(model.selectionInProgress || model.saving || model.quickActionCoolingDown || !session.isActive)
            }
        }
    }

    private var connectionView: some View {
        TCGTrackingConnectionView(continueTitle: "Return to Scanner") {
            guard !returningFromConnection, showingConnection else { return }
            returningFromConnection = true
            // The presenting binding owns dismissal. Updating setup state must
            // not invalidate a child environment dismiss action mid-tap.
            showingConnection = false
            DiagnosticLog.shared.record("connection.continued", ["phase": "scanner"])
        }
    }
    private func openConnection() {
        guard !returningFromConnection, !showingConnection,
              model.suspendForPricingConnection() else { return }
        showingConnection = true
        DiagnosticLog.shared.activity(.action, screen: .scanner, action: .openConnection, state: activityState)
        DiagnosticLog.shared.record("connection.opened", ["phase": "scanner"])
    }
    private func finishConnection() {
        returningFromConnection = false
        DiagnosticLog.shared.record("connection.closed")
        guard session.isActive else { return }
        if model.selected != nil { model.refreshPrice() }
        startIfReady()
    }
    private func openManualSearch() {
        guard canInterruptCapture, !showingManualSearch, !pendingManualSearchFromReview, selectedRecentCard == nil,
              model.suspendForManualSearch() else { return }
        showingManualSearchPrompt = false
        showingManualSearch = true
        DiagnosticLog.shared.activity(.action, screen: .scanner, action: .openManualSearch, state: activityState)
        DiagnosticLog.shared.record("scanner.manual_search_opened")
    }
    private func openManualSearchFromReview(insertingAt slot: Int? = nil) {
        let location = scanInventoryLocation
        guard session.isActive, !showingManualSearch, !pendingManualSearchFromReview,
              let condition = model.selected?.identity.condition else { return }
        if let slot {
            guard model.suspendForBinderInsertion(at: slot) else { return }
            manualSearchReviewCondition = model.scanCondition
        } else {
            guard model.suspendForManualSearch(discardSelection: true) else { return }
            manualSearchReviewCondition = condition
        }
        manualSearchReviewLocation = location
        showingManualSearchPrompt = false
        DiagnosticLog.shared.activity(.action, screen: .scanReview, action: .openManualSearch, state: activityState)
        // Clearing the held result dismisses its sheet. Present the catalog only
        // after that dismissal finishes, with recognition still suspended.
        pendingManualSearchFromReview = true
        manualSearchTransitionReady = false
    }
    private func finishRecognitionReview() {
        if visible { DiagnosticLog.shared.activity(.screen, screen: .scanner, state: activityState) }
        if pendingManualSearchFromReview {
            manualSearchTransitionReady = true
            startIfReady()
        } else if captureMode == .photo {
            requestPhotoPreview()
        }
    }
    private func requestPhotoPreview() {
        reopenPhotoPreview = true
        startIfReady()
    }
    private func finishManualSearch() {
        if let placement = savedPagePlacement {
            savedPagePlacement = nil
            let current = draft?.list ?? list
            if let row = current.cards.first(where: { $0.binderPosition == placement.position &&
                abs($0.addedAt.timeIntervalSince(placement.date)) < 0.000001 }) {
                model.didInsertSavedPocket()
                do { try rescanTagCheck?.skipBinderPageTag(for: row.id) }
                catch { model.error = error.localizedDescription }
            }
        }
        manualQuery = ""
        manualSearchReviewCondition = nil
        manualSearchReviewLocation = nil
        if model.resumeBinderAfterManualSearch() {
            reopenPhotoPreview = false
            return
        }
        if visible { DiagnosticLog.shared.activity(.screen, screen: .scanner, state: activityState) }
        if captureMode == .photo { reopenPhotoPreview = true }
        startIfReady()
    }
    private func openRecentCard(_ item: InventoryCard) {
        guard session.isActive, selectedRecentCard == nil, !showingManualSearch,
              !pendingManualSearchFromReview, model.suspendForManualSearch() else { return }
        DiagnosticLog.shared.activity(.action, screen: .scanner, action: .openCard, state: activityState)
        selectedRecentCard = item
    }
    private func deleteRecentCard(_ item: InventoryCard) {
        guard session.isActive, model.selected == nil, !model.selectionInProgress, !model.saving,
              selectedRecentCard == nil, !showingManualSearch, !pendingManualSearchFromReview else { return }
        DiagnosticLog.shared.activity(.action, screen: .scanner, action: .removeCard, state: activityState)
        let rowID = item.id
        if model.deleteScannedRow(item, session: draft?.session ?? session, list: draft?.list ?? list, context: context) {
            rescanTagCheck?.forgetTag(for: rowID)
        }
    }
    private func finishRecentCard() {
        if visible { DiagnosticLog.shared.activity(.screen, screen: .scanner, state: activityState) }
        startIfReady()
    }
    private func startIfReady() {
        guard !leavingScanner, !showingBinderPages, !showingNSPSettings, !showingCameraFeedback, !showingReviewFeedback,
              countReview == nil, !closingAfterReview else { return }
        if pendingManualSearchFromReview, manualSearchTransitionReady,
           visible, session.isActive, scenePhase == .active, !model.paused,
           !showingConnection, !returningFromConnection, !showingListReview, selectedRecentCard == nil {
            pendingManualSearchFromReview = false
            manualSearchTransitionReady = false
            showingManualSearch = true
            DiagnosticLog.shared.record("scanner.manual_search_opened")
            return
        }
        guard visible, scenePhase == .active, session.isActive, !showingConnection, !showingListReview,
              !returningFromConnection, !showingManualSearchPrompt, !showingManualSearch,
              !pendingManualSearchFromReview, selectedRecentCard == nil else { return }
        if reopenPhotoPreview && !model.paused {
            guard model.selected == nil else { return }
            // Set the framing intent before releasing a suspended preview or
            // starting a replacement document after backgrounding.
            model.liveProvider?.prepareNextPhoto()
            reopenPhotoPreview = false
        }
        model.resumeAfterManualSearch()
        guard !model.paused else { return }
        model.liveProvider?.setCaptureMode(captureMode)
        model.liveProvider?.setTextRecognitionEnabled(textRecognitionEnabled)
        model.configureInventoryTags(draft: rescanTagCheck, locations: websiteLocations)
        model.updateAvailableInventoryLocations(availableScanLocations)
        model.start(game: session.game ?? game, list: list, context: context, session: session, draft: draft,
            inventoryLocation: rescanTagCheck?.location ?? leftoverStockInventoryScope)
    }

    private func restart() {
        model.stop()
        let provider: any ScannerProvider
        if mode == "Live" { provider = TCGTrackingScannerProvider() } else { provider = MockScannerProvider() }
        model = ScannerViewModel(provider: provider, pricing: scannerPricing)
        prepareRescanConditions()
        startIfReady()
    }
}

private struct ScanPreferenceCaptureAvailability: ViewModifier {
    @ObservedObject var provider: TCGTrackingScannerProvider
    func body(content: Content) -> some View {
        content.disabled(provider.photoState == .processing || provider.textRecognitionBusy || provider.preparingHostedPhoto)
    }
}

private struct ScannerCompactCameraStatus: View {
    @ObservedObject var provider: TCGTrackingScannerProvider
    var body: some View {
        // The green dot and mode name already communicate photo readiness.
        if !provider.status.isEmpty, provider.status != "Photo Scan ready." {
            Text("· \(provider.status)").font(.caption2).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.updatesFrequently)
                .accessibilityIdentifier("scanner.cameraStatus")
        }
    }
}

/// Reversing scan-order metadata affects display only; saved row order is kept.
private struct ScannerRecentCards: View {
    let list: CardList
    let usesListMarket: Bool
    let onSelect: (InventoryCard) -> Void
    let onDelete: (InventoryCard) -> Void
    let rescanTagCheck: ShowInventoryScanDraft?
    let previousRows: [ShowIncomingCard]
    let previousPrices: [UUID: StickerPrice]
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let cards = Array(list.orderedCards.reversed())
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Scanned cards").font(.caption.weight(.semibold))
                Spacer()
                Text("Newest first").font(.caption2)
            }.foregroundStyle(.white.opacity(0.8))
            if cards.isEmpty && previousRows.isEmpty {
                Text("Your first card will appear here.")
                    .font(.caption).foregroundStyle(.white.opacity(0.8))
                    .accessibilityIdentifier("scanner.recentCards.empty")
            } else {
                ScrollViewReader { reader in
                    List {
                        if previousRows.isEmpty {
                            pendingRows(cards)
                        } else {
                            if !cards.isEmpty {
                                Section { pendingRows(cards) } header: { sectionTitle("Waiting to add") }
                            }
                            Section {
                                ForEach(previousRows.reversed()) { row in previousRow(row) }
                            } header: { sectionTitle("Previously added") }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .contentMargins(.vertical, 0, for: .scrollContent)
                    .onChange(of: cards.first?.id) { _, id in
                        if let id { reader.scrollTo(id, anchor: .top) }
                    }
                }
                .frame(maxHeight: dynamicTypeSize.isAccessibilitySize ? 220 :
                    min(190, 68 * CGFloat(cards.count + previousRows.count) + (previousRows.isEmpty ? 0 : 32)))
                .layoutPriority(-1)
                .accessibilityIdentifier("scanner.recentCards")
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4).background(.black.opacity(0.8))
            .textCase(nil).listRowInsets(EdgeInsets())
    }

    private func pendingRows(_ cards: [InventoryCard]) -> some View {
        ForEach(cards) { item in
            Button { onSelect(item) } label: {
                ScannerRecentCardRow(item: item, usesListMarket: usesListMarket, newest: item.id == cards.first?.id,
                                     rescanTagCheck: rescanTagCheck)
            }.buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Review or edit this scanned card.")
                .accessibilityIdentifier("scanner.recentCard." + item.id.uuidString)
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button("Delete", systemImage: "trash", role: .destructive) { onDelete(item) }
                        .accessibilityLabel("Delete " + item.snapshot.name)
                        .accessibilityIdentifier("scanner.deleteRecentCard." + item.id.uuidString)
                }
                .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                .listRowSeparatorTint(.white.opacity(0.15))
                .id(item.id)
        }
    }

    private func previousRow(_ row: ShowIncomingCard) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(row.card.name).font(.subheadline.weight(.semibold))
            Text([row.card.set, row.card.number, row.card.identity.printing, row.card.identity.condition, row.card.identity.language]
                .filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption2)
            Text("Qty \(row.quantity.formatted())").font(.caption2)
            if let price = previousPrices[row.id] {
                Text(row.quantity == 1 ? "Tag read \(price.displayText)" : "First copy’s tag read \(price.displayText)")
                    .font(.caption.weight(.semibold))
            }
        }
        .frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
        .accessibilityElement(children: .combine).accessibilityIdentifier("scanner.previousSourceRow." + row.id.uuidString)
        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
        .listRowSeparatorTint(.white.opacity(0.15))
    }
}

private struct ScannerRecentCardRow: View {
    let item: InventoryCard
    let usesListMarket: Bool
    let newest: Bool
    let rescanTagCheck: ShowInventoryScanDraft?

    var body: some View {
        let card = item.snapshot
        HStack(spacing: 10) {
            CardImageView(url: card.imageURL, context: .thumbnail) { phase in
                if let image = phase.image { image.resizable().scaledToFit() }
                else { Image(systemName: "rectangle.portrait").foregroundStyle(.white.opacity(0.7)) }
            }.frame(width: 32, height: 44).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(card.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    .accessibilityIdentifier(newest ? "scanner.lastAdded" : "scanner.recentName." + item.id.uuidString)
                Text([card.set, card.number].filter { !$0.isEmpty }.joined(separator: " • "))
                    .font(.caption2).lineLimit(1).foregroundStyle(.white.opacity(0.75))
                Text("\(card.identity.printing) • \(card.identity.condition) • Qty \(item.quantity)")
                    .font(.caption2).lineLimit(1).foregroundStyle(.white.opacity(0.75))
                if let rescanTagCheck, rescanTagCheck.checkPriceTags || rescanTagCheck.hasRecordedTag(for: item.id) {
                    ScannerPriceTagFeedback(item: item, draft: rescanTagCheck)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 2) {
                if rescanTagCheck != nil {
                    Text("Market").font(.caption2).foregroundStyle(.white.opacity(0.75))
                }
                let price = usesListMarket ? ListMarketPrices.shared.value(for: card).price : card.marketPrice
                Text(price?.money ?? "Unpriced").font(.subheadline.weight(.semibold)).monospacedDigit()
            }
            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.white.opacity(0.65))
        }.frame(minHeight: 68).contentShape(Rectangle())
    }
}

@MainActor private struct ScannerPriceTagFeedback: View {
    let item: InventoryCard
    let draft: ShowInventoryScanDraft
    var includesCardName = false

    private var message: String {
        if draft.isTagUnchecked(for: item.id) { return "Price tag skipped" }
        switch draft.tagReading(for: item.id) {
        case let .detected(tag)?:
            let price = item.quantity > 1 ? "First copy’s tag reads \(tag.displayText)" : "Tag reads \(tag.displayText)"
            switch ShowMarketStickerRead(reading: .detected(tag), marketPrice: item.snapshot.marketPrice)?.disposition {
            case .keep: return price + " · Keep tag"
            case .replace: return price + " · Replace tag"
            case .review, nil: return price + " · Check market price"
            }
        case .uncertain?:
            return draft.hasRecordedTag(for: item.id) ? "Check printed tag" : "No printed price recorded"
        case nil: return item.quantity > 1 ? "Reading first copy’s tag…" : "Reading tag…"
        }
    }

    var body: some View {
        Text(includesCardName ? "\(item.snapshot.name) · \(message)" : message)
            .font(.caption.weight(.semibold))
            .accessibilityIdentifier("scanner.priceTagFeedback." + item.id.uuidString)
    }
}

struct RescanConditionChoices: View {
    let options: [RescanConditionOption]
    let identifier: String
    let onChoose: (String) -> Void

    var body: some View {
        ForEach(options, id: \.condition) { option in
            Button {
                onChoose(option.condition)
            } label: {
                HStack {
                    Text(option.condition).fontWeight(.medium)
                    Spacer()
                    Text("\(option.quantity) left").monospacedDigit().foregroundStyle(.secondary)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }.accessibilityIdentifier(identifier + "." + option.condition)
        }
        let others = CatalogOptions.conditions.filter { value in !options.contains { $0.condition == value } }
        if !others.isEmpty {
            Menu("Other Condition") {
                ForEach(others, id: \.self) { value in Button(value) { onChoose(value) } }
            }.accessibilityIdentifier(identifier + ".other")
        }
    }
}

/// A separate menu button keeps opening an option from confirming the card.
private struct ScanReviewDropdown: View {
    let title: String
    let value: String
    let options: [String]
    let accessibilityID: String
    var accessibilityContext: String? = nil
    let onChange: (String) -> Void
    var body: some View {
        Menu {
            if options.contains(value) {
                Picker(title, selection: Binding(get: { value }, set: onChange)) {
                    ForEach(options, id: \.self) { Text($0) }
                }.pickerStyle(.inline)
            } else {
                ForEach(options, id: \.self) { option in Button(option) { onChange(option) } }
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title).font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.down").font(.caption.bold())
                }
                Text(value).font(.subheadline.bold()).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            }.padding(12).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                .contentShape(RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.borderless)
            .accessibilityLabel(accessibilityContext.map { title + " for " + $0 } ?? title)
            .accessibilityValue(value).accessibilityIdentifier(accessibilityID)
    }
}

@MainActor private struct CandidateMatchTile: View {
    let card: CardCandidate
    let matchRank: String?
    let artwork: ScannerMatchArtworkCache
    let isSelected: Bool
    let priceLoading: Bool
    let needsCondition: Bool
    let checkEdition: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let matchRank {
                Text(matchRank).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                thumbnail.frame(height: 86)
            } else {
                thumbnail.aspectRatio(5.0 / 7.0, contentMode: .fit)
            }
            Text(card.name).font(.headline).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 2) {
                if !card.set.isEmpty { Text(card.set) }
                if !card.number.isEmpty { Text(card.number).monospacedDigit() }
                if !card.identity.printing.isEmpty {
                    Text("\(card.identity.printing) • \(needsCondition ? "Choose condition" : card.identity.condition)")
                }
                if checkEdition && card.confidence > 0 && card.confidence <= 100 {
                    Text("\(Int(card.confidence.rounded()))% match").fontWeight(.semibold)
                }
            }.font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if isSelected && !needsCondition && !card.identity.printing.isEmpty {
                Text(priceLoading ? "Checking market value…" : (card.marketPrice?.money ?? "Price unavailable"))
                    .font(.caption.bold()).foregroundStyle(.primary)
            }
            HStack {
                if matchRank != nil {
                    Text(card.identity.printing.isEmpty ? "Printing required" : checkEdition ? "Review" : needsCondition ? "Choose" : "Add")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
                Spacer()
                Image(systemName: card.identity.printing.isEmpty ? "questionmark.circle" : checkEdition ? "checkmark.seal" : "plus.circle.fill")
                    .font(.title3).foregroundStyle(Color.accentColor).accessibilityHidden(true)
            }
        }.padding(10).frame(maxWidth: .infinity, alignment: .topLeading)
            .background(.background, in: RoundedRectangle(cornerRadius: 14))
            .overlay { RoundedRectangle(cornerRadius: 14).stroke(.secondary.opacity(0.25), lineWidth: 1) }
            .contentShape(RoundedRectangle(cornerRadius: 14))
    }

    private var thumbnail: some View {
        ZStack {
            Color.secondary.opacity(0.08)
            ScannerMatchArtworkView(card: card, cache: artwork).padding(4)
        }.clipShape(RoundedRectangle(cornerRadius: 10)).accessibilityHidden(true)
    }
}

struct CardSummaryView: View {
    let card: CardCandidate
    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            CardImageView(url: card.imageURL, context: .detail) { phase in
                if let image = phase.image { image.resizable().scaledToFit() }
                else { Image(systemName: "rectangle.portrait.on.rectangle.portrait").resizable().scaledToFit().padding().foregroundStyle(.secondary) }
            }.frame(width: 84, height: 118).background(.quaternary).clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 6) {
                Text(card.name).font(.title2.bold())
                Text("\(card.set) • \(card.number)")
                Text(card.identity.printing).foregroundStyle(.secondary)
                Text(card.marketPrice?.money ?? "Price unavailable").font(.headline)
            }
        }
    }
}
