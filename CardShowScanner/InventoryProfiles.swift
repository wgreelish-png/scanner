import Foundation
import CryptoKit
import Observation
import SwiftData
import SwiftUI
import WebKit

/// Local identities are generated here. A display name, email, location ID or
/// unverified web form never selects a directory or grants website access.
struct InventoryProfile: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    static let original = Self(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, name: "My inventory")

    func root(in support: URL) -> URL {
        guard id != Self.original.id else { return support }
        return support.appendingPathComponent("Profiles", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }
    var directory: URL {
        root(in: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
    }
    var database: URL { directory.appendingPathComponent("default.store") }
    var defaults: UserDefaults {
        if id == Self.original.id { return .standard }
        return UserDefaults(suiteName: "CardShowScanner.profile." + id.uuidString)!
    }
    var serviceSuffix: String { id == Self.original.id ? "" : ".profile." + id.uuidString }

    // Some credential stores are created by non-UI pricing tasks. Capture the
    // scope when creating a store so late work cannot save into a new profile.
    private final class Active: @unchecked Sendable {
        let lock = NSLock()
        var profile = InventoryProfile.original
    }
    private static let active = Active()
    static var current: Self { active.lock.withLock { active.profile } }
    fileprivate func select() { Self.active.lock.withLock { Self.active.profile = self } }
}

enum InventoryProfileError: LocalizedError {
    case invalidName, invalidStore, busy, changed
    var errorDescription: String? {
        switch self {
        case .invalidName: "Use a different profile name with 1 to 40 characters."
        case .invalidStore: "The saved profile list is unavailable. No inventory has been removed."
        case .busy: "Wait for printing and inventory saves to finish before switching profiles."
        case .changed: "The active profile changed. Reopen this screen."
        }
    }
}

struct ProfileDirectory: Codable, Equatable {
    var profiles = [InventoryProfile.original]
    var selected = InventoryProfile.original.id

    func profile(id: UUID) throws -> InventoryProfile {
        guard let item = profiles.first(where: { $0.id == id }) else { throw InventoryProfileError.invalidStore }
        return item
    }

    private func validName(_ name: String, excluding: UUID? = nil) throws -> String {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...40).contains(value.count), !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !profiles.contains(where: { $0.id != excluding && $0.name.localizedCaseInsensitiveCompare(value) == .orderedSame })
        else { throw InventoryProfileError.invalidName }
        return value
    }

    mutating func create(name: String) throws {
        let item = InventoryProfile(id: UUID(), name: try validName(name))
        profiles.append(item)
        selected = item.id
    }

    mutating func renameCurrent(_ name: String) throws {
        guard let index = profiles.firstIndex(where: { $0.id == selected }) else { throw InventoryProfileError.invalidStore }
        let next = try validName(name, excluding: selected)
        profiles[index].name = next
    }

    static func read(_ url: URL) throws -> Self {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return Self() }
        let result = try JSONDecoder().decode(Self.self, from: data)
        let ids = Set(result.profiles.map(\.id))
        guard ids.count == result.profiles.count, ids.contains(result.selected), ids.contains(InventoryProfile.original.id)
        else { throw InventoryProfileError.invalidStore }
        return result
    }

    func save(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// Opening the website can change its cookies. Pause imports until the user
/// confirms the profile. Some authenticated pages expose a positive SHIPPER_ID.
/// If one is available, never accept a different ID into an established profile.
@MainActor final class WebsiteProfileAccess {
    private let defaults: UserDefaults
    private let profile: InventoryProfile
    private let pausedKey = "website.reviewPending.v1"
    private let ownerKey = "website.ownerDigest.v1"
    private let loginKey = "website.confirmedLoginDigest.v1"
    private(set) var revision = UUID()
    var paused: Bool { defaults.bool(forKey: pausedKey) }

    init(profile: InventoryProfile) {
        self.profile = profile
        self.defaults = profile.defaults
    }

    func pause() {
        revision = UUID()
        defaults.set(true, forKey: pausedKey)
    }

    // A typed login is only a consistency check, never proof of a session.
    // Keep the login itself out of defaults even if Remember Sign-In is off.
    private func loginDigest(_ username: String) -> Data {
        let name = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return Data(SHA256.hash(data: Data((profile.id.uuidString + "/username/" + name).utf8)))
    }

    func acceptsLogin(_ username: String) -> Bool {
        guard let previous = defaults.data(forKey: loginKey) else { return true }
        return previous == loginDigest(username)
    }

    private func digest(_ owner: UInt32) -> Data {
        Data(SHA256.hash(data: Data((profile.id.uuidString + "/" + String(owner)).utf8)))
    }

    @discardableResult func confirm(owner: UInt32?, login: String? = nil) -> Bool {
        if let login, !acceptsLogin(login) { pause(); return false }
        if let existing = defaults.data(forKey: ownerKey) {
            guard let owner, owner > 0, digest(owner) == existing else { pause(); return false }
        } else if let owner {
            guard owner > 0 else { pause(); return false }
            defaults.set(digest(owner), forKey: ownerKey)
        }
        revision = UUID()
        if let login { defaults.set(loginDigest(login), forKey: loginKey) }
        defaults.removeObject(forKey: pausedKey)
        return true
    }
}

/// All shared account state is retired together. The original profile opens
/// Build 141's files and Keychain records in place, without copying or deleting.
@MainActor final class ProfileResources {
    let profile: InventoryProfile
    let generation = UUID()
    init(profile: InventoryProfile) { self.profile = profile }
    lazy var access = WebsiteProfileAccess(profile: profile)
    lazy var locations = ShowWebsiteLocations.forProfile(profile)
    lazy var shows = ShowBudgetStore(url: profile.directory.appendingPathComponent("show-budgets.json"))
    lazy var picks = ShowPickListStore(directory: profile.directory.appendingPathComponent("CardShowScanner/PickLists", isDirectory: true))
    lazy var counts = LeftoverStockStore(directory: profile.directory.appendingPathComponent("LeftoverStock", isDirectory: true))
    lazy var failureReports = FailureReports.forProfile(profile)
    lazy var feedback = FeedbackOutbox(directory: profile.directory.appendingPathComponent("Feedback", isDirectory: true))
    lazy var labels = LabelPrintQueue.forCurrentProfile()
    lazy var priceTags: PriceTagDesignStore = {
#if DEBUG
        // Match each Show UI fixture's queue across relaunches without
        // changing the real seller's template library or other tests.
        let arguments = ProcessInfo.processInfo.arguments
        let prefix = "--show-transactions-fixture-id="
        if arguments.contains("--show-transactions-ui-fixture"),
           let rawID = arguments.first(where: { $0.hasPrefix(prefix) }),
           let token = UUID(uuidString: String(rawID.dropFirst(prefix.count))) {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShowTransactionsFixture-" + token.uuidString, isDirectory: true)
            let fixture = PriceTagDesignStore(url: directory.appendingPathComponent("price-tag-designs.plist"))
            if arguments.contains("--uitest-illustrated-label"), !fixture.hasChosenSellerName {
                try? fixture.setSellerName("WILL")
            }
            return fixture
        }
#endif
        return PriceTagDesignStore(url: profile.directory.appendingPathComponent("price-tag-designs.plist"))
    }()
    lazy var approvals = TagApprovalStore()
    lazy var nsp = NSPAccount.forCurrentProfile()
    lazy var sync = BetaIPAllowlistSync.forCurrentProfile()
    lazy var website: WKWebsiteDataStore = {
        if profile.id == InventoryProfile.original.id { return .default() }
        return WKWebsiteDataStore(forIdentifier: profile.id)
    }()
    private var pricingBrowser: PublicMarketBrowser?

    var publicMarket: PublicMarketBrowser {
        if let pricingBrowser { return pricingBrowser }
        let browser = PublicMarketBrowser(website: website)
        pricingBrowser = browser
        return browser
    }

    func invalidatePricingPage() {
        pricingBrowser?.connectionDidChange()
    }
}

@MainActor @Observable final class InventoryProfiles {
    static let shared = InventoryProfiles()
    private(set) var directory = ProfileDirectory()
    private(set) var resources = ProfileResources(profile: .original)
    private(set) var container: ModelContainer?
    private(set) var startupError: String?
    private(set) var showingSetup = false
    private let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("inventory-profiles.json")
    static let setupKey = "scanner.setup.completed.v1"

    var activeName: String { directory.profiles.first(where: { $0.id == directory.selected })?.name ?? "" }

    func open() {
        guard container == nil else { return }
        var openingProfile: InventoryProfile?
        do {
#if DEBUG
            // Exercise the real completion marker across launches without changing
            // the device's selected profile or depending on another test's stock.
            if ProcessInfo.processInfo.arguments.contains("--uitest-beta-setup"),
               let value = ProcessInfo.processInfo.environment["SCANNER_SETUP_TEST_PROFILE"],
               let id = UUID(uuidString: value), id != InventoryProfile.original.id {
                let profile = InventoryProfile(id: id, name: "Test seller")
                let index = ProfileDirectory(profiles: [.original, profile], selected: id)
                let store = try AppPersistence.open(url: profile.database)
                install(index, profile, store)
                return
            }
#endif
            let index = try ProfileDirectory.read(url)
            let profile = try index.profile(id: index.selected)
            openingProfile = profile
            let store = try AppPersistence.open(url: profile.database)
            install(index, profile, store)
            DiagnosticLog.shared.record("storage.opened")
        } catch {
            startupError = error.localizedDescription
            if let openingProfile {
                DiagnosticLog.shared.attach(FailureReports.forProfile(openingProfile))
            }
            DiagnosticLog.shared.failure("storage.open_failed", error)
        }
    }

    private func install(_ index: ProfileDirectory, _ profile: InventoryProfile, _ store: ModelContainer) {
        resources.invalidatePricingPage()
        profile.select()
        directory = index
        resources = ProfileResources(profile: profile)
        DiagnosticLog.shared.attach(resources.failureReports)
        container = store
        showingSetup = !profile.defaults.bool(forKey: Self.setupKey)
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--uitest-beta-setup") {
            if profile.id == InventoryProfile.original.id { showingSetup = true }
        }
        else if args.contains("-autoDatabaseUpdates") || args.contains("-tcgTrackingConnectionIntroduced")
                    || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            showingSetup = false
        }
        #endif
        let mirrors = (try? CardShowInventoryService.importedLists(context: store.mainContext)) ?? []
        resources.locations.restoreBindings(store: resources.shows, mirrors: mirrors)
    }

    func finishSetup(for generation: UUID, path: BetaSetupPath?) {
        guard generation == resources.generation else { return }
        if let path { resources.locations.completeSetup(path) }
        resources.profile.defaults.set(true, forKey: Self.setupKey)
        showingSetup = false
    }

    func rename(_ name: String) throws {
        var next = directory
        try next.renameCurrent(name)
        try next.save(url)
        directory = next
    }

    func add(_ name: String) throws {
        var next = directory
        try next.create(name: name)
        try change(to: next)
    }

    func activate(_ id: UUID) throws {
        guard id != directory.selected else { return }
        var next = directory
        next.selected = id
        try change(to: next)
    }

    private func change(to next: ProfileDirectory) throws {
        guard !resources.labels.isPrinting, !resources.shows.isSaving else { throw InventoryProfileError.busy }
        if let context = container?.mainContext, context.hasChanges { try context.save() }
        let profile = try next.profile(id: next.selected)
        // Open the destination before committing the selection. Failure keeps
        // the existing navigation and model context usable.
        let store = try AppPersistence.open(url: profile.database)
        try next.save(url)
        BetaAllowlistForegroundObserver.shared.setForeground(false)
        resources.nsp.retire()
        install(next, profile, store)
    }
}

