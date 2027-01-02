import SwiftUI
import SwiftData
import UIKit
import UniformTypeIdentifiers

enum DiagnosticFileClipboard {
    static func provider(for file: URL) throws -> NSItemProvider {
        guard file.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let values = try file.resourceValues(forKeys: [.isRegularFileKey])
        guard values.isRegularFile == true, FileManager.default.isReadableFile(atPath: file.path) else {
            throw CocoaError(.fileReadUnknown)
        }
        let item = NSItemProvider()
        item.suggestedName = file.lastPathComponent
        // Register only a file, independent of how this iOS version classifies
        // the .jsonl extension. Do not offer a text representation of its bytes.
        item.registerFileRepresentation(forTypeIdentifier: UTType.data.identifier, fileOptions: [], visibility: .all) { completion in
            completion(file, false, nil)
            return nil
        }
        return item
    }
}

/// Everyday preferences stay on the tab; occasional maintenance is one step away.
@MainActor struct SettingsView: View {
    private let profiles = InventoryProfiles.shared
    @State private var showingSetup = false
    @AppStorage("defaultGame") private var game = "Pokémon"
    @AppStorage("sound") private var sound = false
    @AppStorage("haptics") private var haptics = true
    @AppStorage(CardImageQuality.defaultsKey) private var imageQuality = CardImageQuality.defaultValue.rawValue
    @State private var comparingImages = false
    @State private var showingConnection = false
    @State private var returningFromConnection = false

