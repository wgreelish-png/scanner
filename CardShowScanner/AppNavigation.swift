import SwiftUI
import SwiftData
import UIKit

extension EnvironmentValues {
    @Entry var openFinishedScanList: (@MainActor (UUID) -> Void)? = nil
}

/// Tabs navigate; only an explicit scan action creates a list or opens capture.
struct HomeView: View {
    private enum Section: Hashable { case lists, scan, show, research, settings }
    @State private var section: Section = .scan
    @State private var listsNavigationID = UUID()
    @State private var listsPath: [SavedListRoute] = []
    @State private var scanNavigationID = UUID()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var context

    var body: some View {
        TabView(selection: $section) {
            NavigationStack(path: $listsPath) {
                SavedListsView(onOpenScan: openScan)
            }
            .id(listsNavigationID)
            .tabItem { Label("Lists", systemImage: "rectangle.stack") }
            .tag(Section.lists)

            NavigationStack {
                ScanHomeView(onOpenLists: openLists)
            }
            .id(scanNavigationID)
            .tabItem { Label("Scan", systemImage: "viewfinder") }
            .tag(Section.scan)

            NavigationStack { ShowHomeView(onOpenScan: openScan) }
                .tabItem { Label("Show", systemImage: "calendar") }
                .tag(Section.show)

            NavigationStack {
                ResearchHubView(onOpenScan: openScan, openSettings: { section = .settings })
            }
            .tabItem { Label("Research", systemImage: "chart.xyaxis.line") }
            .tag(Section.research)

            NavigationStack { SettingsView() }
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(Section.settings)
        }
        .environment(\.openFinishedScanList, openFinishedScanList)
        .task { await ListMarketPrices.shared.restore() }
        .task(id: scenePhase == .active && FeedbackOutbox.current.hasPendingDelivery) {
            guard scenePhase == .active else { return }
            let feedback = FeedbackOutbox.current
            while feedback.hasPendingDelivery && !Task.isCancelled {
                await feedback.retryQueued()
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            }
        }
        .tint(.indigo)
        .toolbarBackground(.visible, for: .tabBar)
        .onChange(of: section) { _, _ in
            DiagnosticLog.shared.activity(.action, screen: activityScreen, action: .changeSection)
        }
        .onAppear {
            BetaAllowlistForegroundObserver.shared.setForeground(scenePhase == .active)
            if scenePhase == .active { synchronizeBudgetOutcomes() }
        }
        .onChange(of: scenePhase) { _, phase in
            BetaAllowlistForegroundObserver.shared.setForeground(phase == .active)
            if phase == .active { synchronizeBudgetOutcomes() }
        }
        .onDisappear { BetaAllowlistForegroundObserver.shared.setForeground(false) }
    }

    private var activityScreen: DiagnosticActivityScreen {
        switch section {
        case .lists: .lists
        case .scan: .scanHome
        case .show: .showHome
        case .research: .research
        case .settings: .settings
        }
    }

    private func synchronizeBudgetOutcomes() {
        do { _ = try ListBudgetOutcomeService.synchronizePending(context: context) }
        catch { DiagnosticLog.shared.record("outcome_budget.recovery_deferred", ["reason": "pending_sync"]) }
    }

    /// Explicit destination actions start at that tab's root. Ordinary tab
    /// changes keep their existing stacks and do not start a camera or session.
    private func openLists() {
        listsPath = []
        listsNavigationID = UUID()
        section = .lists
    }
    private func openFinishedScanList(_ listID: UUID) {
        // Replace the entire scan stack, including any earlier game, so Back
        // and a later visit to Scan can't reopen a completed camera session.
        scanNavigationID = UUID()
        listsNavigationID = UUID()
        listsPath = [SavedListRoute(id: listID)]
        section = .lists
    }
    private func openScan() {
        scanNavigationID = UUID()
        section = .scan
    }
}

@MainActor private struct ScanHomeView: View {
    private typealias PausedScan = ShowInventoryScanDraft.HomeResume
    private enum InventoryRoute: Hashable {
        case new(ShowInventoryLocation, String)
        case resume(PausedScan)
    }

    let onOpenLists: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Query(sort: \ScanSession.startedAt, order: .reverse) private var sessions: [ScanSession]
    @Query private var lists: [CardList]
    @AppStorage("defaultGame") private var savedGame = "Pokémon"
    @AppStorage(ScannerViewModel.scanInventoryLocationDefaultsKey, store: InventoryProfile.current.defaults)
    private var savedLocation = ShowInventoryLocation.unassigned.rawValue
    @AppStorage("hasChosenBatchGame") private var hasChosenGame = false
    @AppStorage("autoDatabaseUpdates") private var autoDatabaseUpdates = true
    @State private var isVisible = false
    @State private var destination: UUID?
    @State private var draft: ScanBatchDraft?
    @State private var inventoryTarget: InventoryRoute?
    @State private var pausedScans: [PausedScan] = []
    @State private var expanded = false
    @State private var showingLeftoverStock = false
    @State private var leftoverStore = LeftoverStockStore.shared
    @State private var error: String?

