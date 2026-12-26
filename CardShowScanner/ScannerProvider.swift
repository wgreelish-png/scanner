import Foundation
import WebKit

@MainActor protocol ScannerProvider {
    var label: String { get }
    var results: AsyncStream<ScanResult> { get }
    func start(game: String)
    func stop()
    func suspendForManualSearch()
    func resumeAfterManualSearch()
    func clearCache() async throws
}

extension ScannerProvider {
    func suspendForManualSearch() {}
    func resumeAfterManualSearch() {}
}

@MainActor final class MockScannerProvider: ScannerProvider {
    let label = "MOCK SCANNER • No camera or live prices"
    private(set) var results: AsyncStream<ScanResult>
    private var continuation: AsyncStream<ScanResult>.Continuation
    private var task: Task<Void, Never>?
    init() {
        let pair = AsyncStream<ScanResult>.makeStream(bufferingPolicy: .bufferingNewest(1))
        results = pair.stream; continuation = pair.continuation
    }
    static func samples(game: String, index: Int) -> [CardCandidate] {
        let names: [String]
        switch game {
        case "Magic: The Gathering": names = ["Lightning Bolt", "Counterspell", "Sol Ring", "Opt", "Island"]
        case "Yu-Gi-Oh!": names = ["Dark Magician", "Blue-Eyes White Dragon", "Kuriboh", "Celtic Guardian", "Summoned Skull"]
        case "Pokémon": names = ["Glass Trumpet", "Pikachu", "Charizard", "Eevee", "Squirtle"]
        default: names = ["Sample Card 1", "Sample Card 2", "Sample Card 3", "Sample Card 4", "Sample Card 5"]
        }
        return (0..<5).map { offset in
            let n = (index + offset) % names.count
            return CardCandidate(identity: CardIdentity(game: game, productID: "mock:\(game):\(n)", printing: "Normal"),
                name: names[n], set: "Demo Set", number: "\(n + 1)/142",
                marketPrice: n == 3 ? nil : Decimal(n + 1) * Decimal(string: "1.25")!,
                confidence: offset == 0 ? (index % 3 == 0 ? 96 : (index % 3 == 1 ? 62 : 35)) : Double(60 - offset * 8),
                printings: ["Normal", "Holofoil", "Reverse Holofoil"])
        }
    }
    func start(game: String) {
        stop()
        let pair = AsyncStream<ScanResult>.makeStream(bufferingPolicy: .bufferingNewest(1))
        results = pair.stream; continuation = pair.continuation
        task = Task { [weak self] in
            var index = 0
            while !Task.isCancelled {
                guard let self else { return }
                let id = UUID()
                let cards = Self.samples(game: game, index: index)
                self.continuation.yield(ScanResult(id: id, candidates: cards, accepted: index % 3 == 0, same: false))
                for _ in 0..<3 {
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled else { return }
                    self.continuation.yield(ScanResult(id: id, candidates: cards, accepted: index % 3 == 0, same: true))
                }
                index = (index + 1) % 6 // Wraps to exercise intentional duplicate inventory.
            }
        }
    }
    func stop() { task?.cancel(); task = nil; continuation.finish() }
    func clearCache() async throws { /* Synthetic results have no disk cache. */ }
}

struct MarketQuote: Equatable, Sendable {
    var marketPrice: Decimal?
    var skuID: String?
}

struct MarketPriceContext: Equatable, Sendable {
    var lowPrice: Decimal? = nil
    var highPrice: Decimal? = nil
    var listingCount: Int? = nil
}

struct MarketDetails: Sendable {
    var quote: MarketQuote?
    var printings: [String] = []
    var printingsByProduct: [String: [String]] = [:]
    var metadata: MarketPriceMetadata? = nil
    var context: MarketPriceContext? = nil
    var pricedLanguages: [String] = []