    var body: some View {
        let generation = profiles.resources.generation
        return Form {
            Section("Scan preferences") {
                Picker("Default game", selection: $game) {
                    ForEach(CatalogOptions.games(including: game), id: \.self) { Text($0) }
                }.accessibilityIdentifier("settings.defaultGame")
                Toggle("Sound effects", isOn: $sound).accessibilityIdentifier("settings.sound")
                Toggle("Haptic feedback", isOn: $haptics).accessibilityIdentifier("settings.haptics")
                NavigationLink { NSPSettingsView() } label: {
                    SettingsDestinationLabel("New Scan Plus", subtitle: "Recognition mode, cloud key and usage", symbol: "viewfinder", tint: .indigo)
                }.accessibilityIdentifier("settings.nsp")
            }
            Section {
                Picker("Image quality", selection: Binding(
                    get: { CardImageQuality(rawValue: imageQuality) ?? .defaultValue },
                    set: { imageQuality = $0.rawValue }
                )) {
                    ForEach(CardImageQuality.allCases) { quality in
                        Text(quality.settingTitle).tag(quality)
                    }
                }.pickerStyle(.segmented).accessibilityIdentifier("settings.cardImageQuality")
                Button {
                    comparingImages.toggle()
                } label: {
                    HStack {
                        Text("Compare options")
                        Spacer()
                        Image(systemName: comparingImages ? "chevron.up" : "chevron.down").accessibilityHidden(true)
                    }.frame(minHeight: 44)
                }
                .accessibilityValue(comparingImages ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("settings.compareImages")
                if comparingImages {
                    ForEach(CardImageQuality.allCases) { quality in
                        Text(quality.settingDetail).font(.subheadline)
                    }
                    Text("Low saves data and storage. This choice never changes recognition or print quality.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text("Card images")
            } footer: {
                if !comparingImages {
                    Text((CardImageQuality(rawValue: imageQuality) ?? .defaultValue).settingDetail)
                        .accessibilityIdentifier("settings.imageDetail")
                }
            }
            Section {
                MarketPricingInfo()
                Button {
                    guard !showingConnection, !returningFromConnection else { return }
                    showingConnection = true
                    DiagnosticLog.shared.record("connection.opened", ["phase": "settings"])
                } label: {
                    SettingsDestinationLabel("TCGTracking sign-in", subtitle: "Website account and IP access", symbol: "person.crop.circle", tint: .blue)
                }.disabled(returningFromConnection).accessibilityIdentifier("settings.websiteConnection")
                NavigationLink { ResearchConnectionView() } label: {
                    SettingsDestinationLabel("API connection", subtitle: "Market activity and graded research", symbol: "network", tint: .purple)
                }.accessibilityIdentifier("settings.researchConnection")
            } header: {
                Text("Prices & connections")
            } footer: {
                Text("Market prices use Open API without website sign-in. Your website connection is used for account features.")
            }
            Section("Account") {
                NavigationLink { InventoryProfilesView() } label: {
                    SettingsDestinationLabel("Inventory Profiles", subtitle: profiles.activeName, symbol: "person.2", tint: .indigo)
                }.accessibilityIdentifier("settings.profiles")
                NavigationLink { BetaAccessReviewView(accountStatus: profiles.activeName) } label: {
                    SettingsDestinationLabel("Feature Access", subtitle: "Website inventory, research and hosted scanning", symbol: "checkmark.shield", tint: .teal)
                }.accessibilityIdentifier("settings.access")
                Button {
                    showingSetup = true
                } label: {
                    SettingsDestinationLabel("Review Scanner Setup", subtitle: "Use this iPhone or connect TCGTracking",
                                             symbol: "list.bullet.clipboard", tint: .indigo)
                }.accessibilityIdentifier("settings.setup")
            }
            Section("Manage") {
                NavigationLink {
                    websiteLocationSettings
                } label: {
                    SettingsDestinationLabel("Website inventory locations", subtitle: "Choose the TCGTracking locations to use at shows",
                                             symbol: "shippingbox", tint: .teal)
                }.accessibilityIdentifier("settings.websiteInventoryLocations")
                PriceTagSellerSettings()
                NavigationLink { PriceTagDesignerView() } label: {
                    SettingsDestinationLabel("Price Tag Designer", subtitle: "Templates, logos and location defaults",
                                             symbol: "pencil.and.ruler", tint: .indigo)
                }.accessibilityIdentifier("settings.tagDesigner")
                NavigationLink { LabelPrinterSettingsView() } label: {
                    SettingsDestinationLabel("Label printer", subtitle: "Connect a D110 or D110-M and review your queue", symbol: "printer", tint: .indigo)
                }.accessibilityIdentifier("settings.labelPrinter")
                NavigationLink { OfferDefaultsSettingsView() } label: {
                    SettingsDestinationLabel("Offer defaults", subtitle: "Cash, trade and maximum buy rates", symbol: "percent", tint: .green)
                }.accessibilityIdentifier("settings.offerDefaults")
                NavigationLink { ScannerDatabaseSettingsView() } label: {
                    SettingsDestinationLabel("Scanner database", subtitle: "Saved recognition data and updates", symbol: "externaldrive", tint: .orange)
                }.accessibilityIdentifier("settings.scannerDatabase")
                NavigationLink { BetaFeedbackView() } label: {
                    SettingsDestinationLabel("Send Feedback", subtitle: "Preview a report for TestFlight or share it", symbol: "bubble.left.and.bubble.right", tint: .blue)
                }.accessibilityIdentifier("settings.feedback")
                NavigationLink { FeedbackHistoryView() } label: {
                    SettingsDestinationLabel("My Feedback", subtitle: "Saved reports and delivery status", symbol: "ladybug", tint: .indigo)
                }.accessibilityIdentifier("settings.feedbackHistory")
                NavigationLink { DiagnosticsSettingsView() } label: {
                    SettingsDestinationLabel("Diagnostics", subtitle: "Manage recording, sharing and exports", symbol: "waveform.path.ecg", tint: .pink)
                }.accessibilityIdentifier("settings.diagnostics")
                NavigationLink { AboutPrivacySettingsView() } label: {
                    SettingsDestinationLabel("About & Privacy", subtitle: "Version, storage and data sources", symbol: "info.circle", tint: .secondary)
                }.accessibilityIdentifier("settings.about")
            }
        }
        .navigationTitle("Settings")
        .quickFeedback(.account, screen: "Settings")
        .fullScreenCover(isPresented: $showingSetup) {
            BetaSetupView(accountStatus: profiles.activeName, reviewing: true) { path in
                if let path { profiles.finishSetup(for: generation, path: path) }
                showingSetup = false
            }
        }
        .fullScreenCover(isPresented: $showingConnection, onDismiss: {
            returningFromConnection = false
            DiagnosticLog.shared.record("connection.closed", ["phase": "settings"])
        }) {
            TCGTrackingConnectionView {
                guard showingConnection, !returningFromConnection else { return }
                returningFromConnection = true
                showingConnection = false
                DiagnosticLog.shared.record("connection.continued", ["phase": "settings"])
            }
        }
    }
}

/// Settings and the designer edit the same profile-owned name.
@MainActor struct PriceTagSellerSettings: View {
    var body: some View {
        let store = PriceTagDesignStore.shared
        NavigationLink {
            PriceTagSellerEditor(store: store)
        } label: {
            SettingsDestinationLabel("Price Tag Name", subtitle: store.sellerName ?? "No name on tags",
                                     symbol: "person.crop.rectangle", tint: .indigo)
        }
        .accessibilityIdentifier("settings.priceTagName")
    }
}

@MainActor struct PriceTagSellerEditor: View {
    let store: PriceTagDesignStore
    let onContinue: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var saveError: String?

    init(store: PriceTagDesignStore, onContinue: (() -> Void)? = nil) {
        self.store = store
        self.onContinue = onContinue
        _name = State(initialValue: store.sellerName ?? "")
    }

    var body: some View {
        let value = PriceTagDesignStore.normalizedSellerName(name)
        Form {
            Section {
                TextField("First name or nickname", text: $name)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .accessibilityIdentifier("priceTagName.field")
                if !name.isEmpty && value == nil {
                    Text("Use 1–12 characters on one line.").foregroundStyle(.red)
                }
            } header: {
                Text("Name on your tags")
            } footer: {
                Text("Customers will see this name on built-in PokéDen price tags. Use up to 12 characters. You can change it in Settings for this profile.")
            }

            Section {
                Button("Save Name") {
                    if let value { save(value) }
                }
                .disabled(value == nil || store.error != nil)
                .accessibilityIdentifier("priceTagName.save")
                if onContinue != nil || store.sellerName != nil {
                    Button(onContinue == nil ? "Remove Name" : "Continue Without a Name") { save(nil) }
                        .disabled(store.error != nil)
                        .accessibilityIdentifier("priceTagName.hide")
                }
                if let problem = store.error {
                    Text(problem).foregroundStyle(.orange)
                    Button("Reload Settings") {
                        store.reload()
                        if store.error == nil { name = store.sellerName ?? "" }
                    }
                } else if let saveError {
                    Text(saveError).foregroundStyle(.red)
                    if let onContinue {
                        Button("Continue Without Saving", action: onContinue)
                    }
                }
            }

            if let value {
                Section {
                    PriceTagSellerPreview(name: value)
                } header: {
                    Text("Sample tag · 30 × 14 mm")
                } footer: {
                    Text("Custom templates and saved print batches keep their own artwork.")
                }
            }
        }
        .navigationTitle("Price Tag Name")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
    }

    private func save(_ value: String?) {
        do {
            try store.setSellerName(value)
            if let onContinue { onContinue() } else { dismiss() }
        } catch {
            saveError = "Couldn’t save your price tag name. " + error.localizedDescription
        }
    }
}

@MainActor private struct PriceTagSellerPreview: View {
    let name: String
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().interpolation(.none).scaledToFit()
                    .frame(maxWidth: 300)
                    .accessibilityLabel("Sample PokéDen price tag for \(name), $25, Near Mint")
            } else {
                Text("Preview unavailable").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .onChange(of: name, initial: true) { _, value in
            var draft = CustomPriceTagDraft(priceCents: 2_500, copies: 1, paperSize: .small30x14)
            draft.pricePosition = LabelPaperPreferences.shared.pricePosition
            draft.sellerName = value
            draft.fields.condition = "NM"
            image = try? InventoryLabelRenderer.render(draft).previewImage
        }
    }
}

extension SettingsView {
    @MainActor private var websiteLocationSettings: WebsiteLocationSettingsView {
#if DEBUG
        if let fixtureID = ProcessInfo.processInfo.environment["SCANNER_WEBSITE_LOCATIONS_FIXTURE"].flatMap(UUID.init(uuidString:)),
           let defaults = UserDefaults(suiteName: "WebsiteLocationsFixture." + fixtureID.uuidString) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("WebsiteLocationsFixture." + fixtureID.uuidString)
            return WebsiteLocationSettingsView(store: ShowBudgetStore(url: url), provider: WebsiteLocationSettingsFixture(),
                                               registry: ShowWebsiteLocations(defaults: defaults))
        }
#endif
        return WebsiteLocationSettingsView()
    }
}

@MainActor struct WebsiteLocationSettingsView: View {
    private let store: ShowBudgetStore
    @State private var registry: ShowWebsiteLocations
    @State private var provider: any CardShowInventoryProviding
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @State private var folderPath: [String] = []
    @State private var query = ""
    @State private var discovered: Catalog?
    @State private var request: Task<Void, Never>?
    @State private var discoveryError: String?
    @State private var selectionError: String?
    @State private var restoredBindings = false
    @State private var needsSignIn = false
    @State private var showingConnection = false

