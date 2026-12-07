import XCTest
@testable import CardShowScanner

@MainActor final class ShowInventorySKUResolverTests: XCTestCase {
    func testExactLookupCoalescesDuplicateLotsAndDoesNotNeedAMarketPrice() async {
        let pricing = SKUFixturePricing(skus: ["Holofoil": "000123", "Normal": "0"])
        let resolver = ShowInventorySKUResolver(pricing: pricing)
        let first = item("p:1", printing: "Holofoil")
        let duplicate = item("p:1", printing: "Holofoil")
        let differentPrinting = item("p:1", printing: "Normal")
        let manual = item("manual:1")
        let untrusted = item("ts:12", sku: "98")
        let rows = [first, duplicate, differentPrinting, manual, untrusted]

        await resolver.resolveMissing(in: rows, currentInventory: { rows })

        let requests = await pricing.requests
        XCTAssertEqual(requests.map(\.printing), ["Holofoil", "Normal"])
        XCTAssertEqual(resolver.skuOverrides(for: rows), [first.id: "123", duplicate.id: "123"])
        XCTAssertEqual(resolver.unresolvedRows(in: rows).map(\.id), [differentPrinting.id, manual.id, untrusted.id])
        XCTAssertNil(first.card.identity.skuID, "Lookup must keep the original inventory cards unchanged")
        XCTAssertEqual(untrusted.card.identity.skuID, "98")
        XCTAssertEqual(resolver.attemptedCount, 3)
        XCTAssertEqual(resolver.resolvedCount, 2)
    }

    func testLookupCanonicalizesOnlyKnownTCGplayerReferencesAndKeepsTheOriginalLotIdentity() async {
        let pricing = SKUFixturePricing(skus: ["Holofoil": "42"])
        let resolver = ShowInventorySKUResolver(pricing: pricing)
        var legacy = item("000321", printing: "Holofoil")
        legacy.card.identity.language = "Japanese"
        legacy.card.identity.condition = "Lightly Played"
        let unsupported = ["t:321", "ts:321", "u:321", "manual:321", "p:321x", "321x", "0", "0000000000321"]
            .map { item($0, printing: "Holofoil") }
        let rows = [legacy] + unsupported

        await resolver.resolveMissing(in: rows, currentInventory: { rows })

        var expected = legacy.card.identity
        expected.productID = "p:321"
        let requests = await pricing.requests
        XCTAssertEqual(requests, [expected])
        XCTAssertEqual(resolver.skuOverrides(for: rows), [legacy.id: "42"])
        XCTAssertEqual(resolver.unresolvedRows(in: rows), unsupported)
        XCTAssertEqual(legacy.card.identity.productID, "000321")

        var changed = legacy
        changed.card.identity.productID = "p:321"
        XCTAssertEqual(resolver.skuOverrides(for: [changed]), [:])
    }

    func testLateAndCancelledLookupsCannotAssignSKUToChangedStock() async throws {
        let pricing = SuspendedSKUFixturePricing()
        let resolver = ShowInventorySKUResolver(pricing: pricing)
        let original = item("p:5")
        var current = [original]
        let pending = Task { await resolver.resolveMissing(in: current, currentInventory: { current }) }
        try await waitForRequest(1, pricing: pricing)
        current[0].card.identity.condition = "Lightly Played"
        await pricing.finish(sku: "123")
        await pending.value

        XCTAssertEqual(resolver.skuOverrides(for: current), [:])
        XCTAssertEqual(resolver.skuOverrides(for: [original]), [:])
        XCTAssertEqual(resolver.unresolvedRows(in: current).map(\.id), [original.id])

        let next = Task { await resolver.resolveMissing(in: current, currentInventory: { current }) }
        try await waitForRequest(2, pricing: pricing)
        resolver.cancel()
        await pricing.finish(sku: "456")
        await next.value
        XCTAssertFalse(resolver.isResolving)
        XCTAssertEqual(resolver.skuOverrides(for: current), [:])
        XCTAssertTrue(resolver.message?.contains("stopped") == true)
    }

    func testDelayedLookupCannotFollowACardBetweenWebsiteInventories() async throws {
        let pricing = SuspendedSKUFixturePricing()
        let first = ShowInventoryLocation.website(835), second = ShowInventoryLocation.website(640)
        let resolver = ShowInventorySKUResolver(pricing: pricing, location: first)
        var original = item("p:510")
        original.changeQuantity(by: -1, in: .topLoaders)
        original.changeQuantity(by: 1, in: first)
        var current = [original]
        let pending = Task { await resolver.resolveMissing(in: current, currentInventory: { current }) }
        try await waitForRequest(1, pricing: pricing)
        current[0].changeQuantity(by: -1, in: first)
        current[0].changeQuantity(by: 1, in: second)
        await pricing.finish(sku: "51001")
        await pending.value

        XCTAssertTrue(resolver.skuOverrides(for: [original]).isEmpty)
        XCTAssertTrue(resolver.skuOverrides(for: current).isEmpty)
        XCTAssertTrue(resolver.unresolvedRows(in: current).isEmpty)
        XCTAssertThrowsError(try resolver.setSKU("51001", for: original, currentInventory: current)) {
            XCTAssertEqual($0 as? ShowInventorySKULookupFailure, .stockChanged)
        }
    }

