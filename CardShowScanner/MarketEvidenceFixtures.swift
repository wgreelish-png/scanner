#if DEBUG
import SwiftUI

/// Explicit UI-test destinations. Synthetic responses never replace a live
/// provider and are excluded from Release builds.
struct MarketEvidenceFixtureScreen: View {
    let research: Bool

    var body: some View {
        NavigationStack {
            List {
                if research {
                    if let details = try? EvidenceFixtureData.research(),
                       let grade = details.product.variants["EN:Holofoil"]?.grades.first {
                        ResearchEvidenceView(grade: grade)
                    }
                } else {
                    MarketEvidenceView(publicDetails: EvidenceFixtureData.publicDetails,
                        activity: try? EvidenceFixtureData.activity(), publicLoading: false, activityLoading: false)
                }
            }.navigationTitle(research ? "Research & Demand" : "Market Details")
        }
    }
}

/// Combined-page checks use explicit synthetic providers and never touch a
/// production account, list or API. Historical chart fixtures remain separate.
struct CombinedResearchFixtureScreen: View {
    var body: some View {
        NavigationStack {
            CardResearchView(card: EvidenceFixtureData.card, grader: "PSA", grade: "9",
                publicPricing: EvidenceFixturePricing(), opportunities: EvidenceFixtureOpportunities(),
                research: EvidenceFixtureResearch())
        }
    }
}

private enum EvidenceFixtureData {
    static var card: CardCandidate {
        CardCandidate(identity: CardIdentity(game: "Pokémon", productID: "p:42", skuID: "100",
                                            printing: "Holofoil", language: "English", condition: "Near Mint"),
                      name: "Synthetic evidence fixture", set: "Synthetic test set", number: "42",
                      marketPrice: 7, confidence: 100, printings: ["Holofoil"])
    }

    static func utcDay(offset: Int) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: Date()))!
        let formatter = DateFormatter()
        formatter.calendar = calendar; formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    static var timestamp: String { ISO8601DateFormatter().string(from: Date()) }

    static var publicDetails: MarketDetails {
        MarketDetails(quote: MarketQuote(marketPrice: Decimal(string: "12.50"), skuID: "100"),
            metadata: MarketPriceMetadata(source: .openAPI, updatedAt: Date(), fetchedAt: Date(), isCached: true),
            context: MarketPriceContext(lowPrice: 10, highPrice: 15, listingCount: 5))
    }

    static func activity(for selected: CardCandidate? = nil) throws -> OpportunitiesDetails {
        let card = selected ?? Self.card
        let conditionID = (CatalogOptions.conditions.firstIndex(of: card.identity.condition) ?? 0) + 1
        let skuID = String(conditionID * 100)
        let pricing: [String: Any] = ["market_sku": "12.25", "live_market": "12.75", "listed_low_card": "10.00",
                                      "listed_low_ship": "1.00", "listed_low_total": "11.00", "direct_low_card": "13.00"]
        let benchmarks: [String: Any] = [
            "listed_card": ["ref": "10.00"], "listed_total": ["ref": "11.00"],
            "avg_30d": ["ref": "11.75"], "market_sku": ["ref": "12.25"],
            "market_product": ["ref": NSNull()], "listed_direct": ["ref": "13.00"]
        ]
        let offer: [String: Any] = ["rank": 1, "price": "10.00", "ship_price": "1.00", "landed_price": "11.00",
                                   "seller_name": "Synthetic seller", "seller_qty": 1,
                                   "seller_url": "https://example.com/fixture-seller", "updated_at": timestamp]
        let marketplaces: [String: Any] = ["manapool": NSNull(), "tcgplayer": ["available": true,
            "total_qty_available": 1, "updated_at": timestamp, "listings": [offer]]]
        let windows: [String: Any] = [
            "30d": ["tcg_qty": 12, "mp_qty": 0, "tcg_sold_avg": "11.75", "tcg_market_avg": "11.25"],
            "90d": ["tcg_qty": 30, "mp_qty": 7, "tcg_sold_avg": "10.50", "tcg_market_avg": "10.25"],
            "365d": ["tcg_qty": 120, "mp_qty": NSNull(), "tcg_sold_avg": NSNull(), "tcg_market_avg": "9.25"]
        ]
        let row: [String: Any] = [
            "sku_id": conditionID * 100, "condition_id": conditionID, "condition": card.identity.condition,
            "finish": card.identity.printing, "language": card.identity.language, "pricing": pricing,
            "opportunity": ["is_available": true, "best_source": "tcg", "buy_card": "10.00", "cost_1x": "11.00",
                            "benchmarks": benchmarks],
            "marketplaces": marketplaces,
            "timestamps": ["tcgp_sales_updated_at": timestamp, "tcgp_live_updated_at": timestamp],
            "trends": ["updated_at": timestamp, "windows": windows]
        ]
        let body: [String: Any] = [
            "meta": ["category_id": 3, "group_id": 1430, "generated_at": timestamp],
            "product": ["product_id": 42, "name": "Synthetic evidence fixture", "skus": [skuID: row]]
        ]
        return try OpportunitiesDetails.decode(JSONSerialization.data(withJSONObject: body), for: card,
                                               expectedCategoryID: 3, expectedGroupID: 1430, expectedProductID: 42)
    }

    static func research() throws -> ResearchProductDetails {
        let rows: [[Any]] = [
            [utcDay(offset: -2), 2, "12.00"],
            [utcDay(offset: -1), 0, NSNull()],
            [utcDay(offset: -45), 3, "10.00"],
            [utcDay(offset: -120), 1, "8.00"]
        ]
        let grades: [[String: Any]] = [
            ["grader": "PSA", "grade": "9", "sales": 6, "pop": 100, "confidence": 3,
             "guide_value": "12.50", "market_value": "12.00", "last_sold_at": utcDay(offset: -2),
             "synced_on": utcDay(offset: 0), "daily_history": ["updated_at": timestamp, "series": rows]],
            ["grader": "PSA", "grade": "8", "guide_value": "9.50", "synced_on": utcDay(offset: 0)]
        ]
        let body: [String: Any] = [
            "meta": ["schema_version": "2.0-testing", "status": "in_testing", "category_id": 3,
                     "group_id": 1430, "set_name": "Synthetic test set", "generated_at": timestamp],
            "product": ["product_id": 42, "name": "Synthetic evidence fixture", "variants": [
                "EN:Holofoil": ["language": "EN", "finish": "Holofoil", "updated_at": timestamp, "grades": grades]
            ]]
        ]
        return try ResearchProductDetails.decode(JSONSerialization.data(withJSONObject: body),
                                                 expectedCategoryID: 3, expectedGroupID: 1430, expectedProductID: 42)
    }
}