    private struct Catalog {
        let locations: [CardShowInventoryLocation]
        let ids: Set<Int>
        let nameCounts: [String: Int]

        init(_ locations: [CardShowInventoryLocation]) {
            self.locations = locations
            ids = Set(locations.map(\.id))
            nameCounts = locations.reduce(into: [:]) { $0[$1.name.localizedLowercase, default: 0] += 1 }
        }
    }

    init(store: ShowBudgetStore? = nil, provider: (any CardShowInventoryProviding)? = nil,
         registry: ShowWebsiteLocations? = nil) {
        self.store = store ?? .shared
        _registry = State(initialValue: registry ?? .shared)
        _provider = State(initialValue: provider ?? CardShowInventoryWebsiteClient())
    }

    var body: some View {
        let catalog = discovered ?? Catalog(registry.knownDestinations)
        let included = registry.includedDestinations.values
        let includedIDs = Set(included.map(\.id))
        let missing = discovered == nil ? [] : included
            .filter { !catalog.ids.contains($0.id) }.sorted { $0.id < $1.id }
        let missingCatalog = Catalog(missing)
        let locations = missing.isEmpty ? catalog.locations : catalog.locations + missing
        return Form {
            Section {
                Button { refresh() } label: {
                    if request != nil {
                        HStack { ProgressView(); Text("Loading locations…") }
                    } else {
                        Label("Refresh Website Locations", systemImage: "arrow.clockwise")
                    }
                }.disabled(request != nil)
                    .accessibilityIdentifier("websiteLocations.refresh")
                if let discoveryError { Text(discoveryError).foregroundStyle(.secondary) }
                if needsSignIn {
                    Button("Sign in to TCGTracking") { showingConnection = true }
                        .disabled(request != nil).accessibilityIdentifier("websiteLocations.signIn")
                }
            }
            Section {
                if catalog.locations.isEmpty && discovered != nil {
                    Text("This account has no active inventory locations.").foregroundStyle(.secondary)
                }
                if !locations.isEmpty {
                    WebsiteLocationBrowserRows(locations: locations, path: $folderPath, search: $query) { location, title in
                        let name = location.name.localizedLowercase
                        let duplicates = catalog.nameCounts[name, default: 0] + missingCatalog.nameCounts[name, default: 0] > 1 ||
                            registry.matchesLocalName(location.name)
                        locationToggle(location, title: title, included: includedIDs.contains(location.id),
                                       duplicate: duplicates, missing: missingCatalog.ids.contains(location.id))
                    }
                }
            } header: {
                Text(discovered == nil ? "Saved locations" : "Website locations")
            } footer: {
                Text("Choose the inventories to use in the app. Turning off a location keeps its saved cards and history.")
            }
            if let selectionError { Section { Text(selectionError).foregroundStyle(.red) } }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search locations or folders")
        .navigationTitle("Website Inventory Locations").navigationBarTitleDisplayMode(.inline)
        .onAppear { refresh() }
        .onDisappear { cancel() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refresh() } else { cancel() }
        }
        .fullScreenCover(isPresented: $showingConnection, onDismiss: { refresh() }) {
            TCGTrackingConnectionView { showingConnection = false }
        }
    }

