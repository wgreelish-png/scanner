import Foundation

protocol ResearchProviding: Sendable {
    func research(for card: CardCandidate, forceRefresh: Bool) async throws -> ResearchProductDetails
}

protocol ResearchHTTPDataLoading: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Only the user's research server receives this request. TCGTracking and PSA
/// account credentials belong on that server, never in this client.
struct ResearchClient: ResearchProviding {
    let baseURL: URL
    private let token: String?
    private let resolver: any OpenAPISetResolving
    private let loader: any ResearchHTTPDataLoading

    init(baseURL: URL, token: String? = nil,
         resolver: any OpenAPISetResolving = CatalogOpenAPISetResolver.shared,
         loader: any ResearchHTTPDataLoading = NativeResearchHTTPDataLoader()) {
        self.baseURL = baseURL; self.token = token; self.resolver = resolver; self.loader = loader
    }

    func research(for card: CardCandidate, forceRefresh: Bool) async throws -> ResearchProductDetails {
        try Task.checkCancellation()
        guard Self.validBaseURL(baseURL) else { throw ResearchFailure.notConfigured }
        guard let category = OpenAPIMarketPricing.categoryID(card.identity.game),
              BetaAPIGameSupport.supportsResearch(category),
              let productText = OpenAPIMarketPricing.productID(card.identity.productID),
              let product = Int(productText), product > 0 else { throw ResearchFailure.unsupportedCard }
        let group = try await Self.resolveGroup(for: card, using: resolver)
        let url = baseURL.appendingPathComponent("api/v1/research/\(category)/\(group)/\(product)")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if forceRefresh { request.setValue("no-cache", forHTTPHeaderField: "Cache-Control") }
        if let token, !token.isEmpty {
            guard token.count <= 4_096, !token.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw ResearchFailure.notConfigured
            }
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        let data: Data, response: HTTPURLResponse
        let started = Date()
        await ServiceDiagnosticFields.record("research.http_started", method: .server, phase: .researchProduct)
        try Task.checkCancellation()
        do { (data, response) = try await loader.data(for: request) }
        catch {
            try Task.checkCancellation()
            await ServiceDiagnosticFields.record("research.http_failed", method: .server, phase: .researchProduct, started: started, error: error)
            if let failure = error as? ResearchFailure { throw failure }
            throw ResearchFailure.networkUnavailable
        }
        try Task.checkCancellation()
        await ServiceDiagnosticFields.record("research.http_response", method: .server, phase: .researchProduct, status: response.statusCode, started: started)
        try Task.checkCancellation()
        guard response.url == url else { throw ResearchFailure.invalidResponse }
        switch response.statusCode {
        case 200: return try ResearchProductDetails.decode(data, expectedCategoryID: category, expectedGroupID: group, expectedProductID: product)
        case 401: throw ResearchFailure.authorizationRequired
        case 403: throw ResearchFailure.accessDenied
        case 204, 404: throw ResearchFailure.notCovered
        case 502:
            // My Server reports upstream credential/IP rejection separately
            // from a rejected device token. Never display remote error text.
            if let failure = try? JSONDecoder().decode(ServerError.self, from: data),
               failure.error.code == "research_access_denied" { throw ResearchFailure.accessDenied }
            throw ResearchFailure.serviceUnavailable(502)
        default: throw ResearchFailure.serviceUnavailable(response.statusCode)
        }
    }

    private struct ServerError: Decodable {
        struct Detail: Decodable { let code: String }
        let error: Detail
    }

    static func resolveGroup(for card: CardCandidate, using resolver: any OpenAPISetResolving) async throws -> Int {
        let group: Int?
        do { group = try await resolver.setID(for: card) }
        catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            if OpenAPIConnectivityFailure.allowsOfflineFallback(error) { throw ResearchFailure.networkUnavailable }
            if let failure = error as? OpenAPIPricingFailure, case .httpStatus(let status) = failure,
               status == 429 || (500..<600).contains(status) { throw ResearchFailure.serviceUnavailable(status) }
            throw ResearchFailure.catalogUnavailable
        }
        try Task.checkCancellation()
        guard let group, (1...999_999_999_999).contains(group) else { throw ResearchFailure.catalogUnavailable }
        return group
    }

    static func validBaseURL(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.port == nil || (1...65_535).contains(url.port!),
              url.path.isEmpty || url.path == "/" else { return false }
        return true
    }
}

final class NativeResearchHTTPDataLoader: ResearchHTTPDataLoading, @unchecked Sendable {
    static let maximumBytes = 2 * 1_024 * 1_024
    private let session: URLSession
    private let maximumResponseBytes: Int
    init(maximumBytes: Int = NativeResearchHTTPDataLoader.maximumBytes) {
        maximumResponseBytes = max(1, min(maximumBytes, 8 * 1_024 * 1_024))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil; configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil; configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 25; configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration, delegate: ResearchSessionDelegate(), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { throw ResearchFailure.notConfigured }
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse, response.url == url else { throw ResearchFailure.invalidResponse }
        guard response.expectedContentLength <= Int64(maximumResponseBytes) else { throw ResearchFailure.responseTooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumResponseBytes else { throw ResearchFailure.responseTooLarge }
            data.append(byte)
        }
        return (data, response)
    }
    private final class ResearchSessionDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }
    }
}
