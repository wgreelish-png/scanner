import Foundation
import CoreFoundation

struct NSPUsage: Equatable, Sendable {
    var minuteLimit: Int? = nil
    var minuteRemaining: Int? = nil
    var dailyLimit: Int? = nil
    var dailyRemaining: Int? = nil
    var maxCards: Int? = nil
}

struct NSPScanReply: Sendable {
    let data: Data
    let usage: NSPUsage
}

enum NSPClientError: LocalizedError, Equatable {
    case invalidKey, invalidGame, invalidCardCount, invalidImage, imageTooLarge
    case unauthorized, forbidden, inactiveBeta, restrictedNetwork, restrictedOrigin, restrictedGame, restrictedCardCount
    case rateLimited(retryAfter: Int?)
    case invalidResponse, responseTooLarge, connectionFailed
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .invalidKey: return "Enter a valid NSP scan key."
        case .invalidGame: return "Choose a supported NSP game for this photo."
        case .invalidCardCount: return "Choose between 1 and 20 cards per photo."
        case .invalidImage: return "NSP needs a readable JPEG photo. Retake the photo and try again."
        case .imageTooLarge: return "This photo exceeds the NSP upload size limit. Choose a smaller photo."
        case .unauthorized: return "NSP rejected the scan key. Check the key in Settings."
        case .forbidden: return "NSP denied access. Check Beta Supporter status and the key restrictions in your NSP account."
        case .inactiveBeta: return "Link an active Beta Supporter account to New Scan Plus."
        case .restrictedNetwork: return "This NSP key does not allow the current network’s IP address. Check the key’s IP allowlist."
        case .restrictedOrigin: return "This NSP key restricts web origins. Use a key that allows native iPhone requests."
        case .restrictedGame: return "This NSP key does not allow the selected game."
        case .restrictedCardCount: return "The card count exceeds the limit for this NSP key."
        case .rateLimited(let seconds):
            if let seconds { return "NSP reached a request limit. Try again in \(seconds) \(seconds == 1 ? "second" : "seconds")." }
            return "NSP reached a request limit. Try again later."
        case .invalidResponse: return "NSP returned an unexpected response."
        case .responseTooLarge: return "The NSP response exceeded the app’s size limit."
        case .connectionFailed: return "Could not connect to NSP. Check your connection."
        case .httpStatus(let status): return "NSP could not complete the request (HTTP \(status))."
        }
    }
}

