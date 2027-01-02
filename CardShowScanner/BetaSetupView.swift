import SwiftUI

/// A guide preference never establishes a website session or grants API access.
enum BetaSetupPath: String, CaseIterable {
    case standalone, tcgTracking

    var steps: [BetaSetupStep] {
        switch self {
        case .standalone: [.scanner, .review]
        case .tcgTracking: [.account, .locations, .scanner, .services, .review]
        }
    }
}

enum BetaSetupStep: Hashable {
    case welcome, account, locations, scanner, services, review

    var title: String {
        switch self {
        case .welcome: "How do you want to start?"
        case .account: "Your account"
        case .locations: "Show locations"
        case .scanner: "Set up your scanner"
        case .services: "Optional services"
        case .review: "Ready to scan"
        }
    }
}

struct BetaSetupFlow {
    private(set) var path: BetaSetupPath?
    private(set) var position = 0

    var steps: [BetaSetupStep] { path?.steps ?? [] }
    var step: BetaSetupStep { path == nil ? .welcome : steps[position] }
    var canAdvance: Bool { position + 1 < steps.count }

    mutating func choose(_ choice: BetaSetupPath) {
        path = choice
        position = 0
    }

    mutating func advance() {
        if canAdvance { position += 1 }
    }

    mutating func back() {
        if position == 0 { path = nil }
        else { position -= 1 }
    }
}

/// A saved credential and a successful request are different pieces of evidence.
/// This summary holds neither the secret nor an inferred subscription tier.
enum BetaSetupCredentialStatus: Equatable {
    case unchecked, notConfigured, saved, previouslyVerified, unavailable

    static func read(_ hasCredential: () throws -> Bool) -> Self {
        do { return try hasCredential() ? .saved : .notConfigured }
        catch { return .unavailable }
    }

    static func nsp(configured: Bool, hasUsage: Bool, keyUnavailable: Bool) -> Self {
        if keyUnavailable { return .unavailable }
        guard configured else { return .notConfigured }
        return hasUsage ? .previouslyVerified : .saved
    }

    var label: String {
        switch self {
        case .unchecked: return "Not checked"
        case .notConfigured: return "Not set up"
        case .saved: return "Credentials saved on this iPhone"
        case .previouslyVerified: return "Key verified earlier this session"
        case .unavailable: return "Saved credentials unavailable"
        }
    }
}

@MainActor struct BetaSetupView: View {
    let accountStatus: String
    let onFinish: (BetaSetupPath?) -> Void
    let reviewing: Bool

    @State private var flow = BetaSetupFlow()
    @State private var signingIn = false
    @State private var finished = false
    @AppStorage("defaultGame") private var game = "Pokémon"

    init(accountStatus: String, reviewing: Bool = false, onFinish: @escaping (BetaSetupPath?) -> Void) {
        self.accountStatus = accountStatus
        self.reviewing = reviewing
        self.onFinish = onFinish
    }

