import Foundation
import UIKit
import WebKit

@MainActor protocol CardShowInventoryProviding {
    func locations() async throws -> [CardShowInventoryLocation]
    func fetch(locationID: Int) async throws -> CardShowInventorySnapshot
    func fetch(expectedLocationID: Int?) async throws -> CardShowInventorySnapshot
    func cancel()
}

/// Read stock from every active location in the signed-in account. Progress is
/// completed locations and total active locations; stock returns only as a whole.
@MainActor protocol ShowPickInventoryProviding {
    func locations() async throws -> [CardShowInventoryLocation]
    func fetchPickInventory(progress: @escaping @MainActor (Int, Int) -> Void) async throws -> [CardShowInventorySnapshot]
    func cancel()
}

enum ShowPickInventoryFailure: LocalizedError, Equatable, Sendable {
    case unsupportedStock(location: CardShowInventoryLocation)

    var errorDescription: String? {
        switch self {
        case .unsupportedStock(let location):
            "TCGTracking reported custom stock while reading \(location.name) (#\(location.id)). A complete Pick List cannot be verified from this account's card stock data."
        }
    }
}

extension CardShowInventoryProviding {
    func locations() async throws -> [CardShowInventoryLocation] {
        throw CardShowInventoryFailure.locationNotFound
    }

    func fetch(locationID: Int) async throws -> CardShowInventorySnapshot {
        throw CardShowInventoryFailure.locationChanged
    }

    func fetch(expectedLocationID: Int?) async throws -> CardShowInventorySnapshot {
        throw CardShowInventoryFailure.locationNotFound
    }
}

protocol CardShowInventoryHTTPDataLoading: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func cancel()
}
extension CardShowInventoryHTTPDataLoading { func cancel() {} }

/// A foreground, read-only bridge to the existing website account session.
/// Cookies enter an ephemeral, fixed-host HTTP session and never enter logs,
/// list data, Keychain API credentials, exports or the shared URLSession store.
@MainActor final class CardShowInventoryWebsiteClient: CardShowInventoryProviding, ShowPickInventoryProviding {
    private let cookies: @MainActor () async -> [HTTPCookie]
    private let makeLoader: @MainActor ([HTTPCookie]) -> any CardShowInventoryHTTPDataLoading
    private let isActive: @MainActor () -> Bool
    private let now: @MainActor () -> Date
    private let log: DiagnosticLog
    private var generation = UUID()
    private let profileGeneration = InventoryProfiles.shared.resources.generation
    private var websiteRevision: UUID?
    private var currentLoader: (any CardShowInventoryHTTPDataLoading)?
    private var cancelCurrentDecode: (() -> Void)?

    private struct Request: Sendable {
        let id: UUID
        let loader: any CardShowInventoryHTTPDataLoading
        let deadline: Date?
        let pickInventory: Bool
    }

    init(cookies: @escaping @MainActor () async -> [HTTPCookie] = {
        await withCheckedContinuation { continuation in
            InventoryProfiles.shared.resources.website.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
    }, makeLoader: @escaping @MainActor ([HTTPCookie]) -> any CardShowInventoryHTTPDataLoading = {
        NativeCardShowInventoryHTTPDataLoader(cookies: $0)
    }, isActive: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active },
       now: @escaping @MainActor () -> Date = Date.init, log: DiagnosticLog? = nil) {
        self.cookies = cookies; self.makeLoader = makeLoader; self.isActive = isActive; self.now = now
        self.log = log ?? .shared
    }

    func locations() async throws -> [CardShowInventoryLocation] {
        try await withRequest { request in
            do {
                let locations = try await activeLocations(using: request)
                try checkCurrent(request.id)
                log.record("card_show_inventory.location_decoded", ["phase": "locations", "records": String(locations.count)])
                return locations
            } catch {
                throw try reportedFailure(error, request: request, phase: "locations")
            }
        }
    }

    func fetch(locationID: Int) async throws -> CardShowInventorySnapshot {
        guard locationID > 0 else { throw CardShowInventoryFailure.locationChanged }
        return try await fetch { locations in
            guard let location = locations.first(where: { $0.id == locationID }) else {
                throw CardShowInventoryFailure.locationChanged
            }
            return location
        }
    }

    func fetch(expectedLocationID: Int?) async throws -> CardShowInventorySnapshot {
        try await fetch { try CardShowInventoryDecoder.location(in: $0, expectedID: expectedLocationID) }
    }

