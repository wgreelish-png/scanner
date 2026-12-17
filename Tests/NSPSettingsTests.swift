import XCTest
@testable import CardShowScanner

@MainActor final class NSPSettingsTests: XCTestCase {
    func testSavedKeyRequiresOptInAndForgettingRestoresOnDeviceAcrossLaunches() async throws {
        let suite = "NSPSettingsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keyStore = KeyStore()
        let client = Client()
        let pack = try XCTUnwrap(NSPCatalog.pack(key: "tcgp:3"))
        let account = NSPAccount(defaults: defaults, keyStore: keyStore, client: client)

        XCTAssertEqual(account.mode, .onDevice)
        XCTAssertFalse(account.isConfigured)
        account.mode = .hybrid
        XCTAssertEqual(account.mode, .onDevice)
        XCTAssertThrowsError(try account.saveKey("fixture\nkey"))
        try account.saveKey("  synthetic-nsp-key\n")
        XCTAssertTrue(account.isConfigured)
        XCTAssertEqual(keyStore.value, "synthetic-nsp-key")
        XCTAssertEqual(account.mode, .onDevice)
        do {
            _ = try await account.scan(jpeg: Data(), pack: pack, maxCards: 1)
            XCTFail("Saving a key must not activate photo uploads")
        } catch { XCTAssertEqual(error as? NSPAccountFailure, .cloudDisabled) }

        try await account.testConnection()
        let calls = await client.calls
        XCTAssertEqual(calls, [.me("synthetic-nsp-key")])
        XCTAssertEqual(account.usage?.maxCards, 9)
        account.mode = .hybrid
        let reopened = NSPAccount(defaults: defaults, keyStore: keyStore, client: client)
        XCTAssertTrue(reopened.isConfigured)
        XCTAssertEqual(reopened.mode, .hybrid)
        XCTAssertNil(reopened.usage)
        try reopened.forgetKey()
        XCTAssertFalse(reopened.isConfigured)
        XCTAssertNil(keyStore.value)
        XCTAssertEqual(reopened.mode, .onDevice)
        XCTAssertEqual(NSPAccount(defaults: defaults, keyStore: keyStore, client: client).mode, .onDevice)
    }

    func testEmptyScanUpdatesQuotaAndRetainsTheReportedCardLimit() async throws {
        let suite = "NSPSettingsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = Client()
        let keyStore = KeyStore("synthetic-nsp-key")
        let account = NSPAccount(defaults: defaults, keyStore: keyStore, client: client)
        let pack = try XCTUnwrap(NSPCatalog.pack(key: "tcgp:3"))
        try await account.testConnection()
        account.mode = .cloud

        let jpeg = Data([0xff, 0xd8, 0xff, 0xd9])
        let detections = try await account.scan(jpeg: jpeg, pack: pack, maxCards: 1)
        XCTAssertTrue(detections.isEmpty)
        XCTAssertEqual(account.usage?.dailyRemaining, 41)
        XCTAssertEqual(account.usage?.maxCards, 9)
        let calls = await client.calls
        XCTAssertEqual(calls, [.me("synthetic-nsp-key"), .scan("synthetic-nsp-key", jpeg, "tcgp:3", 1)])
    }

    func testReplacingKeyRetiresLateScanWithoutOverwritingNewQuota() async throws {
        let suite = "NSPSettingsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = Client(holdsScan: true)
        let keyStore = KeyStore("synthetic-first-key")
        let account = NSPAccount(defaults: defaults, keyStore: keyStore, client: client)
        let pack = try XCTUnwrap(NSPCatalog.pack(key: "tcgp:3"))
        account.mode = .cloud
        let old = Task { try await account.scan(jpeg: Data(), pack: pack, maxCards: 1) }
        do {
            for _ in 0..<100 {
                if await client.scanStarted { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let scanStarted = await client.scanStarted
            XCTAssertTrue(scanStarted)
            try account.saveKey("synthetic-second-key")
            try await account.testConnection()
        } catch {
            await client.releaseScan()
            throw error
        }
        await client.releaseScan()
        do {
            _ = try await old.value
            XCTFail("A retired credential must not publish a result")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(account.usage?.dailyRemaining, 42)
        try account.forgetKey()
        XCTAssertEqual(account.mode, .onDevice)
        XCTAssertNil(account.usage)
    }
}

private final class KeyStore: NSPKeyStoring {
    var value: String?

    init(_ value: String? = nil) { self.value = value }

    func load() throws -> String? { value }
    func save(_ key: String) throws { value = key }
    func delete() throws { value = nil }
}

private actor Client: NSPAccountClient {
    enum Call: Equatable, Sendable {
        case me(String)
        case scan(String, Data, String, Int)
    }

    private(set) var calls: [Call] = []
    private var holdsScan: Bool
    private var held: CheckedContinuation<Void, Never>?

    var scanStarted: Bool { held != nil }

    init(holdsScan: Bool = false) { self.holdsScan = holdsScan }

    func me(key: String) async throws -> NSPUsage {
        calls.append(.me(key))
        return NSPUsage(dailyRemaining: 42, maxCards: 9)
    }

    func scan(key: String, jpeg: Data, game: String, maxCards: Int) async throws -> NSPScanReply {
        calls.append(.scan(key, jpeg, game, maxCards))
        if holdsScan { await withCheckedContinuation { held = $0 } }
        return NSPScanReply(data: Data(#"{"ok":true,"game":"tcgp:3","cards":[]}"#.utf8), usage: NSPUsage(dailyRemaining: 41))
    }

    func releaseScan() {
        holdsScan = false
        held?.resume()
        held = nil
    }
}