    func testTemporarySKUsStayWithTheSelectedPhysicalExportEvenForOneSplitLot() throws {
        var split = item("p:511")
        split.quantity = 2
        split.setBinderQuantity(1)
        let binder = ShowInventorySKUResolver(location: .binder)
        let top = ShowInventorySKUResolver(location: .topLoaders)
        let binderPortion = try XCTUnwrap(split.projected(in: .binder))
        let topPortion = try XCTUnwrap(split.projected(in: .topLoaders))
        try binder.setSKU("51101", for: binderPortion, currentInventory: [split])
        XCTAssertEqual(binder.skuOverrides(for: [split]), [split.id: "51101"])
        XCTAssertTrue(binder.skuOverrides(for: [topPortion]).isEmpty)
        XCTAssertTrue(top.skuOverrides(for: [split]).isEmpty)
        XCTAssertThrowsError(try top.setSKU("51101", for: binderPortion, currentInventory: [split])) {
            XCTAssertEqual($0 as? ShowInventorySKULookupFailure, .stockChanged)
        }
        XCTAssertEqual(top.unresolvedRows(in: [split]).map(\.id), [split.id])
        XCTAssertNil(split.card.identity.skuID)
    }

    func testSKUConfirmedDuringLookupRequiresASeparateExplicitExportCorrection() async throws {
        let pricing = SuspendedSKUFixturePricing()
        let resolver = ShowInventorySKUResolver(pricing: pricing)
        let original = item("p:5")
        var current = [original]
        let pending = Task { await resolver.resolveMissing(in: current, currentInventory: { current }) }
        try await waitForRequest(1, pricing: pricing)
        current[0].recountedSKU = "555"
        await pricing.finish(sku: "123")
        await pending.value

        XCTAssertEqual(resolver.skuOverrides(for: current), [:])
        XCTAssertTrue(resolver.unresolvedRows(in: current).isEmpty)
        XCTAssertThrowsError(try resolver.setSKU("123", for: original, currentInventory: current,
            allowSavedSKUReplacement: true)) {
            XCTAssertEqual($0 as? ShowInventorySKULookupFailure, .stockChanged)
        }
        XCTAssertThrowsError(try resolver.setSKU("123", for: current[0], currentInventory: current)) {
            XCTAssertEqual($0 as? ShowInventorySKULookupFailure, .savedSKUExists)
        }
        try resolver.setSKU("123", for: current[0], currentInventory: current, allowSavedSKUReplacement: true)
        XCTAssertEqual(resolver.skuOverrides(for: current), [original.id: "123"])
        XCTAssertEqual(current[0].recountCard.identity.skuID, "555")
        XCTAssertNil(current[0].card.identity.skuID)
    }

    func testManualSKURequiresAnExactCurrentRowAndExplicitPermissionToReplaceSavedSKU() throws {
        let resolver = ShowInventorySKUResolver()
        let original = item("manual:8", sku: "malformed")
        for invalid in ["", "0", "-12", "1.2", "１２", String(repeating: "1", count: 21)] {
            XCTAssertThrowsError(try resolver.setSKU(invalid, for: original, currentInventory: [original])) {
                XCTAssertEqual($0 as? ShowInventorySKULookupFailure, .invalidSKU)
            }
        }
        try resolver.setSKU(" 00042 ", for: original, currentInventory: [original])
        XCTAssertEqual(resolver.skuOverrides(for: [original]), [original.id: "42"])

        var changed = original
        changed.card.identity.language = "Japanese"
        XCTAssertThrowsError(try resolver.setSKU("57", for: original, currentInventory: [changed])) {
            XCTAssertEqual($0 as? ShowInventorySKULookupFailure, .stockChanged)
        }
        XCTAssertEqual(resolver.skuOverrides(for: [changed]), [:])
        changed = original
        changed.card.identity.skuID = "200"
        XCTAssertThrowsError(try resolver.setSKU("57", for: original, currentInventory: [changed])) {
            XCTAssertEqual($0 as? ShowInventorySKULookupFailure, .stockChanged)
        }
        XCTAssertThrowsError(try resolver.setSKU("57", for: changed, currentInventory: [changed])) {
            XCTAssertEqual($0 as? ShowInventorySKULookupFailure, .savedSKUExists)
        }
        XCTAssertEqual(resolver.skuOverrides(for: [changed]), [:])
        try resolver.setSKU("57", for: changed, currentInventory: [changed], allowSavedSKUReplacement: true)
        XCTAssertEqual(resolver.skuOverrides(for: [changed]), [changed.id: "57"])
        XCTAssertEqual(changed.card.identity.skuID, "200")
        changed.card.identity.skuID = "251"
        XCTAssertEqual(resolver.skuOverrides(for: [changed]), [:])
        XCTAssertEqual(resolver.unresolvedRows(in: [original]), [original])

        let bridgeCard = item("t:697", sku: "200")
        try resolver.setSKU("57", for: bridgeCard, currentInventory: [bridgeCard])
        XCTAssertEqual(resolver.skuOverrides(for: [bridgeCard]), [bridgeCard.id: "57"])
        resolver.clearSKU(for: bridgeCard)
        XCTAssertEqual(resolver.unresolvedRows(in: [bridgeCard]), [bridgeCard])
    }

