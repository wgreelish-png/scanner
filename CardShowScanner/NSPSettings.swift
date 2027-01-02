import Foundation
import Observation
import Security
import SwiftUI

enum NSPMode: String, CaseIterable, Identifiable, Sendable {
    case onDevice, cloud, hybrid

    var id: Self { self }

    var title: String {
        switch self {
        case .onDevice: return "On-Device"
        case .cloud: return "Cloud"
        case .hybrid: return "Hybrid"
        }
    }

    var details: String {
        switch self {
        case .onDevice: return "Recognize cards using the scanner on your iPhone."
        case .cloud: return "Preview a photo in Photo Scan, then choose whether to send it to New Scan Plus."
        case .hybrid: return "Scan on your iPhone and optionally check a photographed card with New Scan Plus."
        }
    }
}

protocol NSPKeyStoring {
    func load() throws -> String?
    func save(_ key: String) throws
    func delete() throws
}

struct NSPDeviceKeyStore: NSPKeyStoring {
    private let suffix = InventoryProfile.current.serviceSuffix
    private var query: [String: Any] {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.cardshow.CardShowScanner"
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: bundleID + ".newscanplus-scan-api" + suffix,
                kSecAttrAccount as String: "NSPScanAPI",
                kSecAttrSynchronizable as String: false]
    }

    func load() throws -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let key = String(data: data, encoding: .utf8) else { throw NSPAccountFailure.keychain }
        return key
    }

    func save(_ key: String) throws {
        let attributes: [String: Any] = [kSecValueData as String: Data(key.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw NSPAccountFailure.keychain }
        let item = query.merging(attributes) { _, value in value }
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw NSPAccountFailure.keychain }
    }

    func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw NSPAccountFailure.keychain }
    }
}

protocol NSPAccountClient: Sendable {
    func me(key: String) async throws -> NSPUsage
    func scan(key: String, jpeg: Data, game: String, maxCards: Int) async throws -> NSPScanReply
}

extension NSPClient: NSPAccountClient {}

enum NSPAccountFailure: LocalizedError, Equatable {
    case keychain, invalidKey, missingKey, cloudDisabled, requestInProgress

    var errorDescription: String? {
        switch self {
        case .keychain: return "The saved NSP key is unavailable. Unlock this iPhone and try again."
        case .invalidKey: return "Paste a valid scan API key from your New Scan Plus account."
        case .missingKey: return "Save a New Scan Plus API key first."
        case .cloudDisabled: return "Choose Cloud or Hybrid in New Scan Plus settings first."
        case .requestInProgress: return "A New Scan Plus request is already in progress. Try again when it finishes."
        }
    }
}