    var body: some View {
        NavigationStack {
            Form {
                VStack(alignment: .leading, spacing: 14) {
                    if flow.path == nil {
                        Image("PokeDenBadge")
                            .resizable().scaledToFit().frame(width: 88, height: 88)
                            .clipShape(Circle()).accessibilityLabel("PokéDen Collectibles")
                            .accessibilityIdentifier("betaSetup.badge")
                    } else {
                        Text("Step \(flow.position + 1) of \(flow.steps.count)")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                        ProgressView(value: Double(flow.position + 1), total: Double(flow.steps.count))
                            .accessibilityHidden(true)
                    }
                    Text(flow.step.title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    if flow.path == nil {
                        Text("Choose where to manage your inventory. You can connect an account later in Settings.")
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                switch flow.step {
                case .welcome: welcome
                case .account: account
                case .locations: locations
                case .scanner: scanner
                case .services: BetaSetupServices()
                case .review: review
                }
            }
            .id(flow.step)
            .navigationTitle(flow.step == .welcome ? "" : "Scanner Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if flow.path != nil {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { flow.back() } label: { Label("Back", systemImage: "chevron.backward") }
                            .accessibilityIdentifier("betaSetup.back")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(reviewing ? "Close" : "Skip Setup") { finish(reviewing ? nil : flow.path) }
                        .accessibilityIdentifier("betaSetup.skip")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let path = flow.path {
                    Button {
                        if flow.canAdvance { flow.advance() } else { finish(path) }
                    } label: {
                        Text(flow.canAdvance ? "Continue" : (reviewing ? "Done" : "Go to Scan"))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .accessibilityIdentifier(flow.canAdvance ? "betaSetup.next" : "betaSetup.finish")
                    .padding().background(.bar)
                }
            }
            .fullScreenCover(isPresented: $signingIn) {
                TCGTrackingConnectionView(continueTitle: "Return to Setup") { signingIn = false }
            }
        }
        .tint(.indigo)
    }

    private func finish(_ path: BetaSetupPath?) {
        guard !finished else { return }
        finished = true
        onFinish(path)
    }

    private var welcome: some View {
        Group {
            Section {
                choice(.standalone, title: "Use this iPhone", icon: "iphone", id: "betaSetup.standalone",
                       detail: "Scan, print labels and record sales without an account.")
                choice(.tcgTracking, title: "Connect TCGTracking", icon: "link", id: "betaSetup.connect",
                       detail: "Import website inventory and build pick lists.")
            }
            Section {
                LabeledContent {
                    Text(accountStatus)
                } label: {
                    Label("Local profile", systemImage: "person")
                }
            } header: {
                Text("On this iPhone")
            } footer: {
                Text("Connecting won’t upload local inventory. Create a separate profile for each seller in Settings → Inventory Profiles.")
            }
        }
    }

    private func choice(_ path: BetaSetupPath, title: String, icon: String, id: String, detail: String) -> some View {
        Button {
            flow.choose(path)
        } label: {
            HStack(spacing: 14) {
                let color: Color = path == .standalone ? .indigo : .teal
                Image(systemName: icon).font(.title3.weight(.medium)).frame(width: 44, height: 44)
                    .foregroundStyle(color).background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 13))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.headline).foregroundStyle(.primary)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 8).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private var account: some View {
        Section {
            LabeledContent("Local profile", value: accountStatus)
            Button { signingIn = true } label: {
                Label("Sign in to TCGTracking", systemImage: "person.crop.circle")
            }
            .accessibilityIdentifier("betaSetup.signIn")
        } footer: {
            Text("Sign in on the website, check your account and choose Use This Account when returning. You can also continue and sign in later. Standard prices need no sign-in.")
        }
    }

    private var locations: some View {
        Section {
            NavigationLink {
                WebsiteLocationSettingsView()
            } label: {
                BetaSetupLinkLabel("Choose Website Locations", subtitle: locationSummary, symbol: "shippingbox")
            }
            .accessibilityIdentifier("betaSetup.locations")
        } footer: {
            Text("Each selected location gets its own inventory. To import cards, open Show → Inventory → Inventory Settings → From TCGTracking and review the preview before confirming.")
        }
    }

    @ViewBuilder private var scanner: some View {
        Section {
            Picker("Default game", selection: $game) {
                ForEach(CatalogOptions.games(including: game), id: \.self) { Text($0).tag($0) }
            }
            .accessibilityIdentifier("betaSetup.game")
            NavigationLink { ScannerDatabaseSettingsView() } label: {
                BetaSetupLinkLabel("Scanner Database", subtitle: "Check saved games and available updates.", symbol: "arrow.down.circle")
            }
            .accessibilityIdentifier("betaSetup.downloads")
        }
        Section {
            VStack(alignment: .leading, spacing: 10) {
                Label("Scanning offline", systemImage: "arrow.down.circle.fill")
                    .font(.headline).foregroundStyle(.teal)
                Text("Download \(game) on Wi-Fi before the show. You can then recognize cards offline. Fresh prices still need internet access.")
                    .accessibilityIdentifier("betaSetup.offline")
            }.padding(.vertical, 6)
        }
    }

    @ViewBuilder private var review: some View {
        Section {
            LabeledContent("Local profile", value: accountStatus)
            LabeledContent("Default game", value: game)
            let registry = ShowWebsiteLocations.shared
            let saved = InventoryProfile.current.defaults.string(forKey: ScannerViewModel.scanInventoryLocationDefaultsKey)
            let start = ScannerViewModel.preferredLocation(saved, in: registry.availableLocations)
            LabeledContent("Starting location", value: registry.scannerTitle(for: start))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Starting location")
                .accessibilityValue(registry.scannerTitle(for: start))
                .accessibilityIdentifier("betaSetup.localInventories")
            if flow.path == .tcgTracking {
                LabeledContent("Website locations", value: locationSummary)
                NavigationLink { BetaAccessReviewView(accountStatus: accountStatus) } label: {
                    Label("Review Feature Access", systemImage: "checklist")
                }
                .accessibilityIdentifier("betaSetup.accessReview")
            }
        } footer: {
            if ShowWebsiteLocations.shared.hasConfiguredWebsiteLocations {
                Text("You can switch destinations while scanning. Your saved inventories and website settings stay in place.")
            } else {
                Text("Choose Toploaders, Binder or another destination while you scan.")
            }
        }
        Section("At the show") {
            BetaSetupLinkLabel("Buying a collection", subtitle: "Scan to a list, review the offer, then confirm which cards you own.", symbol: "list.bullet")
            BetaSetupLinkLabel("Adding your own stock", subtitle: "Choose a destination and scan directly into inventory.", symbol: "shippingbox")
        }
    }

    private var locationSummary: String {
        let count = ShowWebsiteLocations.shared.includedDestinations.count
        return count == 0 ? "None selected" : "\(count.formatted()) selected"
    }
}

@MainActor struct BetaAccessReviewView: View {
    let accountStatus: String
    @State private var signingIn = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Local profile", value: accountStatus)
            }
            Section("No account needed") {
                BetaSetupLinkLabel("Scan offline", subtitle: "Download each game first.", symbol: "iphone")
                BetaSetupLinkLabel("Lists, inventory and sales", subtitle: "Includes price tags and transactions.", symbol: "shippingbox")
                BetaSetupLinkLabel("Public market prices", subtitle: "Fresh prices need internet access.", symbol: "tag")
            }
            Section {
                Button("Sign in to TCGTracking", systemImage: "link") { signingIn = true }
                    .accessibilityIdentifier("featureAccess.signIn")
                NavigationLink { WebsiteLocationSettingsView() } label: {
                    Label("Choose Website Locations", systemImage: "shippingbox")
                }
            } header: { Text("Website inventory") } footer: {
                Text("Sign in for imports and pick lists. Create a separate profile before connecting a different account.")
            }
            BetaSetupServices()
        }
        .navigationTitle("Feature Access").navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(isPresented: $signingIn) {
            TCGTrackingConnectionView(continueTitle: "Return to Feature Access") { signingIn = false }
        }
    }
}