struct NSPClient: Sendable {
    typealias Loader = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private let load: Loader
    private static let baseURL = URL(string: "https://newscanplus.com/api/v1")!
    private static let maximumUploadBytes = 15_000_000
    private static let maximumResponseBytes = 2 * 1_024 * 1_024
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 45
        return URLSession(configuration: config, delegate: NSPTransportDelegate(), delegateQueue: nil)
    }()

    init() { load = { try await Self.fetch($0) } }
    init(load: @escaping Loader) { self.load = load }

    // The vendor does not publish a key prefix or length. Accept opaque, header-safe tokens.
    static func validKey(_ key: String) -> Bool {
        (1...4096).contains(key.utf8.count) && key.utf8.allSatisfy { (33...126).contains($0) }
    }

    func me(key: String) async throws -> NSPUsage {
        try await send(makeRequest(key: key, endpoint: "me")).usage
    }

    func scan(key: String, jpeg: Data, game: String, maxCards: Int) async throws -> NSPScanReply {
        var request = try makeRequest(key: key, endpoint: "scans")
        guard NSPCatalog.pack(key: game) != nil else { throw NSPClientError.invalidGame }
        guard (1...20).contains(maxCards) else { throw NSPClientError.invalidCardCount }
        guard jpeg.count <= Self.maximumUploadBytes else { throw NSPClientError.imageTooLarge }
        guard jpeg.count >= 4, jpeg.starts(with: [0xff, 0xd8]), jpeg.suffix(2).elementsEqual([0xff, 0xd9]) else {
            throw NSPClientError.invalidImage
        }
        try Task.checkCancellation()
        let boundary = "NSP-" + UUID().uuidString
        var body = Data()
        for (field, value) in [("game", game), ("source", "phone"), ("max_cards", String(maxCards)), ("k", "5")] {
            body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field)\"\r\n\r\n\(value)\r\n".utf8)
        }
        body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"image\"; filename=\"card.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n".utf8)
        let closing = "\r\n--\(boundary)--\r\n"
        // The provider’s 15 MB limit does not specify whether it includes multipart framing.
        guard body.count + jpeg.count + closing.utf8.count <= Self.maximumUploadBytes else { throw NSPClientError.imageTooLarge }
        body.append(jpeg)
        body.append(contentsOf: closing.utf8)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return try await send(request)
    }

    private func makeRequest(key: String, endpoint: String) throws -> URLRequest {
        guard Self.validKey(key) else { throw NSPClientError.invalidKey }
        var request = URLRequest(url: Self.baseURL.appendingPathComponent(endpoint), cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(key, forHTTPHeaderField: "X-Api-Key")
        return request
    }

    private func send(_ request: URLRequest) async throws -> NSPScanReply {
        try Task.checkCancellation()
        let data: Data, response: HTTPURLResponse
        do { (data, response) = try await load(request) }
        catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch let error as NSPClientError { throw error }
        catch { try Task.checkCancellation(); throw NSPClientError.connectionFailed }
        try Task.checkCancellation()
        guard response.url == request.url else { throw NSPClientError.invalidResponse }
        guard response.statusCode == 200 else { throw Self.failure(response, data: data) }
        guard data.count <= Self.maximumResponseBytes else { throw NSPClientError.responseTooLarge }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], !object.isEmpty else {
            throw NSPClientError.invalidResponse
        }
        if let ok = object["ok"] as? NSNumber, CFGetTypeID(ok) == CFBooleanGetTypeID(), !ok.boolValue {
            throw NSPClientError.invalidResponse
        }
        if let code = object["error"] as? String, !code.isEmpty { throw NSPClientError.invalidResponse }
        // Only these four header counts have documented semantics. /me's JSON layout is unpublished.
        let usage = NSPUsage(minuteLimit: Self.integerHeader("X-RateLimit-Limit", response),
                             minuteRemaining: Self.integerHeader("X-RateLimit-Remaining", response),
                             dailyLimit: Self.integerHeader("X-DailyLimit-Limit", response),
                             dailyRemaining: Self.integerHeader("X-DailyLimit-Remaining", response))
        return NSPScanReply(data: data, usage: usage)
    }

    private static func integerHeader(_ field: String, _ response: HTTPURLResponse) -> Int? {
        guard let text = response.value(forHTTPHeaderField: field),
              (1...10).contains(text.utf8.count), text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(text)
    }

    private static func retryAfter(_ response: HTTPURLResponse) -> Int? {
        if let seconds = integerHeader("Retry-After", response) { return seconds }
        guard let value = response.value(forHTTPHeaderField: "Retry-After"), value.utf8.count == 29 else { return nil }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let date = format.date(from: value), format.string(from: date) == value else { return nil }
        return max(0, Int(ceil(date.timeIntervalSinceNow)))
    }

    private static func failure(_ response: HTTPURLResponse, data: Data) -> NSPClientError {
        func code() -> String? {
            guard data.count <= maximumErrorBytes,
                  let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return envelope["error"] as? String
        }
        switch response.statusCode {
        case 400:
            switch code() {
            case "bad_game": return .invalidGame
            case "missing_image": return .invalidImage
            default: return .httpStatus(400)
            }
        case 401: return .unauthorized
        case 403:
            switch code() {
            case "beta_inactive": return .inactiveBeta
            case "ip_not_allowed": return .restrictedNetwork
            case "origin_not_allowed": return .restrictedOrigin
            case "game_not_allowed": return .restrictedGame
            case "max_cards_exceeded": return .restrictedCardCount
            default: return .forbidden
            }
        case 413: return .imageTooLarge
        case 422: return .invalidImage
        case 429: return .rateLimited(retryAfter: retryAfter(response))
        default: return (100...599).contains(response.statusCode) ? .httpStatus(response.statusCode) : .invalidResponse
        }
    }

    private static let maximumErrorBytes = 8 * 1024

    private static func fetch(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw NSPClientError.invalidResponse }
        let success = http.statusCode == 200
        let limit = success ? maximumResponseBytes : maximumErrorBytes
        if http.expectedContentLength > Int64(limit) {
            if success { throw NSPClientError.responseTooLarge }
            return (Data(), http)
        }
        var data = Data()
        if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
        for try await byte in bytes {
            guard data.count < limit else {
                if success { throw NSPClientError.responseTooLarge }
                return (Data(), http)
            }
            data.append(byte)
        }
        return (data, http)
    }
}

private final class NSPTransportDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let isServerTrust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        completionHandler(isServerTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
}