    private var registry: ShowWebsiteLocations { .shared }
    private var stock: ShowBudgetStore { .shared }
    private var game: String { TCGGameRegistry.scannerKey(for: savedGame) == nil ? "Pokémon" : savedGame }
    private var active: ScanSession? { sessions.first { $0.isActive } }
    private var activeList: CardList? {
        guard let active else { return nil }
        return lists.first { $0.id == active.listID }
    }
    private var canOpenScanner: Bool {
        isVisible && destination == nil && draft == nil && inventoryTarget == nil && !showingLeftoverStock
    }
    private var inventoryUnavailable: String? {
        if !stock.isLoaded { return "Inventory unavailable. Check Show → Inventory." }
        if stock.isSaving { return "Saving inventory…" }
        if LabelPrintQueue.shared.isPrinting || NiimbotPrinter.shared.isPrinting ||
            NiimbotPrinter.shared.isConfiguringPaper { return "Wait for the printer to finish." }
        return nil
    }

    var body: some View {
        let locations = registry.availableLocations
        let location = ScannerViewModel.preferredLocation(savedLocation, in: locations)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                resumeSection(for: location)
                VStack(alignment: .leading, spacing: 12) {
                    ScanHomeOptions(game: game, onGame: { savedGame = $0 },
                                    locations: locations, location: location,
                                    onLocation: { savedLocation = $0.rawValue })
                    Text("Start a new scan").font(.headline).accessibilityAddTraits(.isHeader)
                        .padding(.top, 6)
                    newScanActions(for: location)
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("Continue").font(.headline).accessibilityAddTraits(.isHeader)
                    links
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 16)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("Scan")
        .quickFeedback(.scan, screen: "Scan")
        .navigationBarTitleDisplayMode(.large)
        .navigationDestination(item: $destination) { id in
            if let session = sessions.first(where: { $0.id == id }) { BatchScannerDestination(session: session) }
        }
        .navigationDestination(item: $draft) { draft in
            DraftScannerDestination(draft: draft)
        }
        .navigationDestination(item: $inventoryTarget) { route in
            switch route {
            case .new(let location, let game):
                CardShowInventoryView(initialGame: game, entry: .newScan, inventoryLocation: location)
            case .resume(let saved):
                CardShowInventoryView(initialGame: saved.game ?? game, entry: .scanner,
                                      inventoryLocation: saved.location, homeResume: saved)
            }
        }
        .navigationDestination(isPresented: $showingLeftoverStock) { LeftoverStockView() }
        .failureAlert($error)
        .onAppear {
            isVisible = true
            refreshScans()
            DiagnosticLog.shared.activity(.screen, screen: .scanHome)
            ScannerDatabaseUpdater.shared.setEnabled(autoDatabaseUpdates)
            ScannerDatabaseUpdater.shared.setForeground(scenePhase == .active)
            ScannerDatabaseUpdater.shared.setHomeVisible(true, game: game)
        }
        .onDisappear {
            isVisible = false
            DiagnosticLog.shared.activity(.exit, screen: .scanHome)
            ScannerDatabaseUpdater.shared.setHomeVisible(false, game: game)
        }
        .onChange(of: locations) { _, _ in refreshScans() }
        .onChange(of: stock.isLoaded) { _, _ in refreshScans() }
        .onChange(of: game) { _, game in
            guard isVisible else { return }
            ScannerDatabaseUpdater.shared.setHomeVisible(true, game: game)
        }
        .onChange(of: sessions.first(where: { $0.id == destination })?.listID) { previous, current in
            // A list can be deleted from Lists while this tab retains its stack.
            // Retire that route instead of reopening a deleted list's scanner.
            if previous != nil && current == nil { destination = nil }
        }
        .onChange(of: draft?.session.listID) { previous, current in
            if previous != nil && current == nil && draft?.isCommitted == true { draft = nil }
        }
        .onChange(of: autoDatabaseUpdates) { _, enabled in ScannerDatabaseUpdater.shared.setEnabled(enabled) }
        .onChange(of: scenePhase) { _, phase in
            ScannerDatabaseUpdater.shared.setForeground(phase == .active)
            if phase == .active { refreshScans() }
        }
    }

    private func refreshScans() {
        guard isVisible else { return }
        pausedScans = ShowInventoryScanDraft.homeResumes(store: stock, locations: registry.availableLocations)
    }

