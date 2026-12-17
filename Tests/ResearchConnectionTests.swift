import XCTest
import Security
@testable import CardShowScanner

@MainActor final class ResearchConnectionTests: XCTestCase {
    private let token = String(repeating: "fixture-device-token-", count: 3)

    func testConnectionAcceptsOnlyHTTPSOriginsAndBoundedTokens() async throws {
        let configuration = try ResearchServerConfiguration.validated(address: " https://research.example.com/ ", token: token)
        XCTAssertEqual(configuration.baseURL.absoluteString, "https://research.example.com")
        for address in ["http://research.example.com", "https://user:password@research.example.com", "https://research.example.com/api", "https://research.example.com?key=test", "https://research.example.com#token", "file:///tmp/research", "", "research.example.com"] {
            XCTAssertThrowsError(try ResearchServerConfiguration.validated(address: address, token: token))
        }
        for invalidToken in ["", String(repeating: "x", count: 31), String(repeating: "x", count: 513), token + "\r\nheader", token + " space", token + "é"] {
            XCTAssertThrowsError(try ResearchServerConfiguration.validated(address: "https://research.example.com", token: invalidToken))
        }
        XCTAssertNoThrow(try ResearchServerConfiguration.validated(address: "https://research.example.com", token: String(repeating: "x", count: 512)))
    }

    func testConnectionDescriptionsNeverExposeAddressOrToken() async throws {
        let configuration = try ResearchServerConfiguration.validated(address: "https://private.example.com", token: token)
        for rendered in [String(describing: configuration), String(reflecting: configuration), configuration.debugDescription] {
            XCTAssertFalse(rendered.contains(token)); XCTAssertFalse(rendered.contains("private.example.com"))
        }
    }

    func testKeychainStoresOriginAndItsTokenTogetherAndCanForgetIt() async throws {
        let store = ResearchConnectionStore(service: "ResearchConnectionTests." + UUID().uuidString)
        defer { try? store.delete() }
        XCTAssertNil(try store.load())
        let original = try ResearchServerConfiguration.validated(address: "https://first.example.com", token: token)
        try store.save(original); XCTAssertEqual(try store.load(), original)
        let replacement = try ResearchServerConfiguration.validated(address: "https://second.example.com", token: token + "replacement")
        try store.save(replacement); XCTAssertEqual(try store.load(), replacement)
        try store.delete(); XCTAssertNil(try store.load())
        XCTAssertNoThrow(try store.delete())
    }

