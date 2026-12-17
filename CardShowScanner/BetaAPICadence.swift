import Foundation
import CoreFoundation
import CryptoKit

enum BetaAPIFamily: String, Sendable { case opportunities, research }

enum BetaAPIGameSupport {
    private static let gradedCategories: Set<Int> = [1, 2, 3, 27, 66, 68, 71, 80, 85, 89]
    static func contains(_ category: Int) -> Bool { [1, 2, 3].contains(category) }
    static func supportsResearch(_ category: Int) -> Bool { gradedCategories.contains(category) }
}

enum BetaAPICadenceFailure: Error, Equatable, Sendable {
    case invalidRequest, invalidResponse, unsupportedIndex, responseTooLarge, networkUnavailable, httpStatus(Int)
}

/// Metadata diagnostics contain fixed classifications, never provider text or
/// identifiers. Only an unsupported index can leave the exact-set route usable.
struct BetaAPIIndexValidationFailure: Error, Equatable, Sendable {
    enum Stage: String, Sendable { case envelope, categories, category, sets, set, etag }
    enum Reason: String, Sendable {
        case responseTooLarge = "response_too_large", invalidJSON = "invalid_json", expectedObject = "expected_object"
        case errorEnvelope = "error_envelope", missingField = "missing_field", unexpectedType = "unexpected_type"
        case invalidIdentifier = "invalid_identifier", tooManyEntries = "too_many_entries", invalidValue = "invalid_value"
    }
    enum Shape: String, Sendable { case missing, object, array, null, string, number, boolean }
    let stage: Stage
    let reason: Reason
    let shape: Shape?
    let observedCount: Int?
    let entryLimit: Int?

    init(stage: Stage, reason: Reason, shape: Shape? = nil,
         observedCount: Int? = nil, entryLimit: Int? = nil) {
        self.stage = stage; self.reason = reason; self.shape = shape
        self.observedCount = observedCount; self.entryLimit = entryLimit
    }

    var supportsFallback: Bool { stage != .envelope && reason != .tooManyEntries }
    var failure: BetaAPICadenceFailure {
        if reason == .responseTooLarge { return .responseTooLarge }
        return supportsFallback ? .unsupportedIndex : .invalidResponse
    }
    var diagnosticFields: [String: String] {
        var fields = ["domain": "beta_index", "stage": stage.rawValue, "reason": reason.rawValue]
        if let shape { fields["shape"] = shape.rawValue }
        if let observedCount { fields["observed_count"] = String(observedCount) }
        if let entryLimit { fields["entry_limit"] = String(entryLimit) }
        return fields
    }
}

struct BetaAPISetInfo: Equatable, Sendable {
    /// The index's data hash; it must never be sent as HTTP If-None-Match.
    let dataETag: String?
    let checkedAt: Date
}