    private func newScanActions(for location: ShowInventoryLocation) -> some View {
        let name = registry.scannerTitle(for: location)
        let paused = pausedScans.contains { $0.location == location }
        let hint = paused ? "Resume \(name) above or change the destination." : "Add to \(name) when you finish."
        return VStack(spacing: 10) {
            Button {
                guard canOpenScanner, inventoryUnavailable == nil, !paused,
                      registry.availableLocations.contains(location) else { return }
                ScannerDatabaseUpdater.shared.setHomeVisible(false, game: game)
                inventoryTarget = .new(location, game)
            } label: {
                actionLabel("Scan into Inventory", detail: inventoryUnavailable ?? hint,
                            icon: "shippingbox.fill", prominent: !paused && inventoryUnavailable == nil)
            }
            .buttonStyle(.plain)
            .disabled(paused || inventoryUnavailable != nil)
            .accessibilityIdentifier("home.scanInventory")

            Button(action: start) {
                actionLabel("Scan into List", detail: "Review a new list without changing stock.",
                            icon: "rectangle.stack.fill")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("home.startNewScan")
        }
    }

    @ViewBuilder private func resumeSection(for location: ShowInventoryLocation) -> some View {
        if activeList != nil || !pausedScans.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Resume Scanning").font(.headline).accessibilityAddTraits(.isHeader)
                if let active, let activeList { resumeList(active, list: activeList) }
                // Keep the selected location visible even when older scans are collapsed.
                let first = pausedScans.first { $0.location == location } ?? pausedScans.first
                if let first { resumeInventory(first) }
                if pausedScans.count > 1 {
                    if expanded {
                        ForEach(pausedScans.filter { $0.id != first?.id }) { resumeInventory($0) }
                    }
                    Button(expanded ? "Show fewer scans" : "Show \(pausedScans.count - 1) more") {
                        expanded.toggle()
                    }
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .accessibilityIdentifier("home.moreScans")
                }
            }
        }
    }

    private func resumeInventory(_ scan: PausedScan) -> some View {
        let isCount = scan.mode == .replace
        let name = registry.scannerTitle(for: scan.location)
        let title = isCount ? "Post-show count · \(name)" : "Inventory · \(name)"
        let detail = [scan.game, scan.quantity.map(cardCount), inventoryUnavailable].compactMap { $0 }
        return Button {
            guard canOpenScanner, inventoryUnavailable == nil else { return }
            DiagnosticLog.shared.activity(.action, screen: .scanHome, action: .resumeScanner)
            ScannerDatabaseUpdater.shared.setHomeVisible(false, game: game)
            inventoryTarget = .resume(scan)
        } label: {
            actionLabel(title, detail: detail.isEmpty ? "Continue saved scan" : detail.joined(separator: " · "),
                        icon: isCount ? "checklist" : "shippingbox")
        }
        .buttonStyle(.plain)
        .disabled(inventoryUnavailable != nil)
        .accessibilityHint("Resume scanning in \(name)")
        .accessibilityIdentifier((isCount ? "home.resumeCount." : "home.resumeInventory.") + scan.location.rawValue)
    }

    private func resumeList(_ session: ScanSession, list: CardList) -> some View {
        let count = leftoverStore.active?.countListIDs.contains(list.id) == true
        let title = count ? "Stock count · \(list.name)" : "List · \(list.name)"
        let details = [session.game, cardCount(list.quantity), count ? nil : ListMarketPrices.shared.total(for: list.cards).listLabel]
        return Button {
            guard canOpenScanner, session.isActive, session.listID == list.id else { return }
            DiagnosticLog.shared.activity(.action, screen: .scanHome, action: .resumeScanner,
                state: .init(cardCount: list.quantity))
            ScannerDatabaseUpdater.shared.setHomeVisible(false, game: game)
            if count { showingLeftoverStock = true }
            else { destination = session.id }
        } label: {
            actionLabel(title, detail: details.compactMap { $0 }.joined(separator: " · "),
                        icon: count ? "checklist" : "rectangle.stack")
        }
        .buttonStyle(.plain)
        .accessibilityHint("Resume scanning this list")
        .accessibilityIdentifier("home.continueScan")
    }

    private func cardCount(_ quantity: Int) -> String {
        "\(quantity.formatted()) \(quantity == 1 ? "card" : "cards")"
    }

    private func actionLabel(_ title: String, detail: String, icon: String, prominent: Bool = false) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.title3).frame(width: 26)
                .foregroundStyle(prominent ? Color.white : .indigo).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline).foregroundStyle(prominent ? Color.white : .primary)
                Text(detail).font(.subheadline).foregroundStyle(prominent ? Color.white.opacity(0.93) : .secondary)
            }
            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption.bold())
                .foregroundStyle(prominent ? Color.white : .secondary).accessibilityHidden(true)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(prominent ? Color(red: 0.30, green: 0.22, blue: 0.78) : Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16))
        .contentShape(Rectangle())
    }

    private var links: some View {
        VStack(spacing: 0) {
            Button(action: onOpenLists) {
                continueLabel("Open Existing List", icon: "folder")
            }
            .accessibilityIdentifier("home.openExistingLists")
            Divider()
            NavigationLink { SessionHistoryView() } label: {
                continueLabel("Session History", icon: "clock.arrow.circlepath")
            }.accessibilityIdentifier("home.sessions")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private func continueLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).frame(width: 26).foregroundStyle(.indigo).accessibilityHidden(true)
            Text(title)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary).accessibilityHidden(true)
        }.frame(minHeight: 52).contentShape(Rectangle())
    }

    private func start() {
        guard canOpenScanner else { return }
        DiagnosticLog.shared.activity(.action, screen: .scanHome, action: .open)
        ScannerDatabaseUpdater.shared.setHomeVisible(false, game: game)
        do {
            draft = try SessionService.prepareDraft(game: game)
            hasChosenGame = true
        } catch {
            self.error = error.localizedDescription
            ScannerDatabaseUpdater.shared.setHomeVisible(isVisible, game: game)
        }
    }
}