    func fetchPickInventory(progress: @escaping @MainActor (Int, Int) -> Void) async throws -> [CardShowInventorySnapshot] {
        try await withRequest(pickInventory: true) { request in
            let catalog: [CardShowInventoryLocation]
            do { catalog = try await activeLocations(using: request) }
            catch { throw try reportedFailure(error, request: request, phase: "locations") }
            try checkCurrent(request.id)
            log.record("card_show_inventory.location_decoded", ["phase": "locations", "records": String(catalog.count)])
            progress(0, catalog.count)
            var results: [CardShowInventorySnapshot] = []
            results.reserveCapacity(catalog.count)
            var remainingRows = CardShowInventoryDecoder.maximumPickRows
            // The verified route serves one location at a time. Keep one
            // request in flight instead of flooding an account with stock reads.
            for location in catalog {
                let snapshot = try await fetchStock(location, catalog: catalog, using: request, rowBudget: remainingRows)
                remainingRows -= snapshot.rows.count
                results.append(snapshot)
                progress(results.count, catalog.count)
            }
            try checkCurrent(request.id)
            log.record("card_show_inventory.pick_inventory_decoded", ["phase": "stock",
                "records": String(CardShowInventoryDecoder.maximumPickRows - remainingRows), "observed_count": String(results.count)])
            return results
        }
    }

    private func withRequest<Value: Sendable>(pickInventory: Bool = false,
                                             _ operation: @MainActor (Request) async throws -> Value) async throws -> Value {
        cancel()
        let id = generation
        let access = InventoryProfiles.shared.resources.access
        guard !access.paused else { throw CardShowInventoryFailure.signInRequired }
        websiteRevision = access.revision
        try checkCurrent(id)
        let savedCookies = await cookies()
        try checkCurrent(id)
        let scoped = Self.accountCookies(savedCookies, now: now())
        guard !scoped.isEmpty else {
            log.record("card_show_inventory.rejected", ["phase": "session", "stage": "session", "reason": "missing_session"])
            throw CardShowInventoryFailure.signInRequired
        }
        let loader = makeLoader(scoped)
        currentLoader = loader
        // Pick may make hundreds of short requests. Each HTTP task has its own
        // timeout, so a steadily progressing account read has no total cutoff.
        let deadline = pickInventory ? nil : now().addingTimeInterval(120)
        let request = Request(id: id, loader: loader, deadline: deadline, pickInventory: pickInventory)
        defer {
            loader.cancel()
            if generation == id { currentLoader = nil }
        }
        return try await withTaskCancellationHandler {
            try await operation(request)
        } onCancel: {
            loader.cancel()
        }
    }

    private func activeLocations(using request: Request) async throws -> [CardShowInventoryLocation] {
        let data = try await load(Self.locationsURL, phase: "locations", using: request)
        if request.pickInventory {
            return try await decodeForPick(using: request) { try CardShowInventoryDecoder.locations(data) }
        }
        return try CardShowInventoryDecoder.locations(data)
    }

    private func fetch(selectLocation: ([CardShowInventoryLocation]) throws -> CardShowInventoryLocation) async throws -> CardShowInventorySnapshot {
        try await withRequest { request in
            let catalog: [CardShowInventoryLocation]
            let location: CardShowInventoryLocation
            do {
                catalog = try await activeLocations(using: request)
                location = try selectLocation(catalog)
                log.record("card_show_inventory.location_decoded", ["phase": "locations", "records": "1"])
            } catch {
                throw try reportedFailure(error, request: request, phase: "locations")
            }
            return try await fetchStock(location, catalog: catalog, using: request)
        }
    }