    private func locationToggle(_ location: CardShowInventoryLocation, title: String, included: Bool, duplicate: Bool, missing: Bool) -> some View {
        let websiteID = "Website ID " + String(location.id)
        let missingMessage = "Missing from this account"
        let accessibilityName = [title, duplicate ? websiteID : nil, missing ? missingMessage : nil].compactMap { $0 }.joined(separator: ", ")
        return Toggle(isOn: Binding(get: { included }, set: { included in
            do {
                try registry.setIncluded(included, destination: location, store: store)
                selectionError = nil
            } catch {
                selectionError = error.localizedDescription
            }
        })) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                if duplicate { Text(websiteID).font(.caption).foregroundStyle(.secondary) }
                if missing { Text(missingMessage).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .disabled(!store.isLoaded)
        .accessibilityLabel(accessibilityName)
        .accessibilityIdentifier("websiteLocations.include." + String(location.id))
    }

    private func refresh() {
        guard scenePhase == .active, !showingConnection, request == nil else { return }
        if !store.isLoaded { store.reload() }
        if !store.isLoaded {
            selectionError = "Local inventory could not be loaded. Refresh to try again."
        } else if !restoredBindings {
            do {
                let mirrors = try CardShowInventoryService.importedLists(context: context)
                registry.restoreBindings(store: store, mirrors: mirrors)
                restoredBindings = true
                selectionError = nil
            } catch {
                registry.restoreBindings(store: store)
                selectionError = "Could not load saved inventory locations. " + error.localizedDescription
            }
        }
        discoveryError = nil
        request = Task {
            defer { if !Task.isCancelled { request = nil } }
            do {
                let locations = try await provider.locations()
                try Task.checkCancellation()
                registry.updateNames(from: locations)
                discovered = Catalog(locations)
                needsSignIn = false
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                let failure = (error as? CardShowInventoryFailure) ?? (error as? CardShowInventoryValidationFailure)?.failure
                needsSignIn = failure == .signInRequired
                discovered = nil
                discoveryError = needsSignIn ? "Sign in to see this account’s inventory locations."
                    : "Could not load website locations. Try refreshing again."
            }
        }
    }

    private func cancel() {
        request?.cancel()
        request = nil
        provider.cancel()
    }
}

#if DEBUG
@MainActor private final class WebsiteLocationSettingsFixture: CardShowInventoryProviding {
    private var signInRequired = ProcessInfo.processInfo.environment["SCANNER_WEBSITE_LOCATIONS_SIGN_IN"] == "1"

    func locations() async throws -> [CardShowInventoryLocation] {
        if signInRequired {
            signInRequired = false
            throw CardShowInventoryFailure.signInRequired
        }
        return [.init(id: 5101, name: "Display case"), .init(id: 5102, name: "Trade box"),
                .init(id: 5103, name: "Trade box"), .init(id: 5104, name: "Vintage"),
                .init(id: 5105, name: "BATCH_PKMN_001"), .init(id: 5106, name: "BATCH_PKMN_010"),
                .init(id: 5107, name: "BATCH_MAGIC_001")]
    }