@MainActor @Observable final class NSPAccount {
    static var shared: NSPAccount { InventoryProfiles.shared.resources.nsp }
    static func forCurrentProfile() -> NSPAccount {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--scanner-photo-layout-fixture") {
            // Even on-device walkthroughs must not inherit a prior account,
            // its selected mode or a client capable of uploading a photo.
            let replay = ProcessInfo.processInfo.environment["POKEDEN_SINGLE_PHOTO_REPLAY"].map { Data($0.utf8) }
            let account = NSPAccount(defaults: nil, keyStore: NSPFixtureKeyStore(),
                                     client: NSPFixtureClient(singlePhotoReplay: replay))
            account.mode = arguments.contains("--uitest-nsp-cloud") ? .cloud
                : arguments.contains("--uitest-nsp-hybrid") ? .hybrid : .onDevice
            return account
        }
        #endif
        return NSPAccount(defaults: InventoryProfile.current.defaults)
    }

    func retire() {
        cancelRequest()
        usage = nil
        isConfigured = false
    }
    static let modeDefaultsKey = "nspRecognitionMode"

    private(set) var isConfigured = false
    private(set) var usage: NSPUsage?
    private(set) var keyIssue: NSPAccountFailure?
    private var selectedMode: NSPMode
    private let defaults: UserDefaults?
    private let keyStore: any NSPKeyStoring
    private let client: any NSPAccountClient

    private struct Request {
        let id: UUID
        let cancel: () -> Void
    }
    @ObservationIgnored private var request: Request?

    var mode: NSPMode {
        get { isConfigured ? selectedMode : .onDevice }
        set {
            guard newValue == .onDevice || isConfigured, newValue != selectedMode else { return }
            cancelRequest()
            selectedMode = newValue
            defaults?.set(newValue.rawValue, forKey: Self.modeDefaultsKey)
        }
    }

    init(defaults: UserDefaults? = .standard, keyStore: any NSPKeyStoring = NSPDeviceKeyStore(),
         client: any NSPAccountClient = NSPClient()) {
        self.defaults = defaults
        self.keyStore = keyStore
        self.client = client
        let savedMode = defaults?.string(forKey: Self.modeDefaultsKey)
        selectedMode = savedMode.flatMap(NSPMode.init(rawValue:)) ?? .onDevice
        refreshKeyStatus()
    }

    func refreshKeyStatus() {
        _ = try? readKey()
    }

    static func validPastedKey(_ text: String) -> Bool {
        NSPClient.validKey(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func saveKey(_ text: String) throws {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard NSPClient.validKey(key) else { throw NSPAccountFailure.invalidKey }
        try keyStore.save(key)
        cancelRequest()
        isConfigured = true
        keyIssue = nil
        usage = nil
    }

    func forgetKey() throws {
        try keyStore.delete()
        cancelRequest()
        mode = .onDevice
        isConfigured = false
        keyIssue = nil
        usage = nil
    }

    func testConnection() async throws {
        let client = client
        try await perform({ key in try await client.me(key: key) }) { usage in
            self.usage = usage
        }
    }

    /// Invoke only after the user explicitly approves uploading this photo.
    func scan(jpeg: Data, pack: NSPPack, maxCards: Int) async throws -> [NSPDetection] {
        guard mode != .onDevice else { throw NSPAccountFailure.cloudDisabled }
        let client = client
        return try await perform({ key in
            try await client.scan(key: key, jpeg: jpeg, game: pack.key, maxCards: maxCards)
        }) { reply in
            let latest = reply.usage
            self.usage = NSPUsage(minuteLimit: latest.minuteLimit, minuteRemaining: latest.minuteRemaining,
                                  dailyLimit: latest.dailyLimit, dailyRemaining: latest.dailyRemaining,
                                  maxCards: latest.maxCards ?? self.usage?.maxCards)
            return try NSPRecognition.decode(reply.data, pack: pack, maxCards: maxCards)
        }
    }

    private func readKey() throws -> String {
        let value: String?
        do { value = try keyStore.load() }
        catch {
            invalidateKey(.keychain)
            throw NSPAccountFailure.keychain
        }
        guard let value else {
            invalidateKey(nil)
            mode = .onDevice
            throw NSPAccountFailure.missingKey
        }
        guard NSPClient.validKey(value) else {
            invalidateKey(.invalidKey)
            mode = .onDevice
            throw NSPAccountFailure.invalidKey
        }
        isConfigured = true
        keyIssue = nil
        return value
    }

    private func invalidateKey(_ issue: NSPAccountFailure?) {
        cancelRequest()
        isConfigured = false
        keyIssue = issue
        usage = nil
    }

    private func cancelRequest() {
        let retired = request
        request = nil
        retired?.cancel()
    }

    private func perform<Reply: Sendable, Value>(_ work: @escaping @Sendable (String) async throws -> Reply,
                                                 accept: (Reply) throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        guard request == nil else { throw NSPAccountFailure.requestInProgress }
        let key = try readKey()
        let id = UUID()
        let task = Task {
            try Task.checkCancellation()
            return try await work(key)
        }
        request = Request(id: id, cancel: { task.cancel() })
        defer { if request?.id == id { request = nil } }
        do {
            let reply = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            try Task.checkCancellation()
            guard request?.id == id else { throw CancellationError() }
            return try accept(reply)
        } catch {
            guard request?.id == id, !Task.isCancelled else { throw CancellationError() }
            throw error
        }
    }
}

#if DEBUG
private final class NSPFixtureKeyStore: NSPKeyStoring {
    private var key: String? = "synthetic-nsp-key"

    func load() throws -> String? { key }
    func save(_ key: String) throws { self.key = key }
    func delete() throws { key = nil }
}

struct NSPFixtureClient: NSPAccountClient {
    let singlePhotoReplay: Data?

    func me(key: String) async throws -> NSPUsage {
        NSPUsage(minuteLimit: 10, minuteRemaining: 10, dailyLimit: 40, dailyRemaining: 40, maxCards: 9)
    }

    func scan(key: String, jpeg: Data, game: String, maxCards: Int) async throws -> NSPScanReply {
        try Task.checkCancellation()
        guard game == "tcgp:3" else { throw NSPClientError.invalidGame }
        let noMatch = ProcessInfo.processInfo.arguments.contains("--uitest-nsp-no-match")
        let usage = NSPUsage(minuteLimit: 10, minuteRemaining: 9, dailyLimit: 40, dailyRemaining: 39, maxCards: 9)
        if !noMatch, maxCards == 1, let singlePhotoReplay {
            let data = try await Self.singleReply(singlePhotoReplay, jpeg: jpeg)
            return NSPScanReply(data: data, usage: usage)
        }
        let body = noMatch ? #"{"ok":true,"game":"tcgp:3","cards":[]}"# : """
        {"ok":true,"game":"tcgp:3","cards":[{
            "product_id":88003,"name":"Hosted fixture card","set":"Photo test set",
            "printing":{"label":"Normal"},"confidence":95,"accepted":true
        }]}
        """
        return NSPScanReply(data: Data(body.utf8), usage: usage)
    }

    @MainActor private static func singleReply(_ data: Data, jpeg: Data) throws -> Data {
        let photo = try ScannerPhotoLayoutFixture.SinglePhoto(data)
        guard photo.jpeg == jpeg else { throw NSPClientError.invalidImage }
        let scan = try photo.match(game: "Pokémon")
        guard let card = scan.candidates.first, card.identity.productID.hasPrefix("p:"),
              let productID = Int(card.identity.productID.dropFirst(2)) else { throw NSPClientError.invalidResponse }
        let row: [String: Any] = ["product_id": productID, "name": card.name, "set": card.set,
                                  "printing": ["label": card.identity.printing], "confidence": card.confidence,
                                  "accepted": scan.accepted]
        return try JSONSerialization.data(withJSONObject: ["ok": true, "game": "tcgp:3", "cards": [row]])
    }
}
#endif

@MainActor struct NSPSettingsView: View {
    @State private var account: NSPAccount
    @State private var keyDraft = ""
    @State private var connectionNotice: String?
    @State private var errorMessage: String?
    @State private var connectionTest: Task<Void, Never>?
    @State private var connectionTestID: UUID?
    @State private var confirmingForget = false

    init(account: NSPAccount? = nil) { _account = State(initialValue: account ?? .shared) }

    var body: some View {
        Form {
            Section {
                Picker("Recognition mode", selection: Binding(get: { account.mode }, set: { account.mode = $0 })) {
                    ForEach(NSPMode.allCases) { mode in Text(mode.title).tag(mode) }
                }.disabled(!account.isConfigured).accessibilityIdentifier("nsp.mode")
                Text(account.mode.details).foregroundStyle(.secondary)
                if account.isConfigured && account.mode != .onDevice {
                    NavigationLink("Look Up Cards From a Photo") { NSPPhotoLookupView() }
                        .accessibilityIdentifier("nsp.photoLookup")
                }
            } footer: {
                Text("Live Scan and price-tag checks stay on your iPhone. Each cloud upload requires your confirmation.")
            }

            Section("NSP API key") {
                LabeledContent("Key", value: account.isConfigured ? "Saved on this iPhone" : "Setup required")
                SecureField(account.isConfigured ? "Paste replacement API key" : "Paste your NSP API key", text: $keyDraft)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("nsp.key")
                PasteButton(payloadType: String.self) { values in
                    if let key = values.first { keyDraft = key }
                }.accessibilityIdentifier("nsp.pasteKey")
                Button("Save Key") { save() }
                    .disabled(!NSPAccount.validPastedKey(keyDraft)).accessibilityIdentifier("nsp.saveKey")
                Link("Manage NSP API Keys", destination: URL(string: "https://newscanplus.com/account")!)
                if let issue = account.keyIssue { Text(issue.localizedDescription).foregroundStyle(.secondary) }
                if account.isConfigured {
                    Button("Forget Key", role: .destructive) { confirmingForget = true }
                        .accessibilityIdentifier("nsp.forgetKey")
                }
            }
            Section {
                Button { testConnection() } label: {
                    if connectionTest != nil { ProgressView("Testing Connection…") }
                    else { Label("Test Connection", systemImage: "network") }
                }.disabled(!account.isConfigured || connectionTest != nil)
                    .accessibilityIdentifier("nsp.testConnection")
                if let connectionNotice { Text(connectionNotice).foregroundStyle(.secondary) }
                if let usage = account.usage {
                    if usage == NSPUsage() {
                        Text("NSP did not return quota headers for this request.").foregroundStyle(.secondary)
                    }
                    quotaRow("Per minute", remaining: usage.minuteRemaining, limit: usage.minuteLimit)
                    quotaRow("Per UTC day", remaining: usage.dailyRemaining, limit: usage.dailyLimit)
                    if let maxCards = usage.maxCards {
                        LabeledContent("Cards per photo", value: maxCards.formatted())
                    }
                }
            } header: { Text("Connection & quota") } footer: {
                Text("Test Connection checks your key and shows any limits New Scan Plus reports. It uses no daily scan quota.")
            }
            Section("Photo privacy") {
                Text("New Scan Plus says it stores matched photos to measure accuracy and improve recognition. Retention periods and handling of unmatched photos are unspecified.")
                Text("Send card-only photos. The separate NSP key is stored in this iPhone’s device-only Keychain and sent only to New Scan Plus to authorize requests.")
            }
        }
        .navigationTitle("New Scan Plus").navigationBarTitleDisplayMode(.inline)
        .onAppear { account.refreshKeyStatus() }
        .onDisappear { cancelConnectionTest(); keyDraft = "" }
        .confirmationDialog("Forget your NSP key?", isPresented: $confirmingForget, titleVisibility: .visible) {
            Button("Forget Key", role: .destructive) { forget() }
        } message: {
            Text("This iPhone will return to On-Device recognition.")
        }
        .failureAlert($errorMessage)
    }

    @ViewBuilder private func quotaRow(_ title: String, remaining: Int?, limit: Int?) -> some View {
        if let remaining, let limit {
            LabeledContent(title, value: "\(remaining.formatted()) of \(limit.formatted()) available")
        } else if let remaining {
            LabeledContent(title, value: "\(remaining.formatted()) available")
        } else if let limit {
            LabeledContent(title, value: "\(limit.formatted()) request limit")
        }
    }

    private func save() {
        do {
            try account.saveKey(keyDraft)
            cancelConnectionTest()
            keyDraft = ""
            connectionNotice = "Key saved. Test the connection to verify it."
        } catch { show(error) }
    }

    private func forget() {
        do {
            try account.forgetKey()
            cancelConnectionTest()
            keyDraft = ""
            connectionNotice = nil
        } catch { show(error) }
    }

    private func testConnection() {
        guard connectionTest == nil else { return }
        connectionNotice = nil
        let id = UUID()
        connectionTestID = id
        connectionTest = Task {
            defer {
                if connectionTestID == id { connectionTest = nil; connectionTestID = nil }
            }
            do {
                try await account.testConnection()
                guard !Task.isCancelled, connectionTestID == id else { return }
                connectionNotice = "Connection verified."
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, connectionTestID == id else { return }
                show(error)
            }
        }
    }

    private func cancelConnectionTest() {
        connectionTest?.cancel()
        connectionTest = nil
        connectionTestID = nil
    }

    private func show(_ error: Error) {
        errorMessage = (error as? NSPClientError)?.errorDescription
            ?? (error as? NSPAccountFailure)?.errorDescription
            ?? "New Scan Plus could not complete this request. Try again."
    }
}