extension ShowWebsiteLocations {
    func scannerTitle(for location: ShowInventoryLocation) -> String {
        guard let website = destination(for: location) else { return localTitle(for: location) }
        return displayName(for: website)
    }
}

/// Preferences apply to future cards. Only an explicit scan action starts capture.
@MainActor private struct ScanHomeOptions: View {
    let game: String
    let onGame: (String) -> Void
    let locations: [ShowInventoryLocation]
    let location: ShowInventoryLocation
    let onLocation: (ShowInventoryLocation) -> Void
    @AppStorage(ScannerViewModel.scanConditionDefaultsKey) private var savedCondition = "Near Mint"
    @AppStorage("scannerCaptureMode") private var camera = ScannerCaptureMode.live
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var browsingLocations = false

    private var registry: ShowWebsiteLocations { .shared }
    private var condition: String { ScannerViewModel.preferredCondition(savedCondition) }
    private var layout: AnyLayout {
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 12))
    }

    var body: some View {
        VStack(spacing: 0) {
            layout {
                choice("Game", value: game, id: "home.game") {
                    ForEach(CatalogOptions.games(including: game), id: \.self) { option in
                        optionButton(option, selected: option == game) { onGame(option) }
                    }
                }
                choice("Camera", value: camera.title, id: "home.camera") {
                    ForEach(ScannerCaptureMode.allCases, id: \.rawValue) { mode in
                        optionButton(mode.title, selected: mode == camera) { camera = mode }
                    }
                }
            }
            Divider()
            layout {
                choice("Condition", value: condition, id: "home.condition") {
                    ForEach(CatalogOptions.conditions, id: \.self) { option in
                        optionButton(option, selected: option == condition) { savedCondition = option }
                    }
                }
                destination
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 3)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
        .sheet(isPresented: $browsingLocations) {
            NavigationStack {
                ShowInventoryLocationBrowser(store: .shared, registry: registry, locations: locations,
                                             selected: location, title: "Scan Destination") { selected in
                    select(selected)
                    browsingLocations = false
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { browsingLocations = false }
                    }
                }
            }
        }
    }

    @ViewBuilder private var destination: some View {
        let name = registry.scannerTitle(for: location)
        if locations.count > 6 {
            Button { browsingLocations = true } label: {
                preferenceLabel("Destination", value: name)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Destination")
            .accessibilityValue(name)
            .accessibilityIdentifier("home.scanInventoryLocation")
        } else {
            choice("Destination", value: name, id: "home.scanInventoryLocation") {
                ForEach(locations) { scope in
                    optionButton(registry.scannerTitle(for: scope), selected: scope == location) { select(scope) }
                }
            }
        }
    }

    private func select(_ scope: ShowInventoryLocation) {
        guard registry.availableLocations.contains(scope) else { return }
        onLocation(scope)
    }

    private func choice<Content: View>(_ title: String, value: String, id: String,
                                       @ViewBuilder content: () -> Content) -> some View {
        Menu(content: content) { preferenceLabel(title, value: value) }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(value)
            .accessibilityIdentifier(id)
    }

    private func optionButton(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }

    private func preferenceLabel(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 4) {
                Text(value).font(.subheadline.weight(.semibold)).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.indigo)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 10).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }
}