    private func fetchStock(_ location: CardShowInventoryLocation, catalog: [CardShowInventoryLocation],
                            using request: Request, rowBudget: Int? = nil) async throws -> CardShowInventorySnapshot {
        var requestedPage = 1
        do {
            let first = try await stockPage(1, location: location, using: request, remainingPickRows: rowBudget)
            if !request.pickInventory { recordPage(first) }
            var rows = first.rows
            var seen = Set(rows.map(\.inventoryID))
            if first.pages > 1 {
                for page in 2...first.pages {
                    requestedPage = page
                    let result = try await stockPage(page, location: location, using: request, remainingPickRows: rowBudget)
                    guard result.total == first.total, result.pages == first.pages,
                          result.reportsSeparateCustomStock == first.reportsSeparateCustomStock else {
                        throw CardShowInventoryValidationFailure(.pagination, .changingTotals, page: page)
                    }
                    if !request.pickInventory { recordPage(result) }
                    for row in result.rows {
                        guard seen.insert(row.inventoryID).inserted else {
                            throw CardShowInventoryValidationFailure(.snapshot, .duplicateInventory, page: page)
                        }
                        rows.append(row)
                    }
                }
            }
            try checkCurrent(request.id)
            guard rows.count == first.total else { throw CardShowInventoryValidationFailure(.snapshot, .finalCount) }
            if !request.pickInventory {
                log.record("card_show_inventory.snapshot_decoded", ["phase": "stock", "records": String(rows.count), "total": String(first.total)])
            }
            return .init(location: location, rows: rows, fetchedAt: now(), activeLocations: catalog,
                         reportsSeparateCustomStock: first.reportsSeparateCustomStock)
        } catch {
            let failure = try reportedFailure(error, request: request, phase: "stock", page: requestedPage)
            if request.pickInventory, (error as? CardShowInventoryValidationFailure)?.unsupportedStock == true {
                throw ShowPickInventoryFailure.unsupportedStock(location: location)
            }
            throw failure
        }
    }

    private func stockPage(_ page: Int, location: CardShowInventoryLocation, using request: Request,
                           remainingPickRows: Int?) async throws -> CardShowInventoryDecoder.Page {
        let data = try await load(Self.stockURL(locationID: location.id, page: page), phase: "stock", using: request)
        if request.pickInventory {
            return try await decodeForPick(using: request) {
                try CardShowInventoryDecoder.page(data, location: location, requestedPage: page, remainingPickRows: remainingPickRows)
            }
        }
        return try CardShowInventoryDecoder.page(data, location: location, requestedPage: page)
    }

    private func decodeForPick<Value: Sendable>(using request: Request,
                                                _ decode: @escaping @Sendable () throws -> Value) async throws -> Value {
        try checkCurrent(request.id)
        // JSON parsing and per-row normalization can be substantial account
        // work. Both the parent Task and the provider's explicit cancel retire it.
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let value = try decode()
            try Task.checkCancellation()
            return value
        }
        cancelCurrentDecode = { worker.cancel() }
        defer { if generation == request.id { cancelCurrentDecode = nil } }
        let value = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        try checkCurrent(request.id)
        return value
    }

    private func reportedFailure(_ error: Error, request: Request, phase: String, page: Int? = nil) throws -> CardShowInventoryFailure {
        try checkCurrent(request.id)
        if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
        let rejection = error as? CardShowInventoryValidationFailure
        let failure = rejection?.failure ?? (error as? CardShowInventoryFailure) ?? .networkUnavailable
        var fields = rejection?.diagnosticFields ?? ["stage": phase == "locations" ? "locations" : "response", "reason": failure.diagnosticReason]
        fields["phase"] = phase
        if fields["page"] == nil, let page { fields["page"] = String(page) }
        log.record("card_show_inventory.rejected", fields)
        return failure
    }

    private func recordPage(_ page: CardShowInventoryDecoder.Page) {
        var fields = ["phase": "stock", "page": String(page.page),
            "records": String(page.rows.count), "total": String(page.total)]
        fields.merge(page.marketPriceDiagnosticFields) { _, value in value }
        log.record("card_show_inventory.page_decoded", fields)
    }

    func cancel() {
        generation = UUID(); currentLoader?.cancel(); currentLoader = nil
        cancelCurrentDecode?(); cancelCurrentDecode = nil
    }

    private func checkCurrent(_ id: UUID) throws {
        try Task.checkCancellation()
        guard generation == id, profileGeneration == InventoryProfiles.shared.resources.generation,
              websiteRevision == InventoryProfiles.shared.resources.access.revision, isActive() else { throw CancellationError() }
    }

    private func load(_ url: URL, phase: String, using operation: Request) async throws -> Data {
        try checkCurrent(operation.id)
        if let deadline = operation.deadline, now() > deadline { throw CardShowInventoryFailure.networkUnavailable }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("https://tcgtracking.com/dashboard.php?tab=inventory", forHTTPHeaderField: "Referer")
        let (data, response) = try await operation.loader.data(for: request)
        try checkCurrent(operation.id)
        if let deadline = operation.deadline, now() > deadline { throw CardShowInventoryFailure.networkUnavailable }
        if !operation.pickInventory || phase == "locations" || response.statusCode != 200 {
            log.record("card_show_inventory.http_response", ["phase": phase, "code": String(response.statusCode)])
        }
        guard response.url == url else { throw CardShowInventoryValidationFailure(.response, .responseURL) }
        switch response.statusCode {
        case 200: break
        case 301...399, 401, 403:
            throw CardShowInventoryValidationFailure(.response, .httpAuthentication, failure: .signInRequired)
        case 429: throw CardShowInventoryValidationFailure(.response, .rateLimited, failure: .rateLimited)
        default: throw CardShowInventoryValidationFailure(.response, .httpStatus, failure: .networkUnavailable)
        }
        guard response.mimeType?.lowercased() == "application/json" else {
            throw CardShowInventoryValidationFailure(.response, .contentType, failure: .signInRequired)
        }
        guard data.count <= CardShowInventoryDecoder.maximumPageBytes else {
            throw CardShowInventoryValidationFailure(.response, .responseTooLarge, failure: .responseTooLarge)
        }
        return data
    }

    static let locationsURL = URL(string: "https://tcgtracking.com/dash/controllers/ajax/inventory-locations.php?action=list")!
    static func stockURL(locationID: Int, page: Int) -> URL {
        var url = URLComponents(string: "https://tcgtracking.com/dash/controllers/ajax/inventory-stock.php")!
        url.queryItems = [URLQueryItem(name: "action", value: "list"), URLQueryItem(name: "location_ids", value: String(locationID)),
                          URLQueryItem(name: "page", value: String(page)), URLQueryItem(name: "limit", value: String(CardShowInventoryDecoder.pageLimit)),
                          URLQueryItem(name: "sort", value: "live_desc")]
        return url.url!
    }

    static func accountCookies(_ cookies: [HTTPCookie], now: Date) -> [HTTPCookie] {
        cookies.filter {
            let domain = $0.domain.lowercased()
            return (domain == "tcgtracking.com" || domain == ".tcgtracking.com") &&
                ($0.expiresDate == nil || $0.expiresDate! > now)
        }
    }
}

