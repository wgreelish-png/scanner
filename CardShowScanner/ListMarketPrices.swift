import Foundation
import Observation

protocol ListMarketPricing: Sendable {
    func listQuotes(for cards: [CardCandidate], forceRefresh: Bool,
                    receive: @Sendable ([CardIdentity: MarketDetails]) async -> Void) async throws
}

extension OpenAPIMarketPricing: ListMarketPricing {}

/// A deal uses the market prices visible when the seller opened checkout.
/// Saved rows, including their original prices, remain the source of truth for edits and undo.
struct ListMarketSnapshot: Equatable, Sendable {
    struct Row: Equatable, Sendable {
        let original: CardCandidate
        let price: Decimal?
        let metadata: MarketPriceMetadata?
    }
    let rows: [UUID: Row]

    func applying(to rowID: UUID, card: CardCandidate) -> CardCandidate {
        guard let row = rows[rowID], row.original == card else { return card }
        var result = card
        result.marketPrice = row.price
        result.marketPriceMetadata = row.metadata
        return result
    }
}

struct ListMarketValue: Equatable {
    let price: Decimal?
    let metadata: MarketPriceMetadata?
    let isFallback: Bool

    func subtotal(_ quantity: Int) -> Decimal? { price.map { $0 * Decimal(quantity) } }

    func label(quantity: Int) -> String {
        guard let price, let total = subtotal(quantity) else { return "Market unavailable" }
        let source = isFallback ? (metadata == nil ? "saved" : "last known") : "market"
        return quantity == 1 ? "\(price.money) \(source)" : "\(price.money) \(source) each · \(total.money) total"
    }
}

struct ListMarketTotal {
    var quantity = 0
    var unpriced = 0
    var fallback = 0
    var value: Decimal = 0

    mutating func add(_ quote: ListMarketValue, quantity count: Int) {
        quantity += count
        guard let subtotal = quote.subtotal(count) else { unpriced += count; return }
        value += subtotal
        if quote.isFallback { fallback += count }
    }

    static func cardCount(_ count: Int) -> String {
        "\(count.formatted()) \(count == 1 ? "card" : "cards")"
    }

    var sourceTitle: String {
        if quantity > 0, unpriced == quantity { return "Market value" }
        if unpriced > 0 { return "Known market value" }
        if fallback > 0, fallback == quantity { return "Saved market value" }
        return "Market value"
    }

    var amount: String { quantity > 0 && unpriced == quantity ? "Unavailable" : value.money }
    var label: String {
        if quantity > 0 && unpriced == quantity { return "Market unavailable" }
        return value.money + (unpriced > 0 ? " known market" : " market")
    }
    var listLabel: String {
        guard fallback > 0 else { return label }
        return label + " · \(fallback) saved"
    }
    var note: String? {
        if fallback > 0 && unpriced > 0 { return "\(fallback) saved · \(unpriced) unpriced" }
        if fallback == 1 && quantity == 1 { return "Using the saved price on this iPhone." }
        if fallback > 0 { return "Using saved prices for \(fallback) of \(quantity) cards" }
        if unpriced == 1 && quantity == 1 { return "1 card unpriced" }
        if unpriced > 0 { return "\(unpriced) of \(quantity) cards unpriced" }
        return nil
    }
}

/// Public quotes only. No list IDs, names, quantities, payments or seller details.
private struct ListQuote: Codable, Equatable, Sendable {
    let price: Decimal?
    let metadata: MarketPriceMetadata

    func isFresh(at date: Date) -> Bool {
        let age = date.timeIntervalSince(metadata.fetchedAt)
        return age >= 0 && age < 24 * 60 * 60 && metadata.isOffline != true
    }
}

/// A small price index keeps the last market values available after the four full
/// Open API set bodies rotate out of cache. Disk work stays off the UI thread.
private actor ListQuoteDisk {
    let url: URL
    init(url: URL) { self.url = url }
    private static let limit = 10_000
    private static let maximumBytes = 6 * 1024 * 1024

    func read() -> [CardIdentity: ListQuote] {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Self.maximumBytes,
              let data = try? Data(contentsOf: url), data.count <= Self.maximumBytes,
              let cache = try? JSONDecoder().decode([CardIdentity: ListQuote].self, from: data),
              cache.count <= Self.limit else { return [:] }
        return cache
    }

    func write(_ prices: [CardIdentity: ListQuote]) {
        let recent = prices.count <= Self.limit ? prices : Dictionary(uniqueKeysWithValues:
            prices.sorted { $0.value.metadata.fetchedAt > $1.value.metadata.fetchedAt }.prefix(Self.limit).map { ($0.key, $0.value) })
        guard let data = try? JSONEncoder().encode(recent), data.count <= Self.maximumBytes else { return }
        try? data.write(to: url, options: .atomic)
    }
}

@MainActor @Observable final class ListMarketPrices {
    static let shared = ListMarketPrices(cacheURL: URL.cachesDirectory.appendingPathComponent("ListMarketQuotes-v1.json"))
    private var quotes: [CardIdentity: ListQuote] = [:]
    private let pricing: any ListMarketPricing
    private let now: @Sendable () -> Date
    private let disk: ListQuoteDisk?
    @ObservationIgnored private var restored = false
    @ObservationIgnored private var pendingWrite: Task<Void, Never>?
    private var refreshing = 0
    var isRefreshing: Bool { refreshing > 0 }

