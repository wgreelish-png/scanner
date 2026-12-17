import XCTest
@testable import CardShowScanner

final class NSPClientTests: XCTestCase {
    private let key = "unit-test-only-key=a"
    private let jpeg = Data([0xff, 0xd8, 0x01, 0xfe, 0x03, 0xff, 0xd9])

    private actor Stub {
        private(set) var requests: [URLRequest] = []
        let body: Data, status: Int, headers: [String: String]
        let responseURL: URL?

        init(body: Data = Data(#"{"provider_extra":true}"#.utf8), status: Int = 200,
             headers: [String: String] = [:], responseURL: URL? = nil) {
            self.body = body; self.status = status; self.headers = headers; self.responseURL = responseURL
        }

        func respond(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
            requests.append(request)
            let url = try XCTUnwrap(responseURL ?? request.url)
            return (body, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)))
        }

        nonisolated var client: NSPClient { NSPClient(load: { try await self.respond($0) }) }
    }

    private func expect(_ expected: NSPClientError, _ operation: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("Expected NSP failure", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? NSPClientError, expected, file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains(key), file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains("private-response"), file: file, line: line)
        }
    }

    func testMeUsesOnlyNSPKeyAndReadsDocumentedHeaders() async throws {
        let stub = Stub(body: Data(#"{"undocumented":1,"max_cards":14}"#.utf8), headers: [
            "X-RateLimit-Limit": "30", "X-RateLimit-Remaining": "0", "X-DailyLimit-Limit": "900",
            "X-DailyLimit-Remaining": "675", "X-RateLimit-Reset": "unpublished-units", "X-Max-Cards": "14"
        ])
        let usage = try await stub.client.me(key: key)
        XCTAssertEqual(usage, NSPUsage(minuteLimit: 30, minuteRemaining: 0, dailyLimit: 900, dailyRemaining: 675))
        let requests = await stub.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(request.url?.absoluteString, "https://newscanplus.com/api/v1/me")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Api-Key"), key)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        for field in ["Authorization", "Origin", "Cookie", "Referer"] {
            XCTAssertNil(request.value(forHTTPHeaderField: field))
        }
        let sparse = Stub(headers: ["X-DailyLimit-Remaining":"-1", "X-RateLimit-Limit":"100/month"])
        let sparseUsage = try await sparse.client.me(key: key)
        XCTAssertEqual(sparseUsage, NSPUsage())
    }

    func testScanSendsOneBinaryJPEGWithSelectedFullGameKeyAndDocumentedFields() async throws {
        let response = Data(#"{"ok":true,"cards":[]}"#.utf8)
        let stub = Stub(body: response, headers: ["X-DailyLimit-Remaining":"0"])
        for (game, maxCards) in [("tcgp:3",1), ("tcgt:42166",9), ("tcgp:94",20)] {
            let reply = try await stub.client.scan(key: key, jpeg: jpeg, game: game, maxCards: maxCards)
            XCTAssertEqual(reply.data, response)
            XCTAssertEqual(reply.usage, NSPUsage(dailyRemaining: 0))
            let requests = await stub.requests
            let request = try XCTUnwrap(requests.last)
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.absoluteString, "https://newscanplus.com/api/v1/scans")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Api-Key"), key)
            let type = try XCTUnwrap(request.value(forHTTPHeaderField: "Content-Type"))
            let prefix = "multipart/form-data; boundary="
            XCTAssertTrue(type.hasPrefix(prefix))
            let boundary = String(type.dropFirst(prefix.count))
            XCTAssertFalse(boundary.isEmpty)
            let body = try XCTUnwrap(request.httpBody)
            for (field, value) in [("game",game), ("source","phone"), ("k","5"), ("max_cards",String(maxCards))] {
                let part = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field)\"\r\n\r\n\(value)\r\n"
                XCTAssertNotNil(body.range(of: Data(part.utf8)), field)
            }
            var imagePart = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"image\"; filename=\"card.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n".utf8)
            imagePart.append(jpeg)
            imagePart.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
            XCTAssertTrue(body.suffix(imagePart.count).elementsEqual(imagePart))
            XCTAssertNil(body.range(of: Data(key.utf8)))
            XCTAssertNil(body.range(of: Data("image_base64".utf8)))
        }
        let requests = await stub.requests
        XCTAssertEqual(requests.count, 3)
    }

    func testInputFailuresStayOnDevice() async {
        let stub = Stub()
        for token in ["", "embedded space", "abc\r\nInjected: x", "abc\t", "abc\u{7f}", "é", String(repeating: "x", count: 4097)] {
            XCTAssertFalse(NSPClient.validKey(token))
            await expect(.invalidKey) { _ = try await stub.client.me(key: token) }
        }
        XCTAssertTrue(NSPClient.validKey(key))
        for game in ["auto", "3", "tcpg:3", "tcgp:3,tcgp:1", "tcgp:9999999"] {
            await expect(.invalidGame) { _ = try await stub.client.scan(key: key, jpeg: jpeg, game: game, maxCards: 1) }
        }
        for count in [0, 21] {
            await expect(.invalidCardCount) { _ = try await stub.client.scan(key: key, jpeg: jpeg, game: "tcgp:1", maxCards: count) }
        }
        await expect(.invalidImage) { _ = try await stub.client.scan(key: key, jpeg: Data(), game: "tcgp:1", maxCards: 1) }
        var full = Data([0xff,0xd8]); full.append(Data(repeating: 0, count: 14_999_996)); full.append(contentsOf: [0xff,0xd9])
        await expect(.imageTooLarge) { _ = try await stub.client.scan(key: key, jpeg: full, game: "tcgp:1", maxCards: 1) }
        let sent = await stub.requests
        XCTAssertTrue(sent.isEmpty)
    }

    func testLimitAndServiceFailuresAreSanitizedAndNeverResubmitPhoto() async {
        let cases: [(Int, String, [String: String], NSPClientError)] = [
            (400, "bad_game", [:], .invalidGame), (400, "missing_image", [:], .invalidImage),
            (401, "missing_or_invalid_api_key", [:], .unauthorized), (403, "key_disabled", [:], .forbidden),
            (403, "beta_inactive", [:], .inactiveBeta), (403, "ip_not_allowed", [:], .restrictedNetwork),
            (403, "origin_not_allowed", [:], .restrictedOrigin),
            (403, "game_not_allowed", [:], .restrictedGame), (403, "max_cards_exceeded", [:], .restrictedCardCount),
            (413, "image_too_large", [:], .imageTooLarge), (422, "image_decode_failed", [:], .invalidImage),
            (429, "daily_limit_exceeded", ["Retry-After":"62"], .rateLimited(retryAfter: 62)),
            (429, "rate_limit_exceeded", ["Retry-After":"Sun, 06 Nov 1994 08:49:37 GMT"], .rateLimited(retryAfter: 0)),
            (429, "rate_limit_exceeded", ["Retry-After":key], .rateLimited(retryAfter: nil)),
            (502, "upstream_unreachable", [:], .httpStatus(502)),
            (307, "", ["Location":"https://example.invalid/collect"], .httpStatus(307))
        ]
        for (status, code, headers, expected) in cases {
            let stub = Stub(body: Data("{\"ok\":false,\"error\":\"\(code)\",\"message\":\"private-response \(key)\"}".utf8),
                            status: status, headers: headers)
            await expect(expected) { _ = try await stub.client.scan(key: key, jpeg: jpeg, game: "tcgp:1", maxCards: 1) }
            let requests = await stub.requests
            XCTAssertEqual(requests.count, 1)
        }
    }

    func testInvalidResponsesTransportFailuresAndCancellation() async {
        for body in ["", "[]", "{}", "<html>private-response</html>", #"{"ok":false,"message":"private-response"}"#, #"{"error":"private-response"}"#] {
            let stub = Stub(body: Data(body.utf8))
            await expect(.invalidResponse) { _ = try await stub.client.me(key: key) }
        }
        let wrongURL = Stub(responseURL: URL(string: "https://example.invalid/api/v1/me"))
        await expect(.invalidResponse) { _ = try await wrongURL.client.me(key: key) }
        let large = Stub(body: Data(repeating: 32, count: 2 * 1024 * 1024 + 1))
        await expect(.responseTooLarge) { _ = try await large.client.me(key: key) }
        let failing = NSPClient(load: { _ in throw NSError(domain: "private-response", code: 500) })
        await expect(.connectionFailed) { _ = try await failing.me(key: key) }
        do {
            _ = try await NSPClient(load: { _ in throw URLError(.cancelled) }).me(key: key)
            XCTFail("Expected cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
    }
}