    func cancel() {}
}
#endif

private struct SettingsDestinationLabel: View {
    let title: String
    let subtitle: String
    let symbol: String
    let tint: Color

    init(_ title: String, subtitle: String, symbol: String, tint: Color) {
        self.title = title; self.subtitle = subtitle; self.symbol = symbol; self.tint = tint
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.body.weight(.semibold))
                .foregroundStyle(tint).frame(width: 34, height: 34)
                .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).foregroundStyle(.primary)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 3)
    }
}

private struct OfferDefaultsSettingsView: View {
    @AppStorage("cashPercentage") private var cashPercentage = 70.0
    @AppStorage("tradePercentage") private var tradePercentage = 80.0
    @AppStorage("maximumBuyPercentage") private var maximumBuyPercentage = 75.0

    var body: some View {
        Form {
            Section {
                rateSlider("Cash offer", value: $cashPercentage, accessibilityLabel: "Cash percentage")
                rateSlider("Trade credit", value: $tradePercentage, accessibilityLabel: "Trade percentage")
                rateSlider("Maximum buy", value: $maximumBuyPercentage, accessibilityLabel: "Maximum buy percentage")
            } footer: {
                Text("These rates are copied into new sessions. Adjust an existing session from its list review; saved estimates keep their rates. Individual card overrides are available in Edit Card.")
            }
        }.navigationTitle("Offer Defaults").navigationBarTitleDisplayMode(.inline)
    }

    private func rateSlider(_ title: String, value: Binding<Double>, accessibilityLabel: String) -> some View {
        VStack(spacing: 8) {
            HStack { Text(title); Spacer(); Text("\(Int(value.wrappedValue))%").monospacedDigit().foregroundStyle(.secondary) }
            Slider(value: value, in: 0...100, step: 1).accessibilityLabel(accessibilityLabel)
        }.padding(.vertical, 5)
    }
}

struct ScannerDatabaseSettingsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var databaseUpdater = ScannerDatabaseUpdater.shared
    @State private var gameCatalog = ScannerGameCatalog.shared
    @AppStorage("defaultGame") private var game = "Pokémon"
    @AppStorage("autoDatabaseUpdates") private var autoDatabaseUpdates = true
    @State private var isVisible = false
    @State private var clearingCache = false
    @State private var cacheMessage = false
    @State private var error: String?
    @State private var downloadReview: DatabaseDownloadReview?

    private struct DatabaseDownloadReview: Identifiable {
        let id = UUID()
        let game: String
        let refreshRequested: Bool
    }

    var body: some View {
        Form {
            Section {
                Picker("Game", selection: $game) {
                    ForEach(CatalogOptions.games(including: game), id: \.self) { Text($0).tag($0) }
                }.pickerStyle(.menu).accessibilityIdentifier("settings.databaseGame")
                Button(gameCatalog.isLoading ? "Checking Available Games…" : "Refresh Available Games") {
                    Task {
                        guard isVisible, scenePhase == .active else { return }
                        await gameCatalog.refresh()
                    }
                }.disabled(gameCatalog.isLoading).accessibilityIdentifier("settings.refreshDatabaseGames")
                if let status = gameCatalog.status {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.databaseGamesStatus")
                }
                Toggle("Automatic Database Updates", isOn: $autoDatabaseUpdates)
                    .accessibilityIdentifier("settings.autoDatabaseUpdates")
                    .onChange(of: autoDatabaseUpdates) { _, enabled in databaseUpdater.setEnabled(enabled) }
            } footer: {
                Text("Choose a game for future scans. Existing sessions keep their game. Recognition databases are checked at most once every seven days; the first download happens when you begin scanning.")
            }
            Section("Database status") {
                Text(databaseUpdater.status).font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings.databaseRefreshStatus")
                if let date = databaseUpdater.lastSuccessfulCheck(for: game) {
                    LabeledContent("Last successful refresh", value: date.formatted(date: .abbreviated, time: .shortened))
                        .accessibilityIdentifier("settings.lastDatabaseCheck")
                } else {
                    Text("No refresh has completed for this game yet.").foregroundStyle(.secondary)
                }
                if let date = databaseUpdater.lastAttempt(for: game) {
                    LabeledContent("Last refresh attempt", value: date.formatted(date: .abbreviated, time: .shortened))
                }
                Button("Preview Download Size", systemImage: "externaldrive") {
                    downloadReview = DatabaseDownloadReview(game: game, refreshRequested: false)
                }.frame(minHeight: 44)
                    .disabled(databaseUpdater.isRefreshing || clearingCache)
                    .accessibilityIdentifier("settings.previewDatabaseDownload")
                Button(databaseUpdater.isRefreshing ? "Refreshing Database…" : "Refresh Database Now", systemImage: "arrow.clockwise") {
                    downloadReview = DatabaseDownloadReview(game: game, refreshRequested: true)
                }.buttonStyle(.borderless).frame(minHeight: 44)
                    .disabled(databaseUpdater.isRefreshing || clearingCache)
                    .accessibilityIdentifier("settings.refreshDatabase")
            }
            Section {
                DisclosureGroup("Storage maintenance") {
                    Text("Clearing the cache removes downloaded recognition data and web resource caches. The next live scan may need another download. Lists, sessions and sign-in cookies are kept. Close the scanner first.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button(clearingCache ? "Clearing…" : "Clear Scanner Cache") {
                        clearingCache = true
                        Task {
                            defer { clearingCache = false }
                            do { try await TCGTrackingScannerProvider.clearStoredCache(); cacheMessage = true }
                            catch { self.error = "Could not clear the scanner database: " + error.localizedDescription }
                        }
                    }.disabled(clearingCache || databaseUpdater.isRefreshing)
                        .accessibilityIdentifier("settings.clearScannerCache")
                }
            } footer: {
                Text("Recognition-engine changes arrive through app updates. Market prices use a separate online lookup.")
            }
        }
        .navigationTitle("Scanner Database").navigationBarTitleDisplayMode(.inline)
        .sheet(item: $downloadReview) { review in
            ScannerDatabaseDownloadReviewSheet(game: review.game, refreshRequested: review.refreshRequested) {
                guard isVisible, scenePhase == .active, game == review.game, !clearingCache,
                      !databaseUpdater.isRefreshing else { return }
                databaseUpdater.refreshNow(game: review.game)
            }
        }
        .task {
            guard scenePhase == .active else { return }
            await gameCatalog.refreshIfNeeded()
        }
        .onAppear {
            isVisible = true
            databaseUpdater.setForeground(scenePhase == .active)
            databaseUpdater.setSettingsVisible(true, game: game)
        }
        .onDisappear {
            isVisible = false
            downloadReview = nil
            gameCatalog.cancel()
            databaseUpdater.setSettingsVisible(false, game: game)
        }
        .onChange(of: game) { _, game in
            downloadReview = nil
            if isVisible { databaseUpdater.setSettingsVisible(true, game: game) }
        }
        .onChange(of: scenePhase) { _, phase in
            databaseUpdater.setForeground(phase == .active)
            if phase != .active { downloadReview = nil; gameCatalog.cancel() }
            else if isVisible {
                Task {
                    guard isVisible, scenePhase == .active else { return }
                    await gameCatalog.refreshIfNeeded()
                }
            }
        }
        .failureAlert($error)
        .alert("Scanner cache cleared", isPresented: $cacheMessage) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The next live scan may need another database download. Your saved lists, sessions and sign-in cookies are kept.")
        }
    }
}

@MainActor private struct DiagnosticsSettingsView: View {
    @AppStorage("diagnosticsEnabled") private var diagnosticsEnabled = true
    @State private var printerTransfer = NiimbotImageTransferPreferences.shared
    @State private var printer = NiimbotPrinter.shared
    @State private var printQueue = LabelPrintQueue.shared
    @State private var diagnosticURL: URL?
    @State private var error: String?
    @State private var confirmClear = false
    @State private var copyNotice: String?
    @State private var issueNotice: String?
    @State private var visualChoiceCounts: (first: Int, alternate: Int)?

    private var recordingSettings: some View {
        let reports = InventoryProfiles.shared.resources.failureReports
        return Section {
            Toggle("Record diagnostics", isOn: Binding(get: { diagnosticsEnabled },
                set: { DiagnosticLog.shared.setRecordingEnabled($0) }))
                .accessibilityIdentifier("settings.recordDiagnostics")
            Toggle("Automatically share failure logs", isOn: Binding(get: { reports.isEnabled },
                set: { reports.setEnabled($0) }))
                .disabled(!diagnosticsEnabled || !reports.isAvailable)
                .accessibilityIdentifier("settings.shareFailureLogs")
        } footer: {
            if !reports.isAvailable {
                Text("Automatic sharing is unavailable because this build has no feedback service.")
                    .accessibilityIdentifier("settings.failureSharingUnavailable")
            } else if !diagnosticsEnabled {
                Text("Turn on recording to allow this profile to share failure logs.")
            } else {
                Text("Only after a failure, PokeDen sends a log to the developer’s private GitHub repository. It covers up to 30 minutes of active use in this profile and can include the game, screen names, event and error codes, timings, device health and software versions. It excludes photos and card data. Turn off sharing to discard pending automatic reports.")
            }
        }
    }