    static func languageName(_ value: String) -> String? {
        let names = ["EN": "English", "JP": "Japanese", "FR": "French", "DE": "German", "IT": "Italian", "ES": "Spanish",
                     "PT": "Portuguese", "RU": "Russian", "KO": "Korean", "CS": "Simplified Chinese", "CT": "Traditional Chinese"]
        let input = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return names[input.uppercased()] ?? names.values.first { $0.caseInsensitiveCompare(input) == .orderedSame }
    }

    static func hasPrice(_ value: Decimal?) -> Bool {
        guard let value else { return false }
        return !value.isNaN && value >= 0 && NSDecimalNumber(decimal: value).doubleValue.isFinite
    }

    func availableLanguages(for selectedLanguage: String) -> [String] {
        var available = pricedLanguages.compactMap(Self.languageName)
        if Self.hasPrice(quote?.marketPrice), let selected = Self.languageName(selectedLanguage) { available.append(selected) }
        return Array(Set(available)).sorted()
    }
}

protocol MarketPricing: Sendable {
    func prepare() async
    func quote(for card: CardCandidate) async throws -> MarketQuote?
    func quote(for card: CardCandidate, candidates: [CardCandidate]) async throws -> MarketQuote?
    func details(for card: CardCandidate, candidates: [CardCandidate], forceRefresh: Bool) async throws -> MarketDetails
}

extension MarketPricing {
    func prepare() async {}
    func quote(for card: CardCandidate, candidates: [CardCandidate]) async throws -> MarketQuote? { try await quote(for: card) }
    func details(for card: CardCandidate, candidates: [CardCandidate], forceRefresh: Bool) async throws -> MarketDetails {
        MarketDetails(quote: try await quote(for: card, candidates: candidates))
    }
    func details(for card: CardCandidate, candidates: [CardCandidate]) async throws -> MarketDetails {
        try await details(for: card, candidates: candidates, forceRefresh: false)
    }
}

enum MarketPricingFailure: LocalizedError, Equatable {
    case accessRejected(Int), publicPageUnavailable
    var errorDescription: String? {
        switch self {
        case .accessRejected(let status): return "TCGTracking rejected this price request (\(status)). Connect TCGTracking or retry Market Price. You can still save this card unpriced."
        case .publicPageUnavailable: return "TCGTracking Quick Scan could not open for pricing. Retry when your connection is available. You can still save this card unpriced."
        }
    }
}

/// Public-page navigation is intentionally query-free: linked-session URLs can
/// automatically start the website camera/database, which pricing never needs.
struct PublicPricingPagePolicy {
    static let page = URL(string: "https://tcgtracking.com/newscanplus/quick")!
    static let contentRules = #"[{"trigger":{"url-filter":".*/vendor/opencv[^/]*\\.js.*"},"action":{"type":"block"}}]"#
    static func allows(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme == "https" && url.host == "tcgtracking.com" && (url.port == nil || url.port == 443) &&
            url.user == nil && url.password == nil && url.query == nil &&
            (url.path == page.path || url.path == page.path + "/")
    }
    static func safeReason(_ value: String?) -> String {
        let allowed: Set<String> = ["none", "origin_rejected", "referrer_rejected", "csrf_rejected", "token_rejected",
            "public_scope_required", "authentication_required", "unauthorized", "rate_limited", "validation_error", "unknown_http_error"]
        guard let value, allowed.contains(value) else { return "unknown_http_error" }
        return value
    }
}

/// Uses the same real first-party browser context as the public Quick Scan page.
/// The recognition camera/engine continue to run separately from bundled local assets.
@MainActor final class PublicMarketBrowser: NSObject, WKNavigationDelegate, WKUIDelegate {
    static var shared: PublicMarketBrowser { InventoryProfiles.shared.resources.publicMarket }
    private static let page = PublicPricingPagePolicy.page
    private let webView: WKWebView
    private var ready = false
    private var startup: Task<Void, Error>?
    private var startupID = UUID()
    private var pendingLoad: CheckedContinuation<Void, Error>?
    private var navigation: WKNavigation?
    private var watchdog: Task<Void, Never>?
    private var contentRulesInstalled = false
    var websiteDataStore: WKWebsiteDataStore { webView.configuration.websiteDataStore }

