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
                Section {
                    if flow.path != nil {
                        ProgressView(value: Double(flow.position + 1), total: Double(flow.steps.count))
                            .accessibilityLabel("Setup progress")
                            .accessibilityValue("Step \(flow.position + 1) of \(flow.steps.count)")
                    }
                    Text(flow.step.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                }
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
            .navigationTitle(flow.step == .welcome ? AppIdentity.displayName : "Scanner Setup")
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
    }

    private func finish(_ path: BetaSetupPath?) {
        guard !finished else { return }
        finished = true
        onFinish(path)
    }

    private var welcome: some View {
        Group {
            Section {
                choice(.standalone, title: "Use Standalone", icon: "iphone", id: "betaSetup.standalone",
                       detail: "Keep inventory on this iPhone. Scan cards, print labels and record sales without an account.")
                choice(.tcgTracking, title: "Connect TCGTracking", icon: "shippingbox", id: "betaSetup.connect",
                       detail: "Use your own account to import website inventory, choose locations and build pick lists.")
            } footer: {
                Text("You can connect later in Settings. Each iPhone keeps its own cards and transactions. Connecting does not upload your local inventory.")
            }
            Section {
                LabeledContent("Local profile", value: accountStatus)
            } footer: {
                Text("For a different seller on this iPhone, create a separate profile in Settings → Inventory Profiles before signing in.")
            }
        }
    }

    private func choice(_ path: BetaSetupPath, title: String, icon: String, id: String, detail: String) -> some View {
        Button {
            flow.choose(path)
        } label: {
            HStack(spacing: 14) {
                Image(systemName: icon).font(.title2).frame(width: 32)
                    .foregroundStyle(.indigo).accessibilityHidden(true)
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

    private var scanner: some View {
        Section {
            Picker("Default game", selection: $game) {
                ForEach(CatalogOptions.games(including: game), id: \.self) { Text($0).tag($0) }
            }
            .accessibilityIdentifier("betaSetup.game")
            NavigationLink { ScannerDatabaseSettingsView() } label: {
                BetaSetupLinkLabel("Scanner Database", subtitle: "Check saved games and available updates.", symbol: "arrow.down.circle")
            }
            .accessibilityIdentifier("betaSetup.downloads")
        } footer: {
            Text("Start a scan on Wi-Fi before the show and finish downloading your game. A saved game supports offline recognition. New market prices need internet access.")
        }
    }

    @ViewBuilder private var review: some View {
        Section {
            LabeledContent("Local profile", value: accountStatus)
            LabeledContent("Default game", value: game)
            if flow.path == .tcgTracking {
                LabeledContent("Website locations", value: locationSummary)
                NavigationLink { BetaAccessReviewView(accountStatus: accountStatus) } label: {
                    Label("Review Feature Access", systemImage: "checklist")
                }
                .accessibilityIdentifier("betaSetup.accessReview")
            } else if ShowWebsiteLocations.shared.hasConfiguredWebsiteLocations {
                Text("Your saved inventories and website settings will stay in place. Manage sign-in separately in Settings → Inventory Profiles.")
            } else {
                Label("Toploaders, Binder and Unassigned", systemImage: "shippingbox")
                    .accessibilityIdentifier("betaSetup.localInventories")
                Text("Scans start in Unassigned. Choose a destination while scanning or add local locations in Inventory Settings.")
            }
        }
        Section("At the show") {
            Label("Finish a scan list, then tap Add to Inventory to confirm the cards you own.", systemImage: "checklist")
            Label("For direct stock entry, open Show → Inventory → Inventory Settings → Scan Cards.", systemImage: "viewfinder")
            Label("Before recording a sale, open Show → Choose Show and check the dates.", systemImage: "calendar")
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
                Label("On-device recognition and local lists", systemImage: "iphone")
                Label("Inventory, price tags and transactions", systemImage: "shippingbox")
                Label("Public market prices", systemImage: "tag")
            } header: { Text("No account required") } footer: {
                Text("Download each game before using it offline. Fresh prices require internet access.")
            }
            Section {
                Button("Open TCGTracking Sign-In") { signingIn = true }
                NavigationLink { WebsiteLocationSettingsView() } label: {
                    Label("Choose Website Locations", systemImage: "shippingbox")
                }
            } header: { Text("Optional website inventory") } footer: {
                Text("Sign in for website imports and pick lists. Create a separate profile in Settings before connecting a different account.")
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
                LabeledContent("Direct TCGTracking", value: direct.label)
                    .task(id: scenePhase) {
                        guard scenePhase == .active else { return }
                        let store = ResearchConnectionStore()
                        direct = .read { try store.loadDirect() != nil }
                        server = .read { try store.load() != nil }
                    }
                LabeledContent("My Server", value: server.label)
                NavigationLink { ResearchConnectionView() } label: {
                    Label("Set Up or Test API Access", systemImage: "network")
                }
                .accessibilityIdentifier("betaSetup.research")
            } header: { Text("Market activity & graded research") } footer: {
                Text("Use your own Beta shipper ID and key for Direct. For My Server, the operator can issue each authorized tester a device token and HTTPS address. Automatic PSA lookup also requires the server’s authorized PSA adapter. Test access in API Connection.")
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