    var body: some View {
        Form {
            recordingSettings
            Section {
                Button("Mark Recent Issue", systemImage: "flag") {
                    issueNotice = DiagnosticLog.shared.markActivityIssue()
                        ? "Issue marked. Copy or export the diagnostic log to share the recent activity."
                        : "The issue could not be marked. Check diagnostic recording and storage."
                }.disabled(!diagnosticsEnabled).accessibilityIdentifier("settings.markIssue")
                if let issueNotice {
                    Text(issueNotice).font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.issueMarked")
                }
                Button("Copy Diagnostic Log", systemImage: "doc.on.doc") {
                    DiagnosticLog.shared.activity(.action, screen: .diagnostics, action: .copyDiagnostics)
                    copyNotice = nil
                    do {
                        let file = try DiagnosticLog.shared.exportForCopy()
                        let item = try DiagnosticFileClipboard.provider(for: file)
                        // Copy owns a separate temporary export. Share-sheet
                        // dismissal must not delete the clipboard's attachment.
                        UIPasteboard.general.setItemProviders([item], localOnly: true, expirationDate: nil)
                        copyNotice = "Diagnostic file copied. Paste it as an attachment."
                    } catch { self.error = "Could not copy the diagnostic file: " + error.localizedDescription }
                }.accessibilityIdentifier("settings.copyDiagnostics")
                if let copyNotice {
                    Label(copyNotice, systemImage: "checkmark.circle.fill")
                        .font(.footnote).foregroundStyle(.green)
                        .accessibilityIdentifier("settings.diagnosticsCopied")
                }
                Button("Export Diagnostic Log", systemImage: "square.and.arrow.up") {
                    DiagnosticLog.shared.activity(.action, screen: .diagnostics, action: .exportDiagnostics)
                    do { diagnosticURL = try DiagnosticLog.shared.export() }
                    catch { self.error = "Could not export the diagnostic file: " + error.localizedDescription }
                }.accessibilityIdentifier("settings.exportDiagnostics")
                if DiagnosticLog.shared.storageFailed {
                    Text("Diagnostics could not be written to local storage.").foregroundStyle(.orange)
                }
            } footer: {
                Text("Keeps about 512 KB of recent local events, including screen changes, important actions, selection/queue counts, scanner timings, save errors, device heat and memory warnings. Older events rotate out. Mark Recent Issue flags the last recorded app activity. Copy or export soon afterward to keep that context. Active health summaries include app memory/CPU, battery and responsiveness, plus available iOS crash/hang counts. Exports include daily scan, sticker and transaction counts for recorded periods in the last seven calendar days, plus current inventory totals when recording is on. Clear Log clears the diagnostic history for those counts. Card contents, prices, search text, credentials, images and call stacks are excluded. This does not record your screen. Copy puts the diagnostic file on the clipboard. Export opens file sharing.")
            }
            Section {
                if let visualChoiceCounts {
                    LabeledContent("First match saved", value: String(visualChoiceCounts.first))
                    LabeledContent("Alternate match saved", value: String(visualChoiceCounts.alternate))
                } else {
                    Text("Choice counts unavailable.").foregroundStyle(.secondary)
                }
            } header: {
                Text("Recent visual scan choices")
            } footer: {
                Text("Counts confirmed matches in the retained diagnostic log. A recorded Undo removes that confirmation.")
            }
            printerTransferTuning
            Section {
                Button("Clear Diagnostic Log", role: .destructive) {
                    DiagnosticLog.shared.activity(.action, screen: .diagnostics, action: .clearDiagnostics)
                    confirmClear = true
                }
                    .accessibilityIdentifier("settings.clearDiagnostics")
            }
        }
        .navigationTitle("Diagnostics").navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: Binding(get: { diagnosticURL != nil }, set: { if !$0 { cleanupDiagnostics() } })) {
            if let diagnosticURL { ShareSheet(url: diagnosticURL) }
        }
        .confirmationDialog("Clear saved diagnostic events?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear Log", role: .destructive) {
                do {
                    try DiagnosticLog.shared.clear()
                    copyNotice = nil
                    issueNotice = nil
                    refreshVisualChoiceCounts()
                }
                catch { self.error = error.localizedDescription }
            }
        } message: {
            Text("This also clears this profile’s pending automatic reports. Reports already sent to GitHub remain there.")
        }
        .failureAlert($error)
        .onAppear {
            DiagnosticLog.shared.activity(.screen, screen: .diagnostics)
            refreshVisualChoiceCounts()
        }
        .onDisappear { DiagnosticLog.shared.activity(.exit, screen: .diagnostics) }
    }

    private func refreshVisualChoiceCounts() {
        visualChoiceCounts = try? DiagnosticLog.shared.recentVisualChoiceCounts()
    }

    private var printerTransferTuning: some View {
        Section {
            Stepper(value: $printerTransfer.framesPerWrite, in: 1...NiimbotImageTransferConfiguration.maximumFrames) {
                LabeledContent("Frames per write", value: printerTransfer.framesPerWrite == 1
                    ? "1 frame" : "\(printerTransfer.framesPerWrite) frames")
            }.accessibilityIdentifier("settings.printerTransfer.frames")
            Stepper(value: $printerTransfer.byteLimit, in: 20...NiimbotImageTransferConfiguration.maximumBytes, step: 4) {
                LabeledContent("Batch byte limit", value: "\(printerTransfer.byteLimit) bytes")
            }.accessibilityIdentifier("settings.printerTransfer.bytes")
            Stepper(value: $printerTransfer.pacingMilliseconds,
                    in: 0...NiimbotImageTransferConfiguration.maximumPacingMilliseconds) {
                LabeledContent("Image pacing", value: "\(printerTransfer.pacingMilliseconds) ms/frame")
            }.accessibilityIdentifier("settings.printerTransfer.pacing")
            if printer.isConnected, printer.acknowledgedImageWriteCapacity > 0 {
                LabeledContent("Effective batch limit",
                    value: "\(min(printerTransfer.byteLimit, printer.acknowledgedImageWriteCapacity)) bytes")
                    .accessibilityIdentifier("settings.printerTransfer.effectiveBytes")
            }
            Button("Restore Defaults") { printerTransfer.reset() }
                .accessibilityIdentifier("settings.printerTransfer.reset")
        } header: {
            Text("Printer transfer tuning")
        } footer: {
            Text("Uses acknowledged Bluetooth writes (ACK). Batches are also capped by Bluetooth. One frame uses unbatched writes. Changes are saved for the next job. Change one value at a time when testing.")
        }
        .disabled(printer.isPrinting || printer.isConfiguringPaper || printQueue.isPrinting)
    }

    private func cleanupDiagnostics() {
        if let diagnosticURL { try? FileManager.default.removeItem(at: diagnosticURL.deletingLastPathComponent()) }
        diagnosticURL = nil
    }
}