    init(website: WKWebsiteDataStore) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = website
        // Preserve the public site's ordinary initialization and page-world fetch.
        // Media capture is denied below; no-query navigation never starts its pack.
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self; webView.uiDelegate = self
        #if DEBUG
        webView.isInspectable = true
        #endif
    }
    private static func permitted(_ url: URL?) -> Bool { PublicPricingPagePolicy.allows(url) }
    private func installContentRules() async throws {
        guard !contentRulesInstalled else { return }
        // mobile.js eagerly creates a backend, even though this view never scans.
        // Block only the redundant vendor runtime; its normal initialization has
        // a rejected-backend handler and its public catalog request is unaffected.
        let encoded = PublicPricingPagePolicy.contentRules
        let list: WKContentRuleList = try await withCheckedThrowingContinuation { continuation in
            WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "PublicPricing.NoRecognition.v1", encodedContentRuleList: encoded) { list, error in
                if let error { continuation.resume(throwing: error) }
                else if let list { continuation.resume(returning: list) }
                else { continuation.resume(throwing: MarketPricingFailure.publicPageUnavailable) }
            }
        }
        guard !contentRulesInstalled else { return }
        webView.configuration.userContentController.add(list)
        contentRulesInstalled = true
    }
    func prepare() async throws {
        try Task.checkCancellation()
        if ready && Self.permitted(webView.url) { return }
        if let startup {
            let id = startupID
            try await startup.value
            try Task.checkCancellation()
            guard startupID == id, ready else { throw CancellationError() }
            return
        }
        let id = UUID(); startupID = id
        let task = Task { @MainActor in
            try await installContentRules()
            try Task.checkCancellation()
            guard startupID == id else { throw CancellationError() }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                pendingLoad = continuation
                var request = URLRequest(url: Self.page)
                request.timeoutInterval = 12
                navigation = webView.load(request)
                guard navigation != nil else { finishLoad(MarketPricingFailure.publicPageUnavailable); return }
                DiagnosticLog.shared.record("pricing.page_loading")
                watchdog = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(12)) } catch { return }
                    guard let self, self.startupID == id, self.pendingLoad != nil else { return }
                    self.finishLoad(URLError(.timedOut)); self.webView.stopLoading()
                }
            }
        }
        startup = task
        do {
            try await task.value
            try Task.checkCancellation()
            guard startupID == id else { throw CancellationError() }
            startup = nil
        }
        catch { if startupID == id { startup = nil }; throw error }
    }
    func connectionDidChange() {
        // A visible first-party website may have established or refreshed its
        // session. Discard this document, never its persistent website data.
        ready = false
        startupID = UUID()
        startup?.cancel(); startup = nil
        let continuation = pendingLoad
        pendingLoad = nil; navigation = nil
        watchdog?.cancel(); watchdog = nil
        webView.stopLoading()
        continuation?.resume(throwing: CancellationError())
    }
    private func finishLoad(_ error: Error? = nil, navigation completed: WKNavigation? = nil) {
        if let completed, completed !== navigation { return }
        guard let continuation = pendingLoad else { return }
        pendingLoad = nil; navigation = nil; watchdog?.cancel(); watchdog = nil
        ready = error == nil
        if let error { continuation.resume(throwing: error) }
        else { DiagnosticLog.shared.record("pricing.page_ready", ["phase": "page", "reason": "document_complete"]); continuation.resume() }
    }
    func detail(refs: [String]) async throws -> (status: Int, data: Data) {
        try await prepare(); try Task.checkCancellation()
        let id = startupID
        guard ready, Self.permitted(webView.url),
              let resource = Bundle.main.url(forResource: "PricingRequest", withExtension: "js") else { throw MarketPricingFailure.publicPageUnavailable }
        let script = try String(contentsOf: resource, encoding: .utf8)
        let result = try await webView.callAsyncJavaScript(script, arguments: ["refs": refs], in: nil, contentWorld: .page)
        try Task.checkCancellation()
        guard startupID == id, ready else { throw CancellationError() }
        guard let reply = result as? [String: Any], let status = reply["status"] as? Int, (100...599).contains(status),
              let body = reply["body"] as? String, let data = body.data(using: .utf8), data.count <= 2_000_000 else { throw URLError(.cannotParseResponse) }
        let reason = PublicPricingPagePolicy.safeReason(reply["serverReason"] as? String)
        DiagnosticLog.shared.record("pricing.response_context", ["phase": "page", "reason": reason, "code": String(status), "provider": "public_page"])
        return (status, data)
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard action.targetFrame?.isMainFrame == true, Self.permitted(action.request.url) else {
            if action.targetFrame?.isMainFrame == true { finishLoad(MarketPricingFailure.publicPageUnavailable) }
            decisionHandler(.cancel); return
        }
        decisionHandler(.allow)
    }
    func webView(_ webView: WKWebView, didFinish completed: WKNavigation!) {
        finishLoad(Self.permitted(webView.url) ? nil : MarketPricingFailure.publicPageUnavailable, navigation: completed)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation completed: WKNavigation!, withError error: Error) { finishLoad(error, navigation: completed) }
    func webView(_ webView: WKWebView, didFail completed: WKNavigation!, withError error: Error) { finishLoad(error, navigation: completed) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false; finishLoad(MarketPricingFailure.publicPageUnavailable)
        DiagnosticLog.shared.record("pricing.page_terminated")
    }
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
}