    func testLookupCapsBatchAndNextActionStartsWithUnattemptedVariants() async {
        let pricing = SKUFixturePricing(skus: [:])
        let resolver = ShowInventorySKUResolver(pricing: pricing)
        let limit = ShowInventorySKUResolver.maximumLookupsPerBatch
        let rows = (1...(limit + 1)).map { item("p:\($0)") }
        await resolver.resolveMissing(in: rows, currentInventory: { rows })
        XCTAssertEqual(resolver.attemptedCount, limit)
        await resolver.resolveMissing(in: rows, currentInventory: { rows })
        let requests = await pricing.requests
        XCTAssertEqual(requests.map(\.productID), rows.map(\.card.identity.productID))
        XCTAssertEqual(resolver.unresolvedRows(in: rows), rows)
    }

    func testRateLimitStopsTheBatchAndKeepsPreviouslyVerifiedSKUs() async {
        let pricing = SKUFixturePricing(skus: ["Normal": "123", "Holofoil": "124"], rateLimitedProduct: "p:2")
        let resolver = ShowInventorySKUResolver(pricing: pricing)
        let first = item("p:1"), throttled = item("p:2"), last = item("p:3", printing: "Holofoil")
        let rows = [first, throttled, last]

        await resolver.resolveMissing(in: rows, currentInventory: { rows })

        XCTAssertEqual(resolver.attemptedCount, 2)
        XCTAssertEqual(resolver.skuOverrides(for: rows), [first.id: "123"])
        XCTAssertTrue(resolver.message?.contains("unavailable") == true)
        await resolver.resolveMissing(in: rows, currentInventory: { rows })
        let requests = await pricing.requests
        XCTAssertEqual(requests.map(\.productID), ["p:1", "p:2", "p:3"])
        XCTAssertEqual(resolver.skuOverrides(for: rows), [first.id: "123", last.id: "124"])
        XCTAssertEqual(resolver.unresolvedRows(in: rows), [throttled])
    }

    private func item(_ product: String, printing: String = "Normal", sku: String? = nil) -> ShowInventoryItem {
        ShowInventoryItem(card: CardCandidate(identity: .init(game: "Pokémon", productID: product, skuID: sku, printing: printing),
            name: "Export card", set: "Export set", number: "1", marketPrice: 5, confidence: 100, printings: [printing]),
            quantity: 1)
    }

    private func waitForRequest(_ count: Int, pricing: SuspendedSKUFixturePricing) async throws {
        for _ in 0..<100 {
            let requestCount = await pricing.requestCount
            if requestCount == count { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SKUFixtureFailure.lookupDidNotStart
    }
}

private enum SKUFixtureFailure: Error { case lookupDidNotStart }

private actor SKUFixturePricing: MarketPricing {
    let skus: [String: String]
    let rateLimitedProduct: String?
    private(set) var requests: [CardIdentity] = []

    init(skus: [String: String], rateLimitedProduct: String? = nil) {
        self.skus = skus
        self.rateLimitedProduct = rateLimitedProduct
    }

    func quote(for card: CardCandidate) async throws -> MarketQuote? {
        requests.append(card.identity)
        if card.identity.productID == rateLimitedProduct { throw OpenAPIPricingFailure.httpStatus(429) }
        return MarketQuote(marketPrice: nil, skuID: skus[card.identity.printing])
    }
}

private actor SuspendedSKUFixturePricing: MarketPricing {
    private(set) var requestCount = 0
    private var response: CheckedContinuation<MarketQuote?, Never>?

    func quote(for card: CardCandidate) async throws -> MarketQuote? {
        requestCount += 1
        return await withCheckedContinuation { response = $0 }
    }

    func finish(sku: String) {
        response?.resume(returning: MarketQuote(marketPrice: nil, skuID: sku))
        response = nil
    }
}