@MainActor private struct BetaSetupServices: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var direct = BetaSetupCredentialStatus.unchecked
    @State private var server = BetaSetupCredentialStatus.unchecked

    var body: some View {
        Group {
            Section {
                connection(.direct, status: direct, id: "betaSetup.research")
                connection(.server, status: server, id: "betaSetup.server")
            } header: { Text("Market activity & graded research") } footer: {
                Text("Direct uses your Beta shipper ID and key. My Server uses an HTTPS address and device token. Automatic PSA lookup needs a server with PSA access.")
            }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                let store = ResearchConnectionStore()
                direct = .read { try store.loadDirect() != nil }
                server = .read { try store.load() != nil }
            }

            Section {
                NavigationLink { NSPSettingsView() } label: {
                    BetaSetupLinkLabel("New Scan Plus", subtitle: nspStatus.label, symbol: "viewfinder")
                }
                .accessibilityIdentifier("betaSetup.nsp")
                .task(id: scenePhase) {
                    if scenePhase == .active { NSPAccount.shared.refreshKeyStatus() }
                }
            } footer: {
                Text("Cloud photo checks use a separate New Scan Plus key. You preview each photo before sending it. On-Device scanning uses the downloaded game database.")
            }

            Section {
                NavigationLink { LabelPrinterSettingsView() } label: {
                    BetaSetupLinkLabel("Label Printer", subtitle: printerStatus, symbol: "printer")
                }
                .accessibilityIdentifier("betaSetup.printer")
            } footer: {
                Text("Connect a NIIMBOT D110 or D110-M to print price tags.")
            }
        }
    }

    private func connection(_ method: ResearchAccessMethod, status: BetaSetupCredentialStatus, id: String) -> some View {
        NavigationLink { ResearchConnectionView(initialMethod: method) } label: {
            BetaSetupLinkLabel(method.label, subtitle: status == .notConfigured ? "Set up" : status.label,
                               symbol: method == .direct ? "link" : "server.rack")
        }.accessibilityIdentifier(id)
    }

    private var nspStatus: BetaSetupCredentialStatus {
        let account = NSPAccount.shared
        return .nsp(configured: account.isConfigured, hasUsage: account.usage != nil, keyUnavailable: account.keyIssue != nil)
    }

    private var printerStatus: String {
        let printer = NiimbotPrinter.shared
        return printer.isConnected ? "\(printer.modelName) connected" : "No printer connected"
    }

}

private struct BetaSetupLinkLabel: View {
    let title: String
    let subtitle: String
    let symbol: String

    init(_ title: String, subtitle: String, symbol: String) {
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
    }

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: symbol)
        }
    }
}
