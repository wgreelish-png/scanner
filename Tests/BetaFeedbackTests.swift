import XCTest
@testable import CardShowScanner

final class BetaFeedbackTests: XCTestCase {
    func testSummaryUsesOnlyEnteredNotesAndVersionInformationByDefault() throws {
        var draft = BetaFeedbackDraft()
        draft.area = .inventory
        draft.observed = "  A row disappears  "
        let report = try draft.report(version: "1.0", build: "142", os: "18.4") {
            XCTFail("Preparing feedback without consent must not export diagnostics")
            return "unused"
        }
        XCTAssertNil(report.diagnostics)
        XCTAssertEqual(report.text, report.summary)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, "PokeDen Collectibles")
        XCTAssertTrue(report.summary.hasPrefix("PokeDen Collectibles beta feedback\n"))
        XCTAssertTrue(report.summary.contains("Version 1.0 (142) · iOS 18.4"))
        XCTAssertTrue(report.summary.contains("Area: Show inventory"))
        XCTAssertTrue(report.summary.hasSuffix("What happened\nA row disappears"))
        XCTAssertFalse(report.summary.contains("What I expected"))
    }

    func testExplicitConsentAddsThePreviewedLogToTheSharedFileOnly() throws {
        var draft = BetaFeedbackDraft()
        draft.observed = "Cache does not open"
        draft.steps = "Open Scanner Database"
        draft.includeDiagnostics = true
        var exports = 0
        let log = #"{"event":"diagnostics.environment"}"# + "\n"
        let report = try draft.report(version: "1.0", build: "142", os: "17.0") {
            exports += 1
            return log
        }
        XCTAssertEqual(exports, 1)
        XCTAssertEqual(report.diagnostics, log)
        XCTAssertFalse(report.summary.contains(log))
        XCTAssertEqual(report.text, report.summary + "\n\nDiagnostic log\n" + log)
        XCTAssertThrowsError(try draft.report(version: "1", build: "1", os: "17") {
            throw CocoaError(.fileReadNoPermission)
        })
    }

    func testCommonPastedSecretsAreRemovedFromEveryNotesField() throws {
        var draft = BetaFeedbackDraft()
        draft.observed = "Tapped Connect\nX-Api-Key: sensitive-one\nThen saw a spinner"
        draft.expected = "Contact person@example.test at https://private.example.test/path?key=short"
        draft.steps = "Authorization: Bearer sensitive-two\npassword=private word\nabcdefghijklmnopqrstuvwxyz0123456789"
        let report = try draft.report(version: "1", build: "1", os: "17") { "" }
        for fragment in ["sensitive-one", "sensitive-two", "person@", "private.example", "private word", "abcdefghijklmnopqrstuvwxyz0123456789"] {
            XCTAssertFalse(report.text.contains(fragment))
        }
        XCTAssertTrue(report.summary.contains("Tapped Connect\n[redacted]\nThen saw a spinner"))
        XCTAssertTrue(report.summary.contains("Steps to reproduce"))
    }

    func testEmptyDescriptionDoesNotCreateDiagnostics() {
        var draft = BetaFeedbackDraft()
        draft.observed = "  \n "
        draft.includeDiagnostics = true
        XCTAssertFalse(draft.canPreview)
        XCTAssertThrowsError(try draft.report(version: "1", build: "1", os: "17") {
            XCTFail("An invalid draft must not export diagnostics")
            return ""
        })
    }

    func testFeedbackHostIsOnlyAHostnameAndAlwaysUsesHTTPS() {
        XCTAssertEqual(FeedbackService.endpoint(forHost: "feedback.example.test")?.absoluteString,
                       "https://feedback.example.test/v1/feedback")
        XCTAssertNil(FeedbackService.endpoint(forHost: nil))
        for host in ["", "localhost", "http://example.test", "example.test:8080", "user@example.test",
                     "example.test/path", "example.test?x", "example.test#fragment", "a..test",
                     "-bad.test", "bad-.test", "127.0.0.1", String(repeating: "a", count: 64) + ".test"] {
            XCTAssertNil(FeedbackService.endpoint(forHost: host), host)
        }
    }

    func testFeedbackUsesOnlyKnownServiceReasonsAndLocalMessages() throws {
        let cases: [(Int, String, FeedbackTransportError)] = [
            (503, "github_auth", .githubAuth), (503, "github_access", .githubAccess),
            (503, "github_repository", .githubRepository), (503, "configuration", .configuration),
            (503, "github_rate_limit", .githubRateLimit), (503, "github_issue", .githubIssue),
            (503, "github_screenshot", .githubScreenshot), (503, "github_unavailable", .githubUnavailable),
            (503, "receipt_pending", .receiptPending), (503, "service_unavailable", .unavailable),
            (503, "unknown-sensitive-code", .unavailable), (429, "github_auth", .rateLimited),
            (403, "github_issue", .accessDenied), (400, "", .rejected), (409, "", .conflict),
            (404, "", .wrongEndpoint), (413, "", .tooLarge), (200, "", .invalidReceipt)
        ]
        for (status, code, expected) in cases {
            let data = try JSONEncoder().encode(["error": "sensitive text", "code": code])
            XCTAssertThrowsError(try FeedbackService.parse(status: status, data: data)) { error in
                let failure = error as? FeedbackTransportError
                XCTAssertEqual(failure, expected)
                XCTAssertFalse(failure?.message.contains("sensitive") == true)
                XCTAssertEqual(failure?.shouldRetry, status == 429 || status == 503)
            }
        }
        let oldResponse = Data(#"{"error":"Feedback unavailable"}"#.utf8)
        XCTAssertThrowsError(try FeedbackService.parse(status: 503, data: oldResponse)) { error in
            XCTAssertEqual(error as? FeedbackTransportError, .unavailable)
        }
        XCTAssertEqual(FeedbackTransportError.classify(URLError(.notConnectedToInternet)), .offline)
        XCTAssertEqual(FeedbackTransportError.classify(URLError(.timedOut)), .timedOut)
        XCTAssertEqual(FeedbackTransportError.classify(URLError(.cannotFindHost)), .cannotConnect)
        XCTAssertEqual(FeedbackTransportError.classify(URLError(.secureConnectionFailed)), .secureConnection)
    }

    @MainActor func testLegacyQueuedReportKeepsIDAndKeyWhileDeliveryReasonsChange() async throws {
        let delivery = FeedbackDeliveryStub()
        defer { delivery.cleanUp() }
        let outbox = delivery.outbox()
        let report = BetaFeedbackReport(summary: "Test note", diagnostics: nil)
        let submission = FeedbackSubmission(kind: .bug, screen: "Scanner", report: report, screenshot: nil)
        try outbox.add(submission, send: false)
        delivery.response = .failure(.githubAuth)
        try await outbox.submitSaved(submission.id)
        let failed = try XCTUnwrap(delivery.outbox().records.first)
        XCTAssertEqual(failed.lastFailure, .githubAuth)
        XCTAssertTrue(failed.deliveryNote(endpoint: outbox.service.endpoint)?.contains("GitHub") == true)
        XCTAssertTrue(failed.deliveryNote(endpoint: nil)?.contains("no feedback service") == true)
        let changed = delivery.outbox(host: "other.example.test")
        XCTAssertTrue(failed.deliveryNote(endpoint: changed.service.endpoint)?.contains("different") == true)

        // A Build 154 record does not carry a failure field.
        let file = delivery.directory.appendingPathComponent(submission.id.uuidString + ".json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json.removeValue(forKey: "lastFailure")
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        let restored = delivery.outbox()
        XCTAssertTrue(restored.hasPendingDelivery)
        XCTAssertNil(restored.records.first?.lastFailure)
        delivery.response = .success(.init(number: 31, state: .open))
        await restored.retryQueued()
        let saved = try XCTUnwrap(restored.records.first)
        XCTAssertEqual(saved.key, failed.key)
        XCTAssertEqual(saved.id, failed.id)
        XCTAssertEqual(saved.receipt?.number, 31)
        XCTAssertNil(saved.deliveryNote(endpoint: restored.service.endpoint))
        XCTAssertEqual(delivery.requests.first?.httpBody, delivery.requests.last?.httpBody)
    }

    @MainActor func testSavedReportRequiresAnExplicitSendEvenAfterConfigurationAndRelaunch() async throws {
        let delivery = FeedbackDeliveryStub()
        defer { delivery.cleanUp() }
        var draft = BetaFeedbackDraft()
        draft.observed = "Wrong match\nAPI key: synthetic-value"
        let report = try draft.report(version: "1", build: "154", os: "18") { "unused" }
        let submission = FeedbackSubmission(kind: .bug, screen: "Match review", report: report, screenshot: nil)
        let offline = delivery.outbox(host: nil)
        XCTAssertThrowsError(try offline.add(submission, send: true))
        XCTAssertTrue(offline.records.isEmpty)
        try offline.add(submission, send: false)
        XCTAssertThrowsError(try offline.add(submission, send: false))

        let configured = delivery.outbox()
        let saved = try XCTUnwrap(configured.records.first)
        XCTAssertEqual(saved.status, "Saved on this iPhone")
        XCTAssertNil(saved.destination)
        XCTAssertFalse(configured.hasPendingDelivery)
        await configured.retryQueued()
        await configured.update(saved.id)
        XCTAssertTrue(delivery.requests.isEmpty)

        try await configured.submitSaved(saved.id)
        XCTAssertEqual(delivery.requests.count, 1)
        let request = try XCTUnwrap(delivery.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url, configured.service.endpoint)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + saved.key.uuidString)
        let body = try XCTUnwrap(request.httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
        XCTAssertEqual(Set(payload.keys), ["id", "kind", "screen", "summary"])
        XCTAssertEqual(payload["id"], submission.id.uuidString)
        XCTAssertEqual(payload["summary"], report.summary)
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("synthetic-value"))
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains(saved.key.uuidString))
        XCTAssertEqual(delivery.outbox().records.first?.status, "Submitted #27")
        try configured.remove(saved.id)
        XCTAssertTrue(delivery.outbox().records.isEmpty)
        XCTAssertEqual(delivery.requests.count, 1, "Local removal must not change a remote issue")
    }

    @MainActor func testRetryKeepsTheOriginalDestinationBodyAndKeyAndRefreshOnlyRequestsStatus() async throws {
        let delivery = FeedbackDeliveryStub()
        defer { delivery.cleanUp() }
        let report = BetaFeedbackReport(summary: "Wrong finish", diagnostics: "synthetic log")
        let submission = FeedbackSubmission(kind: .bug, screen: "Scanner", report: report, screenshot: Data([1, 2, 3]))
        let outbox = delivery.outbox()
        try outbox.add(submission, send: false)
        delivery.response = .failure(.unavailable)
        try await outbox.submitSaved(submission.id)
        XCTAssertEqual(outbox.records.first?.status, "Queued")
        XCTAssertTrue(outbox.hasPendingDelivery)
        let original = try XCTUnwrap(delivery.requests.first)
        let encoded = try JSONDecoder().decode(FeedbackSubmission.self, from: XCTUnwrap(original.httpBody))
        XCTAssertEqual(encoded.screenshot, submission.screenshot)
        XCTAssertEqual(encoded.diagnostics, report.diagnostics)

        let changed = delivery.outbox(host: "different.example.test")
        XCTAssertFalse(changed.hasPendingDelivery)
        await changed.retryQueued()
        await changed.update(submission.id)
        XCTAssertEqual(delivery.requests.count, 1)
        let restored = delivery.outbox()
        delivery.response = .success(.init(number: 27, state: .open))
        await restored.retryQueued()
        await restored.retryQueued()
        XCTAssertEqual(delivery.requests.count, 2)
        let retry = try XCTUnwrap(delivery.requests.last)
        XCTAssertEqual(retry.httpBody, original.httpBody)
        XCTAssertEqual(retry.value(forHTTPHeaderField: "Authorization"), original.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(restored.records.first?.status, "Submitted #27")
        XCTAssertFalse(restored.hasPendingDelivery)

        delivery.response = .success(.init(number: 28, state: .closed))
        await restored.update(submission.id)
        XCTAssertNotNil(restored.warning)
        XCTAssertEqual(restored.records.first?.status, "Submitted #27")
        delivery.response = .success(.init(number: 27, state: .closed))
        await restored.update(submission.id)
        let refresh = try XCTUnwrap(delivery.requests.last)
        XCTAssertEqual(refresh.httpMethod, "GET")
        XCTAssertEqual(refresh.url, original.url?.appendingPathComponent(submission.id.uuidString))
        XCTAssertNil(refresh.httpBody)
        XCTAssertEqual(refresh.value(forHTTPHeaderField: "Authorization"), original.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(delivery.outbox().records.first?.status, "Closed #27")
    }

    @MainActor func testRejectedReportStopsAutomaticRetriesAndCanBeManuallyRetried() async throws {
        let delivery = FeedbackDeliveryStub()
        defer { delivery.cleanUp() }
        let report = BetaFeedbackReport(summary: "Missing cards", diagnostics: nil)
        let submission = FeedbackSubmission(kind: .idea, screen: "Lists", report: report, screenshot: nil)
        let outbox = delivery.outbox()
        try outbox.add(submission, send: false)
        delivery.response = .failure(.rejected)
        try await outbox.submitSaved(submission.id)
        let restored = delivery.outbox()
        XCTAssertTrue(try XCTUnwrap(restored.records.first).needsAttention)
        XCTAssertFalse(restored.hasPendingDelivery)
        await restored.retryQueued()
        XCTAssertEqual(delivery.requests.count, 1)
        delivery.response = .success(.init(number: 27, state: .open))
        await restored.update(submission.id)
        XCTAssertEqual(delivery.requests.count, 2)
        let delivered = try XCTUnwrap(restored.records.first)
        XCTAssertFalse(delivered.needsAttention)
        XCTAssertEqual(delivered.receipt?.number, 27)
    }

    private func automaticFailure(log: String = "12 web.startup_failed", image: Data? = nil) -> FeedbackSubmission {
        let report = BetaFeedbackReport(summary: "Automatic failure", diagnostics: log)
        return FeedbackSubmission(kind: .bug, screen: "Scanner", report: report, screenshot: image)
    }

    @MainActor func testFailureQueueRequiresActiveConsentAndOnlyAcceptsBoundedLogsWithoutPhotos() async throws {
        let stub = FeedbackDeliveryStub()
        defer { stub.cleanUp() }
        let queue = FailureDelivery(directory: stub.directory, service: stub.service())
        XCTAssertThrowsError(try queue.enqueue(automaticFailure()))
        queue.setActive(true)
        XCTAssertThrowsError(try queue.enqueue(automaticFailure(image: Data([1]))))
        XCTAssertThrowsError(try queue.enqueue(automaticFailure(log: "")))
        XCTAssertThrowsError(try queue.enqueue(automaticFailure(log: String(repeating: "é", count: 8_001))))
        let first = automaticFailure(log: String(repeating: "é", count: 8_000))
        try queue.enqueue(first)
        XCTAssertThrowsError(try queue.enqueue(first))
        for _ in 0..<10 { try queue.enqueue(automaticFailure()) }
        XCTAssertEqual(queue.pendingCount, 8)
        queue.setActive(false)
        queue.clear()
        queue.setActive(true)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(queue.pendingCount, 0)
        XCTAssertTrue(stub.requests.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: stub.directory.path).isEmpty)
    }

    @MainActor func testFailureRelaunchBindsEndpointAndRetriesOriginalReportOnce() async throws {
        let stub = FeedbackDeliveryStub()
        defer { stub.cleanUp() }
        let queue = FailureDelivery(directory: stub.directory, service: stub.service())
        stub.response = .failure(.offline)
        queue.setActive(true)
        let submission = automaticFailure()
        try queue.enqueue(submission)
        for _ in 0..<500 where stub.requests.isEmpty { await Task.yield() }
        let original = try XCTUnwrap(stub.requests.first)
        queue.setActive(false)
        let other = FailureDelivery(directory: stub.directory, service: stub.service(host: "other.example.test"))
        other.setActive(true)
        XCTAssertEqual(other.pendingCount, 0)
        other.setActive(false)
        let restored = FailureDelivery(directory: stub.directory, service: stub.service())
        stub.response = .success(.init(number: 12, state: .open))
        restored.setActive(true)
        restored.setActive(true)
        for _ in 0..<500 where restored.pendingCount > 0 { await Task.yield() }
        XCTAssertEqual(restored.pendingCount, 0)
        XCTAssertEqual(stub.requests.count, 2)
        let retry = try XCTUnwrap(stub.requests.last)
        XCTAssertEqual(retry.httpBody, original.httpBody)
        XCTAssertEqual(retry.value(forHTTPHeaderField: "Authorization"), original.value(forHTTPHeaderField: "Authorization"))
        let payload = try JSONDecoder().decode(FeedbackSubmission.self, from: XCTUnwrap(retry.httpBody))
        XCTAssertEqual(payload.id, submission.id)
        XCTAssertEqual(payload.diagnostics, submission.diagnostics)
        XCTAssertNil(payload.screenshot)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: stub.directory.path).isEmpty)
    }

    @MainActor func testFailureBackoffStopsOnPermanentRejectionAndOptOutDiscardsPendingRetry() async throws {
        let stub = FeedbackDeliveryStub()
        defer { stub.cleanUp() }
        stub.response = .failure(.rateLimited)
        let queue = FailureDelivery(directory: stub.directory, service: stub.service(),
                                    wait: { duration in await stub.retryDelay(duration) })
        queue.setActive(true)
        try queue.enqueue(automaticFailure())
        for _ in 0..<500 where queue.pendingCount > 0 { await Task.yield() }
        XCTAssertEqual(stub.delays, [.seconds(60), .seconds(120)])
        XCTAssertEqual(stub.requests.count, 3)
        XCTAssertEqual(queue.pendingCount, 0)

        stub.response = .failure(.offline)
        let pending = FailureDelivery(directory: stub.directory, service: stub.service())
        pending.setActive(true)
        try pending.enqueue(automaticFailure())
        for _ in 0..<500 where stub.requests.count < 4 { await Task.yield() }
        pending.setActive(false)
        pending.clear()
        let reopened = FailureDelivery(directory: stub.directory, service: stub.service())
        reopened.setActive(true)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(reopened.pendingCount, 0)
        XCTAssertEqual(stub.requests.count, 4)
    }
}

@MainActor private final class FeedbackDeliveryStub {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var requests: [URLRequest] = []
    var response: Result<FeedbackReceipt, FeedbackTransportError> = .success(.init(number: 27, state: .open))

    var delays: [Duration] = []
    func retryDelay(_ duration: Duration) {
        delays.append(duration)
        if delays.count == 2 { response = .failure(.rejected) }
    }

    func service(host: String? = "feedback.example.test") -> FeedbackService {
        FeedbackService(endpoint: FeedbackService.endpoint(forHost: host),
                        deliver: { request in try await self.record(request) })
    }

    func outbox(host: String? = "feedback.example.test") -> FeedbackOutbox {
        FeedbackOutbox(directory: directory, service: service(host: host))
    }

    private func record(_ request: URLRequest) throws -> FeedbackReceipt {
        requests.append(request)
        return try response.get()
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }
}
