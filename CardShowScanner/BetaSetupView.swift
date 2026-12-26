import SwiftUI

enum BetaSetupStep: Int, CaseIterable, Hashable {
    case account, locations, scanner, services, review

    var next: Self? { Self(rawValue: rawValue + 1) }
    var previous: Self? { Self(rawValue: rawValue - 1) }

    var title: String {
        switch self {
        case .account: return "Your account"
        case .locations: return "Show locations"
        case .scanner: return "Set up your scanner"
        case .services: return "Optional services"
        case .review: return "Ready to scan"
        }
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
    let onFinish: () -> Void
    var finishTitle = "Go to Scan"

    @State private var step = BetaSetupStep.account
    @State private var signingIn = false
    @State private var finished = false
    @AppStorage("defaultGame") private var game = "Pokémon"

    init(accountStatus: String, onFinish: @escaping () -> Void, finishTitle: String = "Go to Scan") {
        self.accountStatus = accountStatus
        self.onFinish = onFinish
        self.finishTitle = finishTitle
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ProgressView(value: Double(step.rawValue + 1), total: Double(BetaSetupStep.allCases.count))
                        .accessibilityLabel("Setup progress")
                        .accessibilityValue("Step \(step.rawValue + 1) of \(BetaSetupStep.allCases.count)")
                    Text(step.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                }
                switch step {
                case .account: account
                case .locations: locations
                case .scanner: scanner
                case .services: BetaSetupServices()
                case .review: review
                }
            }
            .id(step)
            .navigationTitle("Scanner Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let previous = step.previous {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { step = previous } label: { Label("Back", systemImage: "chevron.backward") }
                            .accessibilityIdentifier("betaSetup.back")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Skip Setup", action: finish).accessibilityIdentifier("betaSetup.skip")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Button {
                    if let next = step.next { step = next } else { finish() }
                } label: {
                    Text(step.next == nil ? finishTitle : "Continue").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .accessibilityIdentifier(step.next == nil ? "betaSetup.finish" : "betaSetup.next")
                .padding().background(.bar)
            }
            .fullScreenCover(isPresented: $signingIn) {
                TCGTrackingConnectionView(continueTitle: "Return to Setup") { signingIn = false }
            }
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        onFinish()
    }

    private var account: some View {
        Section {
            LabeledContent("Local profile", value: accountStatus)
            Button { signingIn = true } label: {
                Label("Sign in to TCGTracking", systemImage: "person.crop.circle")
            }
            .accessibilityIdentifier("betaSetup.signIn")
        } footer: {
            Text("Sign in to use your website inventory. You can continue with on-device scanning and local lists now. Before connecting a different account, create a separate profile in Settings.")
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
            Text("Choose where you keep the cards you take to shows. You can do this after signing in or return to it later in Settings.")
        }
    }

    private var scanner: some View {
        Section {
            Picker("Default game", selection: $game) {
                ForEach(CatalogOptions.games(including: game), id: \.self) { Text($0).tag($0) }
            }
            .accessibilityIdentifier("betaSetup.game")
            NavigationLink { ScannerDatabaseSettingsView() } label: {
                BetaSetupLinkLabel("Scanner Database", subtitle: "Preview download size or refresh a saved database.", symbol: "arrow.down.circle")
            }
            .accessibilityIdentifier("betaSetup.downloads")
        } footer: {
            Text("If this game needs a database, the scanner offers to download it. A saved database lets you recognize cards offline. New market prices need an internet connection.")
        }
    }

    private var review: some View {
        Section {
            LabeledContent("Local profile", value: accountStatus)
            LabeledContent("Default game", value: game)
            LabeledContent("Website locations", value: locationSummary)
            NavigationLink { BetaAccessReviewView(accountStatus: accountStatus) } label: {
                Label("Review Feature Access", systemImage: "checklist")
            }
            .accessibilityIdentifier("betaSetup.accessReview")
        } footer: {
            Text("In Scan, start a list and choose a card to recognize. You can revisit setup in Settings.")
        }
    }

    private var locationSummary: String {
        let count = ShowWebsiteLocations.shared.includedDestinations.count
        return count == 0 ? "None selected" : "\(count.formatted()) selected"
    }
}

/// Can also be opened directly from Settings without entering or completing the guide.
@MainActor struct BetaAccessReviewView: View {
    let accountStatus: String
    @State private var signingIn = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Local profile", value: accountStatus)
                Button("Open TCGTracking Sign-In") { signingIn = true }
            } header: { Text("Website account") } footer: {
                Text("Sign in for website inventory. Create a separate profile in Settings before connecting a different account.")
            }
            Section("Standard features") {
                Label("On-device recognition and local lists", systemImage: "iphone")
                Label("Public market prices", systemImage: "tag")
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