/// Online catalog details expose quotes by exact language and condition.
struct OnlineMarketPricing: MarketPricing {
    typealias DetailLoader = @Sendable ([String]) async throws -> (status: Int, data: Data)
    private let cache = MarketDetailCache()
    private let load: DetailLoader
    init(load: @escaping DetailLoader = { try await PublicMarketBrowser.shared.detail(refs: $0) }) {
        self.load = load
    }
    @MainActor static func connectionDidChange() { InventoryProfiles.shared.resources.invalidatePricingPage() }
    func prepare() async {
        do { try await PublicMarketBrowser.shared.prepare() }
        catch { await MainActor.run { DiagnosticLog.shared.failure("pricing.page_warmup_failed", error) } }
    }
    static func validate(status: Int) throws {
        if status == 401 || status == 403 { throw MarketPricingFailure.accessRejected(status) }
        guard status == 200 else { throw URLError(.badServerResponse) }
    }
    static func references(for card: CardCandidate, candidates: [CardCandidate]) -> [String] {
        func valid(_ ref: String) -> Bool { ref.range(of: #"^(p|t|ts|u):[0-9]{1,12}$"#, options: .regularExpression) != nil }
        guard valid(card.identity.productID) else { return [] }
        var seen: Set<String> = []
        var refs = candidates.map { $0.identity.productID }.filter { valid($0) && seen.insert($0).inserted }
        if !refs.contains(card.identity.productID) { refs.insert(card.identity.productID, at: 0) }
        // Preserve the real recognition ordering, while never dropping the selected
        // card if a caller supplies an oversized candidate list.
        if let index = refs.firstIndex(of: card.identity.productID), index >= 5 { refs.remove(at: index); refs.insert(card.identity.productID, at: 0) }
        return Array(refs.prefix(5))
    }
    func quote(for card: CardCandidate) async throws -> MarketQuote? { try await quote(for: card, candidates: [card]) }
    func quote(for card: CardCandidate, candidates: [CardCandidate]) async throws -> MarketQuote? {
        try await details(for: card, candidates: candidates).quote
    }
    func details(for card: CardCandidate, candidates: [CardCandidate], forceRefresh: Bool) async throws -> MarketDetails {
        let refs = Self.references(for: card, candidates: candidates)
        guard !refs.isEmpty else { return MarketDetails(quote: nil) }
        if !forceRefresh, let data = await cache.data(for: refs) {
            return try Self.parseDetails(data, for: card)
        }
        if forceRefresh { await cache.remove(for: refs) }
        let response = try await load(refs)
        if response.status != 200 {
            await MainActor.run { DiagnosticLog.shared.record("pricing.http_failed", ["code": String(response.status)]) }
        }
        try Self.validate(status: response.status)
        let details = try Self.parseDetails(response.data, for: card)
        try Task.checkCancellation()
        await cache.store(response.data, for: refs)
        return details
    }
    static func parse(_ data: Data, for card: CardCandidate) throws -> MarketQuote? {
        try parseDetails(data, for: card).quote
    }
    static func parseDetails(_ data: Data, for card: CardCandidate) throws -> MarketDetails {
        let reply = try JSONDecoder().decode(DetailReply.self, from: data)
        let choices = reply.items.mapValues { item in
            var seen: Set<String> = []
            return item.printings.compactMap { $0.key ?? $0.label }
                .filter { !$0.isEmpty && $0.count <= 1000 && seen.insert($0).inserted }
        }
        guard let item = reply.items[card.identity.productID] else { return MarketDetails(quote: nil, printingsByProduct: choices) }
        let printings = choices[card.identity.productID] ?? []
        guard let printing = item.printings.first(where: { $0.label == card.identity.printing || $0.key == card.identity.printing }) else {
            return MarketDetails(quote: nil, printings: printings, printingsByProduct: choices)
        }
        let pricedLanguages = Array(Set((printing.quotes ?? [:]).compactMap { key, quote -> String? in
            let parts = key.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count == 2, String(parts[1]) == card.identity.condition, MarketDetails.hasPrice(quote.market_price) else { return nil }
            guard let language = MarketDetails.languageName(String(parts[0])),
                  MarketDetails.hasPrice(printing.quotes?[language + "|" + card.identity.condition]?.market_price) else { return nil }
            return language
        })).sorted()
        guard let quote = printing.quotes?[card.identity.language + "|" + card.identity.condition] else {
            return MarketDetails(quote: nil, printings: printings, printingsByProduct: choices, pricedLanguages: pricedLanguages)
        }
        let value = quote.market_price
        guard value.map({ !$0.isNaN && $0 >= 0 }) ?? true else {
            return MarketDetails(quote: nil, printings: printings, printingsByProduct: choices, pricedLanguages: pricedLanguages)
        }
        return MarketDetails(quote: MarketQuote(marketPrice: value, skuID: quote.sku_id?.value), printings: printings,
            printingsByProduct: choices, pricedLanguages: pricedLanguages)
    }
    private struct DetailReply: Decodable { var items: [String: Detail] }
    private struct Detail: Decodable { var printings: [Printing] }
    private struct Printing: Decodable {
        var key: String?; var label: String?; var quotes: [String: Quote]?
    }
    private struct Quote: Decodable { var market_price: Decimal?; var sku_id: SKU? }
    private struct SKU: Decodable {
        var value: String
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let s = try? c.decode(String.self) { value = s }
            else { value = String(try c.decode(Int64.self)) }
            guard value.range(of: #"^[0-9]{1,20}$"#, options: .regularExpression) != nil else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "Invalid SKU")
            }
        }
    }
}

/// A brief in-memory reuse of a successful catalog response, including all its
/// condition quotes. No prices are written to disk or estimated from Near Mint.
private actor MarketDetailCache {
    private struct Entry { var data: Data; var expires: Date }
    private var entries: [[String]: Entry] = [:]
    func remove(for refs: [String]) { entries[refs] = nil }
    func data(for refs: [String]) -> Data? {
        guard let entry = entries[refs], entry.expires > .now else { entries[refs] = nil; return nil }
        return entry.data
    }
    func store(_ data: Data, for refs: [String]) {
        entries = entries.filter { $0.value.expires > .now }
        if entries.count >= 4, let oldest = entries.min(by: { $0.value.expires < $1.value.expires })?.key { entries[oldest] = nil }
        entries[refs] = Entry(data: data, expires: .now.addingTimeInterval(60))
    }
}