final class NativeCardShowInventoryHTTPDataLoader: CardShowInventoryHTTPDataLoading, @unchecked Sendable {
    private let session: URLSession
    init(cookies: [HTTPCookie]) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil; configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 25; configuration.timeoutIntervalForResource = 30
        configuration.httpShouldSetCookies = true
        for cookie in cookies { configuration.httpCookieStorage?.setCookie(cookie) }
        session = URLSession(configuration: configuration, delegate: SessionDelegate(), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }
    func cancel() { session.invalidateAndCancel() }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, Self.allowed(url), request.httpMethod == "GET" else {
            throw CardShowInventoryFailure.invalidResponse
        }
        let (bytes, rawResponse) = try await session.bytes(for: request)
        guard let response = rawResponse as? HTTPURLResponse, response.url == url else { throw CardShowInventoryFailure.invalidResponse }
        guard response.expectedContentLength <= Int64(CardShowInventoryDecoder.maximumPageBytes) else {
            throw CardShowInventoryFailure.responseTooLarge
        }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < CardShowInventoryDecoder.maximumPageBytes else { throw CardShowInventoryFailure.responseTooLarge }
            data.append(byte)
        }
        return (data, response)
    }

    static func allowed(_ url: URL) -> Bool {
        guard url.scheme == "https", url.host == "tcgtracking.com", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, url.fragment == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let query = components.queryItems,
              Set(query.map(\.name)).count == query.count else { return false }
        let values = Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") })
        if url.path == "/dash/controllers/ajax/inventory-locations.php" { return values == ["action": "list"] }
        guard url.path == "/dash/controllers/ajax/inventory-stock.php", values.count == 5,
              values["action"] == "list", values["sort"] == "live_desc", values["limit"] == "500",
              let location = values["location_ids"].flatMap(Int.init), location > 0,
              let page = values["page"].flatMap(Int.init), (1...CardShowInventoryDecoder.maximumPickPages).contains(page) else { return false }
        return values.keys.allSatisfy { ["action", "location_ids", "page", "limit", "sort"].contains($0) }
    }

    private final class SessionDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                              ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }
    }
}