    init(pricing: any ListMarketPricing = OpenAPIMarketPricing.shared, cacheURL: URL? = nil,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.pricing = pricing
        self.disk = cacheURL.map { ListQuoteDisk(url: $0) }
        self.now = now
    }

    func value(for card: CardCandidate) -> ListMarketValue {
        let saved = MarketDetails.hasPrice(card.marketPrice) ? card.marketPrice : nil
        let metadata = card.marketPriceMetadata
        let date = now()
        if card.requiresPrintingSelection != true, let quote = quotes[card.identity],
           metadata?.source != .openAPI || quote.metadata.fetchedAt >= (metadata?.fetchedAt ?? .distantPast) {
            return ListMarketValue(price: quote.price, metadata: quote.metadata, isFallback: !quote.isFresh(at: date))
        }
        let current = metadata.map { $0.source == .openAPI && ListQuote(price: saved, metadata: $0).isFresh(at: date) } ?? false
        return ListMarketValue(price: saved, metadata: metadata, isFallback: !current)
    }

    func total(for rows: [InventoryCard]) -> ListMarketTotal {
        rows.reduce(into: ListMarketTotal()) { $0.add(value(for: $1.snapshot), quantity: $1.quantity) }
    }

    func offers(for list: CardList, rates: OfferRates) -> OfferTotals {
        let lines = list.cards.map { $0.offerLine(at: value(for: $0.snapshot).price) }
        return OfferCalculator.calculate(lines, rates: rates)
    }

    func snapshot(for list: CardList) -> ListMarketSnapshot {
        var rows: [UUID: ListMarketSnapshot.Row] = [:]
        for row in list.cards {
            let card = row.snapshot, quote = value(for: card)
            rows[row.id] = .init(original: card, price: quote.price, metadata: quote.metadata)
        }
        return ListMarketSnapshot(rows: rows)
    }

    /// Research, including a manual refresh, publishes the exact variant it checked.
    func received(_ details: MarketDetails, for card: CardCandidate) async {
        guard card.requiresPrintingSelection != true else { return }
        await restore()
        var variants = [card.identity: details]
        // Research can start with a product-only identity. Also serve its
        // verified SKU to saved copies with the same exact selection.
        if let sku = details.quote?.skuID, card.identity.skuID == nil || card.identity.skuID == sku {
            var selected = card.identity
            selected.skuID = sku
            variants[selected] = details
            selected.skuID = nil
            variants[selected] = details
        }
        publish(variants)
    }

    func refresh(_ cards: [CardCandidate], force: Bool = false) async {
        guard !cards.isEmpty, !Task.isCancelled else { return }
        await restore()
        let date = now()
        var seen = Set<CardIdentity>()
        let targets = cards.filter {
            $0.requiresPrintingSelection != true && seen.insert($0.identity).inserted &&
                (force || quotes[$0.identity]?.isFresh(at: date) != true)
        }
        guard !targets.isEmpty, !Task.isCancelled else { return }
        refreshing += 1
        defer { refreshing -= 1 }
        do {
            try await pricing.listQuotes(for: targets, forceRefresh: force) { [weak self] batch in
                guard !Task.isCancelled else { return }
                await self?.publish(batch)
            }
        } catch {
            // A canceled or unavailable lookup leaves the last usable value visible.
            if !Task.isCancelled && !(error is CancellationError) {
                DiagnosticLog.shared.record("list.market_failed", ServiceDiagnosticFields.failure(error))
            }
        }
    }

    private func publish(_ details: [CardIdentity: MarketDetails]) {
        guard !Task.isCancelled else { return }
        var changed = false
        for (identity, result) in details {
            // A verified set can report no price or no unique SKU. A failed
            // request never reaches here and cannot clear a good price.
            guard let metadata = result.metadata, metadata.source == .openAPI, metadata.fetchedAt <= now() else { continue }
            if let quote = result.quote {
                guard identity.skuID == nil || identity.skuID == quote.skuID,
                      quote.marketPrice == nil || MarketDetails.hasPrice(quote.marketPrice) else { continue }
            }
            let entry = ListQuote(price: result.quote?.marketPrice, metadata: metadata)
            if let previous = quotes[identity], previous.metadata.fetchedAt > metadata.fetchedAt || previous == entry { continue }
            quotes[identity] = entry
            changed = true
        }
        guard changed, let disk else { return }
        pendingWrite?.cancel()
        pendingWrite = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard let self else { return }
            await disk.write(self.quotes)
        }
    }

    func finishCaching() async { await pendingWrite?.value }

    func restore() async {
        guard !restored, let disk else { return }
        let saved = await disk.read()
        guard !restored else { return }
        restored = true
        quotes = saved.filter { _, entry in
            entry.metadata.source == .openAPI && entry.metadata.fetchedAt <= now() &&
                (entry.price == nil || MarketDetails.hasPrice(entry.price))
        }
    }
}