@MainActor struct InventoryProfilesView: View {
    private let profiles = InventoryProfiles.shared
    @State private var newName = ""
    @State private var rename = ""
    @State private var switching: InventoryProfile?
    @State private var error: String?
    @State private var editingName = false
    @State private var confirmDisconnect = false
    @State private var clearing = false

    var body: some View {
        Form {
            Section {
                ForEach(profiles.directory.profiles) { profile in
                    if profiles.directory.selected == profile.id {
                        HStack {
                            Label(profile.name, systemImage: "checkmark.circle.fill").foregroundStyle(.indigo)
                            Spacer()
                            Button("Rename") { rename = profile.name; editingName = true }
                        }
                    } else {
                        Button(profile.name) { switching = profile }
                    }
                }
            } header: { Text("On this iPhone") } footer: {
                Text("Use one profile per TCGTracking account. Each has its own website session, lists, inventory, transactions, API keys and print queue. Switching closes the current screens. Saved data stays in its profile.")
            }
            Section {
                Button("Sign Out of Website on This iPhone", role: .destructive) { confirmDisconnect = true }
                    .accessibilityIdentifier("profiles.disconnect")
                if clearing { ProgressView("Disconnecting…") }
            } footer: {
                Text("Removes this profile’s saved website login and local TCGTracking session. Lists and inventory stay here. API keys have separate Forget controls in Settings.")
            }
            Section {
                TextField("Profile name", text: $newName).autocorrectionDisabled()
                    .accessibilityIdentifier("profiles.name")
                Button("Create and Switch", systemImage: "person.crop.circle.badge.plus") {
                    do { try profiles.add(newName) } catch { self.error = error.localizedDescription }
                }
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("profiles.create")
            } header: { Text("Add an account") } footer: {
                Text("Choose a local name, then use standalone inventory or connect a TCGTracking account. Anyone who can use this unlocked phone can open these profiles. Scanner downloads, device preferences and local diagnostic exports are shared. Automatic failure reporting is separate for each profile.")
            }
        }
        .disabled(clearing)
        .navigationBarBackButtonHidden(clearing)
        .navigationTitle("Inventory Profiles")
        .confirmationDialog("Sign out of TCGTracking for " + profiles.activeName + "?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Sign Out on This iPhone", role: .destructive) {
                clearing = true
                Task { @MainActor in
                    defer { clearing = false }
                    let resources = profiles.resources
                    resources.access.pause()
                    BetaIPAllowlistSync.shared.connectionChanged()
                    do { try TCGTrackingCredentialStore().delete() }
                    catch { self.error = "The saved login could not be removed. Unlock this iPhone and try again." }
                    let types = WKWebsiteDataStore.allWebsiteDataTypes()
                    let records = await resources.website.dataRecords(ofTypes: types).filter {
                        $0.displayName == "tcgtracking.com" || $0.displayName.hasSuffix(".tcgtracking.com")
                    }
                    await resources.website.removeData(ofTypes: types, for: records)
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .alert("Rename profile", isPresented: $editingName) {
            TextField("Profile name", text: $rename)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                do { try profiles.rename(rename) } catch { self.error = error.localizedDescription }
            }
        }
        .confirmationDialog("Switch inventory profile?", isPresented: Binding(
            get: { switching != nil }, set: { if !$0 { switching = nil } }), titleVisibility: .visible, presenting: switching
        ) { profile in
            Button("Switch to " + profile.name) {
                do { try profiles.activate(profile.id) } catch { self.error = error.localizedDescription }
            }
        } message: { _ in Text("Open the saved account and inventory for this profile. Unsaved edits on other tabs will close.") }
        .failureAlert($error)
    }
}
