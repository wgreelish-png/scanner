import AVFoundation
import Network
import SwiftData
import SwiftUI
import UIKit

extension ShowBudgetStore {
    /// Use the same inventory scope on the Show tab and its checklist.
    func availableCopies(in locations: [ShowInventoryLocation]) -> Int {
        let included = Set(locations)
        return inventory.reduce(0) { total, item in
            total + item.allocatedLocations.intersection(included).reduce(0) { $0 + item.quantity(in: $1) }
        }
    }
}

struct ShowPendingScans: Equatable {
    let lists: Int
    let additions: Int
    let counts: Int

    @MainActor init(sessions: [ScanSession], lists: [CardList], drafts: [ShowInventoryScanDraft.HomeResume]) {
        let active = Set(sessions.filter(\.isActive).compactMap(\.listID))
        self.lists = lists.filter { active.contains($0.id) }.count
        additions = drafts.filter { $0.mode == .add }.count
        counts = drafts.filter { $0.mode == .replace }.count
    }

    var isEmpty: Bool { lists + additions + counts == 0 }
    var detail: String {
        if isEmpty { return "No paused scans in your available locations." }
        return [lists > 0 ? "\(lists) \(lists == 1 ? "list" : "lists")" : nil,
                additions > 0 ? "\(additions) inventory \(additions == 1 ? "scan" : "scans")" : nil,
                counts > 0 ? "\(counts) post-show \(counts == 1 ? "count" : "counts")" : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

/// One user-initiated, uncached request for a fixed public sample. Never send
/// the seller's inventory, account information or paid research credentials.
enum ShowPricingCheck: Equatable {
    case idle, testing, available, noQuote, failed

    static func test(using loader: any OpenAPIHTTPDataLoading) async throws -> Self {
        let setID = 22872
        let url = URL(string: "https://openapi.tcgtracking.com/v1/3/sets/\(setID)/skus")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await loader.data(for: request)
        try Task.checkCancellation()
        guard response.url == url, response.statusCode == 200 else { return .failed }
        let sample = CardCandidate(identity: .init(game: "Pokémon", productID: "p:512035", printing: "Holofoil"),
            name: "Charmander - 044", set: "SV: Scarlet & Violet Promo Cards", number: "044",
            marketPrice: nil, confidence: 0, printings: ["Holofoil"])
        let details = try OpenAPIMarketPricing.parseDetails(data, for: sample, expectedSetID: setID)
        return details.quote?.marketPrice != nil ? .available : .noQuote
    }

    var detail: String {
        switch self {
        case .idle: "Tap to test a public sample card. No account needed."
        case .testing: "Checking the public price service…"
        case .available: "Sample price received. Individual prices can vary."
        case .noQuote: "Service reached. No matching sample price. Tap to retry."
        case .failed: "Couldn’t verify public pricing. Tap to retry."
        }
    }
}

@MainActor struct ShowReadinessView: View {
    let store: ShowBudgetStore
    let onOpenScan: (() -> Void)?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @AppStorage("defaultGame") private var defaultGame = "Pokémon"
    @Query(filter: #Predicate<ScanSession> { $0.statusRaw == "active" }) private var sessions: [ScanSession]
    @Query private var lists: [CardList]
    @State private var drafts: [ShowInventoryScanDraft.HomeResume] = []
    @State private var camera = ScannerCameraAuthorizationCoordinator.shared.authorizationStatus
    @State private var database: Database = .checking
    @State private var pricing: ShowPricingCheck = .idle
    @State private var connected: Bool?
    @State private var visible = false

    private enum Database: Equatable { case checking, saved, missing(Int), unavailable }
    private var active: Bool { visible && scenePhase == .active }
    private var locations: [ShowInventoryLocation] { ShowWebsiteLocations.shared.availableLocations }
    private var game: String { TCGGameRegistry.scannerKey(for: defaultGame) == nil ? "Pokémon" : defaultGame }

    var body: some View {
        List {
            Section("Offline scanning") {
                Picker("Game for new scans", selection: Binding(get: { game }, set: { defaultGame = $0 })) {
                    ForEach(CatalogOptions.games(including: game), id: \.self) { Text($0).tag($0) }
                }.accessibilityIdentifier("showReady.game")
                databaseRow
                cameraRow
            }
            Section("At the table") {
                NavigationLink { ShowBudgetView(store: store) } label: {
                    row("Sales setup", showDetail, ready: store.eligibleActiveShow != nil)
                }.accessibilityIdentifier("showReady.show")
                let copies = store.availableCopies(in: locations)
                NavigationLink { ShowWorkingInventoryView(store: store) } label: {
                    row("Inventory", stockDetail(copies), ready: store.isLoaded && copies > 0)
                }.accessibilityIdentifier("showReady.inventory")
                let pending = ShowPendingScans(sessions: sessions, lists: lists, drafts: drafts)
                scanLink("Saved scans", store.isLoaded ? pending.detail : "Inventory scans couldn’t be checked.",
                         ready: store.isLoaded && pending.isEmpty, identifier: "showReady.scans")
            }
            Section {
                let printer = NiimbotPrinter.shared
                NavigationLink { LabelPrinterSettingsView() } label: {
                    row("Label printer", printer.isConnected ? "\(printer.modelName) connected." : "Connect to print tags.",
                        ready: printer.isConnected ? true : nil)
                }.accessibilityIdentifier("showReady.printer")
                Button { pricing = .testing } label: {
                    row("Market pricing", connected == false ? "Offline. Connect for new prices." : pricing.detail,
                        ready: pricingReady)
                }
                .disabled(!active || pricing == .testing || connected == false)
                .accessibilityIdentifier("showReady.pricing")
            } header: {
                Text("Optional")
            } footer: {
                Text("You can scan downloaded games and manage local stock without a printer or a TCGTracking login.")
            }
        }
        .navigationTitle("Ready for Show").navigationBarTitleDisplayMode(.inline)
        .quickFeedback(.inventory, screen: "Ready for Show")
        .onAppear { visible = true; refresh() }
        .onDisappear { visible = false; pricing = .idle; connected = nil }
        .onChange(of: scenePhase) { _, phase in
            if visible && phase == .active { refresh() }
            else { pricing = .idle; connected = nil }
        }
        .onChange(of: locations) { _, _ in if active { refresh() } }
        .onChange(of: store.isLoaded) { _, _ in if active { refresh() } }
        .task(id: active ? game : nil) { if active { await checkDatabase() } }
        .task(id: active) { if active { await monitorNetwork() } }
        .task(id: pricing == .testing && active) {
            guard active, pricing == .testing else { return }
            let result = try? await ShowPricingCheck.test(using: NativeOpenAPIHTTPDataLoader())
            guard !Task.isCancelled else { return }
            pricing = result ?? .failed
        }
        .refreshable { refresh(); await checkDatabase() }
    }

    private func stockDetail(_ total: Int) -> String {
        guard store.isLoaded else { return "Couldn’t load local inventory." }
        return total == 0 ? "Add cards before selling." : "\(total.formatted()) \(total == 1 ? "card" : "cards") in available locations."
    }
    private var showDetail: String {
        if let show = store.eligibleActiveShow { return show.name + " · Ready today" }
        if let show = store.activeShow { return show.name + " · Check show dates" }
        return store.isLoaded ? "Choose a show to record transactions." : "Open Show Budget to retry loading."
    }
    private var pricingReady: Bool? {
        if pricing == .available { return true }
        if pricing == .failed || pricing == .noQuote { return false }
        return nil
    }

    @ViewBuilder private var databaseRow: some View {
        switch database {
        case .checking:
            row("Game database", "Checking files on this phone…", ready: nil)
        case .saved:
            row("Game database", "All files saved for \(game).", ready: true)
        case .missing(let count):
            let message = count > 0 ? "\(count) \(count == 1 ? "file" : "files") missing." : "Download needed."
            scanLink("Game database", message + " Start a scan on Wi-Fi.", ready: false, identifier: "showReady.download")
        case .unavailable:
            row("Game database", "Couldn’t check saved files. Pull down to retry.", ready: false)
        }
    }

    @ViewBuilder private var cameraRow: some View {
        switch camera {
        case .authorized: row("Camera", "Access allowed.", ready: true)
        case .notDetermined:
            Button {
                Task { @MainActor in
                    _ = await ScannerCameraAuthorizationCoordinator.shared.authorize()
                    camera = ScannerCameraAuthorizationCoordinator.shared.authorizationStatus
                }
            } label: { row("Camera", "Allow camera access", ready: false) }
            .accessibilityIdentifier("showReady.allowCamera")
        case .denied:
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            } label: { row("Camera", "Allow camera access in iPhone Settings", ready: false) }
            .accessibilityIdentifier("showReady.cameraSettings")
        case .restricted: row("Camera", "Access is restricted on this device.", ready: false)
        @unknown default: row("Camera", "Check camera access in Settings.", ready: false)
        }
    }

    @ViewBuilder private func scanLink(_ title: String, _ detail: String, ready: Bool, identifier: String) -> some View {
        if let onOpenScan {
            Button(action: onOpenScan) {
                HStack {
                    row(title, detail, ready: ready)
                    Spacer()
                    Text("Scan").font(.subheadline.weight(.medium))
                }
            }.accessibilityIdentifier(identifier)
        } else {
            row(title, detail, ready: ready).accessibilityIdentifier(identifier)
        }
    }

    private func row(_ title: String, _ detail: String, ready: Bool?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: ready == true ? "checkmark.circle.fill" : ready == false ? "exclamationmark.circle" : "circle")
                .foregroundStyle(ready == true ? Color.green : ready == false ? Color.orange : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.medium))
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }.multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }

    private func refresh() {
        camera = ScannerCameraAuthorizationCoordinator.shared.authorizationStatus
        drafts = ShowInventoryScanDraft.homeResumes(store: store, locations: locations)
    }

    private func checkDatabase() async {
        let requested = game
        database = .checking
        do {
            let plan = try await ScannerDownloadPreviewService.shared.savedPreview(game: requested)
            guard !Task.isCancelled, active, game == requested else { return }
            database = plan?.missingFiles == 0 ? .saved : .missing(plan?.missingFiles ?? 0)
        } catch {
            guard !Task.isCancelled, active, game == requested else { return }
            database = .unavailable
        }
    }

    private func monitorNetwork() async {
        let monitor = NWPathMonitor()
        let updates = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        monitor.pathUpdateHandler = { path in updates.continuation.yield(path.status != .unsatisfied) }
        monitor.start(queue: DispatchQueue(label: "PokeDen.Readiness.Network"))
        defer { monitor.cancel(); updates.continuation.finish() }
        for await online in updates.stream {
            guard !Task.isCancelled else { return }
            connected = online
            if !online { pricing = .idle }
        }
    }
}