/// One authenticated request budget for both Beta API families. Data caches are
/// credential-specific; the rate budget is shipper-specific, including rotations.
actor BetaAPICadence {
    static let shared = BetaAPICadence(disk: .shared)
    static let indexLifetime: TimeInterval = 24 * 60 * 60
    static let researchIndexLifetime: TimeInterval = 15 * 60
    static let unsupportedIndexLifetime: TimeInterval = 15 * 60
    static let maximumIndexCategories = 256
    static let maximumIndexSetsPerCategory = 50_000
    private let now: @Sendable () -> Date
    private let wait: @Sendable (TimeInterval) async throws -> Void
    private let retryJitter: @Sendable () -> TimeInterval
    private let disk: BetaAPIDiskCache?

    init(now: @escaping @Sendable () -> Date = { Date() },
         wait: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         disk: BetaAPIDiskCache? = nil, retryJitter: @escaping @Sendable () -> TimeInterval = { .random(in: 0...0.25) }) {
        self.now = now; self.wait = wait; self.disk = disk; self.retryJitter = retryJitter
    }

    nonisolated static func account(for credentials: DirectResearchCredentials) -> String {
        digest("https://beta.tcgtracking.com\0" + credentials.shipperID + "\0" + credentials.apiKey)
    }
    private nonisolated static func budgetAccount(for credentials: DirectResearchCredentials) -> String {
        digest("https://beta.tcgtracking.com\0" + credentials.shipperID)
    }
    private nonisolated static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private struct Budget {
        var window: Date
        var sent = 0
        var limit = 120
        var remaining: Int?
        var resetAt: Date?
        var cooldownUntil: Date?
    }
    private var budgets: [String: Budget] = [:]

    /// Every sent request consumes a slot, including metadata, HEAD, failures
    /// and 304. Cancellation after sending never returns that slot.
    func send(_ request: URLRequest, credentials: DirectResearchCredentials,
              loader: any ResearchHTTPDataLoading) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let checked: DirectResearchCredentials
        do { checked = try .validated(shipperID: credentials.shipperID, apiKey: credentials.apiKey) }
        catch { throw BetaAPICadenceFailure.invalidRequest }
        guard Self.allows(request) else { throw BetaAPICadenceFailure.invalidRequest }
        let account = Self.budgetAccount(for: checked)
        var request = request
        request.setValue(checked.shipperID, forHTTPHeaderField: "X-Shipper-Id")
        request.setValue(checked.apiKey, forHTTPHeaderField: "X-Api-Key")
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        request.setValue(nil, forHTTPHeaderField: "Cookie")
        let phase: ServiceDiagnosticFields.Phase = request.url?.path == "/v1/meta" ? .opportunitiesMeta
            : (request.url?.path == "/v1/research/meta" ? .researchMeta
                : (request.url?.path.hasSuffix("/research") == true ? .researchProduct : .opportunitiesProduct))
        let canRetry = (request.httpMethod ?? "GET") == "GET" && (phase == .researchMeta || phase == .researchProduct)
        var backoff: TimeInterval = 1
        while true {
            try await reserve(account: account)
            try Task.checkCancellation()
            var retryAfter: TimeInterval = 0
            do {
                let result = try await sendOnce(request, account: account, loader: loader, phase: phase)
                guard canRetry, backoff <= 8, (500..<600).contains(result.1.statusCode) else { return result }
                if result.1.value(forHTTPHeaderField: "Retry-After") != nil {
                    retryAfter = Self.retryDelay(result.1, now: now())
                }
            } catch BetaAPICadenceFailure.networkUnavailable where canRetry && backoff <= 8 {
                // A transport interruption has no response headers to apply.
            }
            try Task.checkCancellation()
            try await wait(max(backoff + retryJitter(), retryAfter))
            backoff *= 2
        }
    }

    private func sendOnce(_ request: URLRequest, account: String, loader: any ResearchHTTPDataLoading,
                          phase: ServiceDiagnosticFields.Phase) async throws -> (Data, HTTPURLResponse) {
        let started = Date()
        await ServiceDiagnosticFields.record("beta.http_started", method: .direct, phase: phase)
        try Task.checkCancellation()
        let data: Data, response: HTTPURLResponse
        do { (data, response) = try await loader.data(for: request) }
        catch {
            try Task.checkCancellation()
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            await ServiceDiagnosticFields.record("beta.http_failed", method: .direct, phase: phase, started: started, error: error)
            if let error = error as? BetaAPICadenceFailure { throw error }
            if error as? ResearchFailure == .responseTooLarge { throw BetaAPICadenceFailure.responseTooLarge }
            if error as? ResearchFailure == .invalidResponse { throw BetaAPICadenceFailure.invalidResponse }
            if phase == .researchMeta || phase == .researchProduct {
                if let failure = error as? ResearchFailure {
                    throw failure == .networkUnavailable ? BetaAPICadenceFailure.networkUnavailable : .invalidRequest
                }
                if let urlError = error as? URLError {
                    switch urlError.code {
                    case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed, .notConnectedToInternet:
                        throw BetaAPICadenceFailure.networkUnavailable
                    default: throw BetaAPICadenceFailure.invalidResponse
                    }
                }
                throw BetaAPICadenceFailure.invalidResponse
            }
            throw BetaAPICadenceFailure.networkUnavailable
        }
        guard response.url == request.url else { throw BetaAPICadenceFailure.invalidResponse }
        observe(response, account: account, at: now())
        await ServiceDiagnosticFields.record("beta.http_response", method: .direct, phase: phase,
            status: response.statusCode, started: started)
        try Task.checkCancellation()
        guard data.count <= 8 * 1_024 * 1_024 else { throw BetaAPICadenceFailure.responseTooLarge }
        return (data, response)
    }

    private nonisolated static func allows(_ request: URLRequest) -> Bool {
        guard let url = request.url, url.scheme == "https", url.host == "beta.tcgtracking.com",
              url.port == nil || url.port == 443, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, ["GET", "HEAD"].contains(request.httpMethod ?? "GET") else { return false }
        guard let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath else { return false }
        if path == "/v1/meta" || path == "/v1/research/meta" { return true }
        // Check the literal path so percent-encoded separators, empty components,
        // and query-like suffixes cannot turn into an authenticated set route.
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard [5, 6].contains(parts.count), parts[0].isEmpty, parts[1] == "v1", parts[3] == "sets",
              let category = Int(parts[2]), String(category) == String(parts[2]) else { return false }
        if parts.count == 5 {
            return BetaAPIGameSupport.contains(category) && parts[4].first != "0" && !parts[4].isEmpty &&
                parts[4].utf8.allSatisfy { (48...57).contains($0) }
        }
        return parts[5] == "research" && BetaAPIGameSupport.supportsResearch(category) &&
            indexIdentifier(String(parts[4]), family: .research) != nil
    }

    private func reserve(account: String) async throws {
        while true {
            try Task.checkCancellation()
            let current = now()
            let window = Date(timeIntervalSince1970: floor(current.timeIntervalSince1970 / 60) * 60)
            if budgets[account] == nil, budgets.count >= 256 {
                budgets = budgets.filter { _, state in
                    state.window.addingTimeInterval(120) > current || (state.cooldownUntil ?? .distantPast) > current || (state.resetAt ?? .distantPast) > current
                }
                guard budgets.count < 256 else { throw BetaAPICadenceFailure.networkUnavailable }
            }
            var state = budgets[account] ?? Budget(window: window)
            if current < state.window || current >= state.window.addingTimeInterval(60) { state.window = window; state.sent = 0 }
            if let reset = state.resetAt, current >= reset { state.remaining = nil; state.resetAt = nil }
            var deadline = max(current, state.cooldownUntil ?? current)
            if state.sent >= state.limit { deadline = max(deadline, state.window.addingTimeInterval(60)) }
            if state.remaining == 0 { deadline = max(deadline, state.resetAt ?? state.window.addingTimeInterval(60)) }
            if deadline > current {
                budgets[account] = state
                try await wait(deadline.timeIntervalSince(current))
                try Task.checkCancellation()
                // An injected clock must advance when its waiter returns. This
                // guard also prevents a broken clock from causing a busy loop.
                guard now() > current else { throw BetaAPICadenceFailure.networkUnavailable }
                continue
            }
            state.sent += 1
            if let remaining = state.remaining { state.remaining = max(0, remaining - 1) }
            budgets[account] = state
            return
        }
    }

    private func observe(_ response: HTTPURLResponse, account: String, at current: Date) {
        guard var state = budgets[account] else { return }
        if let value = Self.integerHeader(response, "X-RateLimit-Limit"), value > 0 { state.limit = min(120, value) }
        if let remaining = Self.integerHeader(response, "X-RateLimit-Remaining") {
            state.remaining = min(state.remaining ?? 120, min(120, remaining))
            if let seconds = Self.integerHeader(response, "X-RateLimit-Reset") {
                state.resetAt = max(state.resetAt ?? .distantPast, current.addingTimeInterval(TimeInterval(min(86_400, max(1, seconds)))))
            } else if state.resetAt == nil { state.resetAt = state.window.addingTimeInterval(60) }
        }
        if response.statusCode == 429 || (response.statusCode == 503 && response.value(forHTTPHeaderField: "Retry-After") != nil) {
            let deadline = current.addingTimeInterval(Self.retryDelay(response, now: current))
            state.cooldownUntil = max(state.cooldownUntil ?? .distantPast, deadline)
        }
        budgets[account] = state
    }

    private nonisolated static func integerHeader(_ response: HTTPURLResponse, _ name: String) -> Int? {
        guard let text = response.value(forHTTPHeaderField: name), text.utf8.count <= 10,
              text.utf8.allSatisfy({ (48...57).contains($0) }), let value = Int(text) else { return nil }
        return value
    }
    private nonisolated static func retryDelay(_ response: HTTPURLResponse, now: Date) -> TimeInterval {
        guard let value = response.value(forHTTPHeaderField: "Retry-After"), value.count <= 128 else { return 60 }
        if let number = Double(value), number.isFinite, number >= 0 { return min(86_400, max(1, number)) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { min(86_400, max(1, $0.timeIntervalSince(now))) } ?? 60
    }

    private struct SetIndex: Sendable { let dataETag: String? }
    private struct IndexEntry: Sendable {
        let data: Data
        let httpETag: String?
        let checkedAt: Date
        let sets: [String: SetIndex]
    }
    private struct Pending {
        let generation: UUID
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<IndexEntry, Error>]
    }
    private var indices: [String: IndexEntry] = [:]
    private var unsupportedIndices: [String: Date] = [:]
    private var pending: [String: Pending] = [:]
    private var epoch = UUID()

    func setInfo(family: BetaAPIFamily, category: Int, group: Int, forceRefresh: Bool = false,
                 credentials: DirectResearchCredentials, loader: any ResearchHTTPDataLoading) async throws -> BetaAPISetInfo {
        try Task.checkCancellation()
        switch family {
        case .opportunities:
            guard BetaAPIGameSupport.contains(category), group > 0 else { throw BetaAPICadenceFailure.invalidRequest }
        case .research:
            guard BetaAPIGameSupport.supportsResearch(category), Self.indexIdentifier(String(group), family: .research) != nil else {
                throw BetaAPICadenceFailure.invalidRequest
            }
        }
        let key = Self.account(for: credentials) + ":" + family.rawValue
        if forceRefresh { unsupportedIndices[key] = nil }
        else if let rejectedAt = unsupportedIndices[key] {
            if now() >= rejectedAt, now().timeIntervalSince(rejectedAt) < Self.unsupportedIndexLifetime {
                throw BetaAPICadenceFailure.unsupportedIndex
            }
            unsupportedIndices[key] = nil
        }
        let currentEpoch = epoch
        if indices[key] == nil, let saved = await disk?.entry(for: key, kind: .index),
           let decoded = try? Self.decodeIndex(saved.data, family: family, httpETag: saved.httpETag, checkedAt: saved.checkedAt) {
            guard epoch == currentEpoch else { throw CancellationError() }
            if indices[key] == nil { indices[key] = decoded; trimIndices(keeping: key) }
        }
        try Task.checkCancellation()
        guard epoch == currentEpoch else { throw CancellationError() }
        let entry: IndexEntry
        if !forceRefresh, let cached = indices[key], now() >= cached.checkedAt,
           now().timeIntervalSince(cached.checkedAt) < (family == .research ? Self.researchIndexLifetime : Self.indexLifetime) { entry = cached }
        else {
            let waiter = UUID()
            entry = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                    if pending[key] != nil { pending[key]?.waiters[waiter] = continuation }
                    else {
                        let generation = UUID()
                        pending[key] = Pending(generation: generation, task: nil, waiters: [waiter: continuation])
                        pending[key]?.task = Task { await self.fetchIndex(key: key, generation: generation, family: family,
                                                                       credentials: credentials, loader: loader) }
                    }
                }
            } onCancel: { Task { await self.cancel(waiter: waiter, key: key) } }
        }
        try Task.checkCancellation()
        guard let set = entry.sets["\(category):\(group)"] else { throw BetaAPICadenceFailure.httpStatus(404) }
        return BetaAPISetInfo(dataETag: set.dataETag, checkedAt: entry.checkedAt)
    }

    private func fetchIndex(key: String, generation: UUID, family: BetaAPIFamily,
                            credentials: DirectResearchCredentials, loader: any ResearchHTTPDataLoading) async {
        do {
            let old = indices[key]
            let path = family == .opportunities ? "/v1/meta" : "/v1/research/meta"
            var request = URLRequest(url: URL(string: "https://beta.tcgtracking.com" + path)!,
                                     cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let validator = family == .research ? Self.researchValidator(old?.httpETag) : old?.httpETag
            if let validator { request.setValue(validator, forHTTPHeaderField: "If-None-Match") }
            let (data, response) = try await send(request, credentials: credentials, loader: loader)
            let responseTag = response.value(forHTTPHeaderField: "ETag")
            let httpETag = family == .research ? Self.researchValidator(responseTag) : Self.safeETag(responseTag)
            let result: IndexEntry
            switch response.statusCode {
            case 200: result = try Self.decodeIndex(data, family: family, httpETag: httpETag, checkedAt: now())
            case 304:
                guard let old, family != .research || Self.validResearch304(sent: validator, received: responseTag) else {
                    throw BetaAPICadenceFailure.invalidResponse
                }
                result = IndexEntry(data: old.data, httpETag: httpETag ?? old.httpETag,
                                    checkedAt: now(), sets: old.sets)
            case 404 where family == .research:
                guard pending[key]?.generation == generation else { return }
                indices[key] = nil
                await disk?.remove(for: key, kind: .index)
                throw BetaAPICadenceFailure.httpStatus(404)
            default: throw BetaAPICadenceFailure.httpStatus(response.statusCode)
            }
            try Task.checkCancellation()
            guard pending[key]?.generation == generation else { return }
            await disk?.store(.init(data: result.data, httpETag: result.httpETag, dataETag: nil, checkedAt: result.checkedAt), for: key, kind: .index)
            try Task.checkCancellation()
            guard let request = pending[key], request.generation == generation else { return }
            indices[key] = result
            unsupportedIndices[key] = nil
            trimIndices(keeping: key)
            pending[key] = nil
            for continuation in request.waiters.values { continuation.resume(returning: result) }
        } catch {
            guard pending[key]?.generation == generation else { return }
            var failure: Error = Task.isCancelled ? CancellationError() : error
            if !Task.isCancelled, let validation = error as? BetaAPIIndexValidationFailure {
                await ServiceDiagnosticFields.record("beta.index_rejected", method: .direct,
                    phase: family == .opportunities ? .opportunitiesMeta : .researchMeta, error: validation)
                guard pending[key]?.generation == generation else { return }
                if Task.isCancelled { failure = CancellationError() }
                else {
                    failure = validation.failure
                    if validation.supportsFallback {
                        // Keep only the classification briefly. Neither the rejected
                        // body nor a prior index may validate a shard as fresh.
                        indices[key] = nil
                        unsupportedIndices[key] = now()
                        trimUnsupportedIndices(keeping: key)
                        await disk?.remove(for: key, kind: .index)
                    }
                }
            }
            guard let request = pending[key], request.generation == generation else { return }
            pending[key] = nil
            if Task.isCancelled { failure = CancellationError() }
            for continuation in request.waiters.values { continuation.resume(throwing: failure) }
        }
    }

    private func cancel(waiter: UUID, key: String) {
        let continuation = pending[key]?.waiters.removeValue(forKey: waiter)
        continuation?.resume(throwing: CancellationError())
        if pending[key]?.waiters.isEmpty == true { pending[key]?.task?.cancel(); pending[key] = nil }
    }

    private func trimIndices(keeping key: String) {
        while indices.count > 8, let oldest = indices.filter({ $0.key != key }).min(by: { $0.value.checkedAt < $1.value.checkedAt })?.key { indices[oldest] = nil }
    }

    private func trimUnsupportedIndices(keeping key: String) {
        while unsupportedIndices.count > 8, let oldest = unsupportedIndices.filter({ $0.key != key }).min(by: { $0.value < $1.value })?.key {
            unsupportedIndices[oldest] = nil
        }
    }

    private nonisolated static func safeETag(_ text: String?) -> String? {
        guard let text, !text.isEmpty, text.utf8.count <= 512,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return text
    }

    /// Only a single quoted HTTP entity tag can validate a stored response.
    /// The opaque data hashes inside Research JSON have different semantics.
    nonisolated static func researchValidator(_ text: String?) -> String? {
        guard let value = safeETag(text) else { return nil }
        let tag = value.dropFirst(value.hasPrefix("W/") ? 2 : 0)
        guard tag.utf8.count >= 2, tag.first == "\"", tag.last == "\"",
              tag.utf8.dropFirst().dropLast().allSatisfy({ $0 > 32 && $0 != 34 && $0 != 127 }) else { return nil }
        return value
    }

    nonisolated static func validResearch304(sent: String?, received: String?) -> Bool {
        guard let sent = researchValidator(sent) else { return false }
        guard let received else { return true }
        guard let tag = researchValidator(received) else { return false }
        // If-None-Match on GET uses weak comparison, keeping the opaque tag exact.
        return sent.utf8.dropFirst(sent.hasPrefix("W/") ? 2 : 0)
            .elementsEqual(tag.utf8.dropFirst(tag.hasPrefix("W/") ? 2 : 0))
    }
    private nonisolated static func decodeIndex(_ data: Data, family: BetaAPIFamily, httpETag: String?, checkedAt: Date) throws -> IndexEntry {
        IndexEntry(data: data, httpETag: httpETag, checkedAt: checkedAt, sets: try parseIndex(data, family: family).sets)
    }

    nonisolated static func validateIndex(_ data: Data, family: BetaAPIFamily = .opportunities) throws {
        let index = try parseIndex(data, family: family)
        if family == .research, !index.hasResearchCategory {
            throw BetaAPIIndexValidationFailure(stage: .categories, reason: .invalidValue)
        }
    }

    private nonisolated static func indexIdentifier(_ key: String, family: BetaAPIFamily) -> Int? {
        guard family != .research || key.utf8.count <= 12,
              let id = Int(key), id > 0, String(id) == key else { return nil }
        return id
    }

    private nonisolated static func matchesOptionalID(_ value: Any?, _ expected: Int) -> Bool {
        guard let value else { return true }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return number.decimalValue == Decimal(expected)
    }

    private nonisolated static func indexShape(_ value: Any?) -> BetaAPIIndexValidationFailure.Shape {
        guard let value else { return .missing }
        if value is NSNull { return .null }
        if value is [String: Any] { return .object }
        if value is [Any] { return .array }
        if value is String { return .string }
        if let number = value as? NSNumber { return CFGetTypeID(number) == CFBooleanGetTypeID() ? .boolean : .number }
        return .object
    }

    private nonisolated static func parseIndex(_ data: Data, family: BetaAPIFamily) throws -> (sets: [String: SetIndex], hasResearchCategory: Bool) {
        typealias Rejection = BetaAPIIndexValidationFailure
        guard data.count <= 8 * 1_024 * 1_024 else { throw Rejection(stage: .envelope, reason: .responseTooLarge) }
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) }
        catch { throw Rejection(stage: .envelope, reason: .invalidJSON) }
        guard let body = object as? [String: Any] else {
            throw Rejection(stage: .envelope, reason: .expectedObject, shape: indexShape(object))
        }
        guard body["error"] == nil, (body["success"] as? Bool) != false else {
            throw Rejection(stage: .envelope, reason: .errorEnvelope)
        }
        guard let categories = body["categories"] as? [String: Any] else {
            throw Rejection(stage: .categories, reason: body["categories"] == nil ? .missingField : .unexpectedType,
                            shape: indexShape(body["categories"]))
        }
        guard categories.count <= maximumIndexCategories else {
            throw Rejection(stage: .categories, reason: .tooManyEntries,
                observedCount: categories.count, entryLimit: maximumIndexCategories)
        }
        var sets: [String: SetIndex] = [:]
        var validCategories = 0
        var hasResearchCategory = false
        for (category, value) in categories {
            guard let categoryID = indexIdentifier(category, family: family) else {
                if family == .research { continue }
                throw Rejection(stage: .category, reason: .invalidIdentifier)
            }
            validCategories += 1
            guard let value = value as? [String: Any] else {
                throw Rejection(stage: .category, reason: .unexpectedType, shape: indexShape(value))
            }
            if family == .research, !matchesOptionalID(value["category_id"], categoryID) {
                throw Rejection(stage: .category, reason: .invalidIdentifier)
            }
            if family == .research, BetaAPIGameSupport.supportsResearch(categoryID) { hasResearchCategory = true }
            guard let groups = value["sets"] as? [String: Any] else {
                throw Rejection(stage: .sets, reason: value["sets"] == nil ? .missingField : .unexpectedType,
                                shape: indexShape(value["sets"]))
            }
            guard groups.count <= maximumIndexSetsPerCategory else {
                throw Rejection(stage: .sets, reason: .tooManyEntries,
                    observedCount: groups.count, entryLimit: maximumIndexSetsPerCategory)
            }
            var validGroups = 0
            for (group, value) in groups {
                guard let groupID = indexIdentifier(group, family: family) else {
                    if family == .research { continue }
                    throw Rejection(stage: .set, reason: .invalidIdentifier)
                }
                guard let value = value as? [String: Any] else {
                    throw Rejection(stage: .set, reason: .unexpectedType, shape: indexShape(value))
                }
                if family == .research, !matchesOptionalID(value["category_id"], categoryID) || !matchesOptionalID(value["group_id"], groupID) {
                    throw Rejection(stage: .set, reason: .invalidIdentifier)
                }
                validGroups += 1
                let hash: String?
                if value["etag"] == nil || value["etag"] is NSNull { hash = nil }
                else {
                    guard let text = value["etag"] as? String else {
                        throw Rejection(stage: .etag, reason: .unexpectedType, shape: indexShape(value["etag"]))
                    }
                    guard let checked = safeETag(text) else { throw Rejection(stage: .etag, reason: .invalidValue, shape: .string) }
                    hash = checked
                }
                sets[category + ":" + group] = SetIndex(dataETag: hash)
            }
            if !groups.isEmpty && validGroups == 0 { throw Rejection(stage: .set, reason: .invalidIdentifier) }
        }
        if !categories.isEmpty && validCategories == 0 { throw Rejection(stage: .category, reason: .invalidIdentifier) }
        return (sets, hasResearchCategory)
    }

    /// Clearing saved data intentionally preserves the shipper's request budget.
    func clear() async {
        epoch = UUID()
        indices.removeAll()
        unsupportedIndices.removeAll()
        for request in pending.values {
            request.task?.cancel()
            for continuation in request.waiters.values { continuation.resume(throwing: CancellationError()) }
        }
        pending.removeAll()
        await disk?.clear()
    }
}