private struct AboutPrivacySettingsView: View {
    private var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown" }
    private var appBuild: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown" }
    private var appRevision: String { Bundle.main.object(forInfoDictionaryKey: "ScannerWorkflowRevision") as? String ?? "Unknown" }

    var body: some View {
        Form {
            Section(AppIdentity.displayName) {
                LabeledContent("Version", value: appVersion)
                LabeledContent("Build", value: appBuild).accessibilityIdentifier("settings.appBuild")
                LabeledContent("Release", value: appRevision).accessibilityIdentifier("settings.appRevision")
            }
            Section("Market data") {
                Text("Market prices use the TCGTracking Open API for the exact condition, printing and language. Price lookups do not require website sign-in or a Beta API key.")
                Text("Open API prices are published daily. Up to four recently downloaded sets are cached across app launches and checked every 24 hours. Refresh Market Price checks sooner. Cached quotes retain their original dates; unavailable conditions stay unpriced.")
                Text("OppsV2 market activity covers active opportunities, so some cards have no activity data. Graded Research remains experimental and has separate product and grade coverage.")
            }
            Section("On this iPhone") {
                Text("Lists and sessions stay on this iPhone unless you export them. Live camera frames, barcode images and price-tag photos are processed on this phone.")
                Text("Label drafts and print progress are saved on this iPhone. Printing uses the Bluetooth printer you explicitly select while the app is open. Label prices are independent of inventory quantities, acquisition costs and show budgets.")
                Text("Website sign-in details, Direct Beta API credentials and the separate New Scan Plus key use device-only Keychain storage. Manage each credential from its own settings screen.")
            }
            Section("Internet requests & sharing") {
                Text("Automatic failure logs are off by default for each profile. If you turn them on in Diagnostics, PokeDen sends a private GitHub report only after a failure. The log covers up to 30 minutes of active use. Locking the phone, switching apps or closing PokeDen pauses the timer. Older events expire without an upload.")
                    .accessibilityIdentifier("settings.failureSharingPrivacy")
                Text("Quick feedback saves reports on this iPhone. If direct delivery is enabled, Send submits your note, screen name, app and iOS versions and any chosen image or diagnostics to a private GitHub repository through the developer’s service. Pending reports retry while this profile is active. Deleting the device copy cannot remove a submitted report or its attachments from GitHub.")
                Text("Game databases download from TCGTracking. Card artwork and market quotes use internet requests. Market activity and Research send selected catalog identifiers to TCGTracking or through your configured server.")
                Text("Photo recognition stays on this iPhone in On-Device mode. Cloud and Hybrid can send a photo directly to New Scan Plus after you confirm that upload. New Scan Plus says it stores matched photos to improve recognition. Retention periods and handling of unmatched photos are unspecified.")
                Text("PSA lookup sends the certification number to your configured server and its certification service. CSV and diagnostic exports use the iOS share sheet.")
            }
        }.navigationTitle("About & Privacy").navigationBarTitleDisplayMode(.inline)
    }
}