    func testMalformedKeychainRecordFailsWithoutExposingItsContents() async throws {
        let service = "ResearchConnectionTests." + UUID().uuidString
        let store = ResearchConnectionStore(service: service)
        defer { try? store.delete() }
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: "ResearchServer",
            kSecAttrSynchronizable as String: false, kSecValueData as String: Data("broken-secret-record".utf8)]
        XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
        XCTAssertThrowsError(try store.load()) { error in
            XCTAssertFalse(error.localizedDescription.contains("broken-secret-record"))
        }
    }

    func testDirectCredentialsAreStoredAndForgottenIndependentlyOfServer() async throws {
        let store = ResearchConnectionStore(service: "ResearchConnectionTests." + UUID().uuidString)
        defer { try? store.delete(); try? store.deleteDirect() }
        let server = try ResearchServerConfiguration.validated(address: "https://first.example.com", token: token)
        let direct = try DirectResearchCredentials.validated(shipperID: "123", apiKey: "fixture-key-one")
        try store.save(server); try store.saveDirect(direct)
        XCTAssertEqual(try store.load(), server); XCTAssertEqual(try store.loadDirect(), direct)
        let replacement = try DirectResearchCredentials.validated(shipperID: "456", apiKey: "fixture-key-two")
        try store.saveDirect(replacement); XCTAssertEqual(try store.loadDirect(), replacement)
        try store.deleteDirect(); XCTAssertNil(try store.loadDirect())
        XCTAssertEqual(try store.load(), server)
        XCTAssertNoThrow(try store.deleteDirect())
    }

    func testAccessMethodDefaultsToDirectAndRetainsAnExistingServer() async throws {
        let suite = "ResearchConnectionTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = ResearchConnectionStore(service: suite)
        defer { defaults.removePersistentDomain(forName: suite); try? store.delete() }
        XCTAssertEqual(try ResearchAccessMethod.selected(defaults: defaults, store: store), .direct)
        try store.save(.validated(address: "https://first.example.com", token: token))
        XCTAssertEqual(try ResearchAccessMethod.selected(defaults: defaults, store: store), .server)
        defaults.set(ResearchAccessMethod.direct.rawValue, forKey: ResearchAccessMethod.defaultsKey)
        XCTAssertEqual(try ResearchAccessMethod.selected(defaults: defaults, store: store), .direct)
        XCTAssertNotNil(try store.load())
    }

    func testMalformedDirectKeychainRecordDoesNotReplaceServerSettings() async throws {
        let service = "ResearchConnectionTests." + UUID().uuidString
        let store = ResearchConnectionStore(service: service)
        defer { try? store.delete(); try? store.deleteDirect() }
        let server = try ResearchServerConfiguration.validated(address: "https://first.example.com", token: token)
        try store.save(server)
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: "ResearchDirect",
            kSecAttrSynchronizable as String: false, kSecValueData as String: Data("broken-direct-secret".utf8)]
        XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
        XCTAssertThrowsError(try store.loadDirect()) { XCTAssertFalse($0.localizedDescription.contains("broken-direct-secret")) }
        XCTAssertEqual(try store.load(), server)
    }

    func testMyServerResearchUsesExactExpandedCategoryAndKeepsTheFullGradeIdentity() async throws {
        let origin = try XCTUnwrap(URL(string: "https://research.example.com"))
        let body = Data(#"""
        {"meta":{"category_id":68,"group_id":602},"product":{"product_id":85,"name":"Fixture card","variants":{
          "EN:Normal":{"language":"EN","finish":"Normal","grades":[{"grader":"PSA","grade":"9 (OC)","guide_value":13}]}
        }}}
        """#.utf8)
        let loader = ResearchConnectionLoader(body: body)
        let client = ResearchClient(baseURL: origin, token: token, resolver: ConnectionSetResolver(group: 602), loader: loader)
        let result = try await client.research(for: card(game: "One Piece"), forceRefresh: true)
        XCTAssertEqual(result.meta.categoryID, 68)
        XCTAssertEqual(result.product.variants["EN:Normal"]?.grades.first?.grade, "9 (OC)")
        let requests = await loader.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(request.url?.absoluteString, "https://research.example.com/api/v1/research/68/602/85")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + token)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-cache")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Api-Key"))

        do { _ = try await client.research(for: card(game: "Gundam"), forceRefresh: true); XCTFail("Unverified categories must not use the adapter") }
        catch { XCTAssertEqual(error as? ResearchFailure, .unsupportedCard) }
        let totalRequests = await loader.requests.count
        XCTAssertEqual(totalRequests, 1)
    }

    func testCatalogLookupFailuresStayOutOfResearchTransport() async throws {
        let origin = try XCTUnwrap(URL(string: "https://research.example.com"))
        let loader = ResearchConnectionLoader(body: Data())
        let selected = card(game: "Pokémon Japan")
        let offline = ResearchClient(baseURL: origin, token: token, resolver: ConnectionSetResolver(urlError: .notConnectedToInternet), loader: loader)
        do { _ = try await offline.research(for: selected, forceRefresh: false); XCTFail("Catalog network errors should remain explicit") }
        catch { XCTAssertEqual(error as? ResearchFailure, .networkUnavailable) }
        let cancelled = ResearchClient(baseURL: origin, token: token, resolver: ConnectionSetResolver(urlError: .cancelled), loader: loader)
        do { _ = try await cancelled.research(for: selected, forceRefresh: false); XCTFail("Cancelled catalog lookup should end research") }
        catch { XCTAssertTrue(error is CancellationError) }
        let missing = ResearchClient(baseURL: origin, token: token, resolver: ConnectionSetResolver(), loader: loader)
        do { _ = try await missing.research(for: selected, forceRefresh: false); XCTFail("Missing exact catalog mapping should end research") }
        catch { XCTAssertEqual(error as? ResearchFailure, .catalogUnavailable) }
        let requests = await loader.requests
        XCTAssertTrue(requests.isEmpty)
    }

    private func card(game: String) -> CardCandidate {
        CardCandidate(identity: .init(game: game, productID: "p:85", printing: "Normal", language: "English"),
                      name: "Fixture card", set: "Fixture set", number: "85", marketPrice: nil,
                      confidence: 100, printings: ["Normal"])
    }
}

private struct ConnectionSetResolver: OpenAPISetResolving {
    var group: Int? = nil
    var urlError: URLError.Code? = nil

    func setID(for card: CardCandidate) async throws -> Int? {
        if let urlError { throw URLError(urlError) }
        return group
    }
}

private actor ResearchConnectionLoader: ResearchHTTPDataLoading {
    let body: Data
    private(set) var requests: [URLRequest] = []

    init(body: Data) { self.body = body }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            throw ResearchFailure.invalidResponse
        }
        return (body, response)
    }
}