private struct EvidenceFixturePricing: MarketPricing {
    func quote(for card: CardCandidate) async throws -> MarketQuote? {
        try Task.checkCancellation()
        let conditionID = (CatalogOptions.conditions.firstIndex(of: card.identity.condition) ?? 0) + 1
        return MarketQuote(marketPrice: card.identity.condition == "Lightly Played" ? Decimal(string: "8.50") : Decimal(string: "12.50"),
                           skuID: String(conditionID * 100))
    }
    func details(for card: CardCandidate, candidates: [CardCandidate], forceRefresh: Bool) async throws -> MarketDetails {
        MarketDetails(quote: try await quote(for: card),
                      metadata: MarketPriceMetadata(source: .openAPI, updatedAt: Date(), fetchedAt: Date(), isCached: true),
                      context: MarketPriceContext(lowPrice: 10, highPrice: 15, listingCount: 5))
    }
}

private struct EvidenceFixtureOpportunities: OpportunitiesProviding {
    func opportunities(for card: CardCandidate, forceRefresh: Bool) async throws -> OpportunitiesDetails {
        try Task.checkCancellation()
        return try EvidenceFixtureData.activity(for: card)
    }
}

private struct EvidenceFixtureResearch: ResearchProviding {
    func research(for card: CardCandidate, forceRefresh: Bool) async throws -> ResearchProductDetails {
        try Task.checkCancellation()
        return try EvidenceFixtureData.research()
    }
}
/// Uses a separate, UUID-named real file so the financial UI can exercise a
/// relaunch without reading or replacing the user's actual show budget.
@MainActor struct ShowBudgetFixtureScreen: View {
    @State private var store: ShowBudgetStore
    init(id: UUID) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = support.appendingPathComponent("uitest-budget-" + id.uuidString + ".json")
        let store = ShowBudgetStore(url: url)
        if ProcessInfo.processInfo.arguments.contains("--budget-history-fixture"),
           store.isLoaded, store.book.shows.isEmpty {
            do {
                let today = store.calendar.startOfDay(for: store.currentDate)
                let showID = try store.create(name: "Synthetic budget history", startingCents: 30_000,
                                              startDate: today, endDate: today)
                try store.record(ShowBudgetEntry(kind: .sale, grossReceivedCents: 20_000, feeCents: 1_000,
                                                recordedAt: store.currentDate), showID: showID)
                try store.record(ShowBudgetEntry(kind: .purchase, paidCents: 10_000,
                                                recordedAt: store.currentDate), showID: showID)
            } catch {
                preconditionFailure("Could not prepare isolated budget history fixture: \(error)")
            }
        }
        _store = State(initialValue: store)
    }
    var body: some View {
        NavigationStack { ShowBudgetView(store: store) }
    }
}
#endif
