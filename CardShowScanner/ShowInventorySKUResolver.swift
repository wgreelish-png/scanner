import Foundation
import Observation

enum ShowInventorySKULookupFailure: LocalizedError, Equatable {
    case invalidSKU, stockChanged, savedSKUExists, busy

    var errorDescription: String? {
        switch self {
        case .invalidSKU: return "Enter the exact, positive numeric TCGplayer SKU for this printing, condition and language."
        case .stockChanged: return "This card changed or left available stock. Reopen its export row and try again."
        case .savedSKUExists: return "This row already has a saved SKU. Review the conflicting inventory evidence before exporting."
        case .busy: return "Stop the SKU lookup before editing a temporary SKU."
        }
    }
}

/// Temporary exact-SKU lookups for one inventory export. The lookup never
/// writes to the show ledger, source snapshot or prices on a saved card.
@MainActor @Observable final class ShowInventorySKUResolver {
    private struct Variant: Hashable {
        let identity: CardIdentity
        let name: String
        let set: String
        let number: String

        init(_ card: CardCandidate) {
            var identity = card.identity
            identity.skuID = nil
            self.identity = identity
            name = card.name
            set = card.set
            number = card.number
        }
    }

    private struct StockIdentity: Equatable {
        let variant: Variant
        let savedSKU: String?
        let recountedSKU: String?
        let observedRescanSKU: String?

        init(_ item: ShowInventoryItem) {
            let card = item.recountCard
            variant = Variant(card)
            savedSKU = card.identity.skuID
            recountedSKU = item.recountedSKU
            observedRescanSKU = item.observedRescanSKU
        }
    }

    private struct Override {
        let stock: StockIdentity
        let sku: String
    }

    static let maximumLookupsPerBatch = 100
    private static let maximumConsecutiveFailures = 3
    private let pricing: any MarketPricing
    private let location: ShowInventoryLocation
    private var overrides: [UUID: Override] = [:]
    @ObservationIgnored private var attemptedVariants: Set<Variant> = []
    @ObservationIgnored private var requestID: UUID?
    @ObservationIgnored private var lookupTask: Task<MarketDetails, Error>?
    private(set) var isResolving = false
    private(set) var totalCount = 0
    private(set) var attemptedCount = 0
    private(set) var resolvedCount = 0
    private(set) var message: String?

    init(pricing: any MarketPricing = StandardMarketPricing(), location: ShowInventoryLocation = .legacyDefault) {
        self.pricing = pricing; self.location = location
    }

    func skuOverrides(for rows: [ShowInventoryItem]) -> [UUID: String] {
        guard !overrides.isEmpty else { return [:] }
        var result: [UUID: String] = [:]
        for row in rows {
            if let sku = overrideSKU(for: row) { result[row.id] = sku }
        }
        return result
    }

    func unresolvedRows(in rows: [ShowInventoryItem]) -> [ShowInventoryItem] {
        rows.filter {
            $0.quantity(in: location) > 0 && ShowInventoryCSVExport.storedSKU(for: $0.recountCard) == nil && overrideSKU(for: $0) == nil
        }
    }

    func setSKU(_ input: String, for row: ShowInventoryItem, currentInventory: [ShowInventoryItem],
                allowSavedSKUReplacement: Bool = false) throws {
        guard !isResolving else { throw ShowInventorySKULookupFailure.busy }
        guard let sku = Self.validSKU(input.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw ShowInventorySKULookupFailure.invalidSKU
        }
        let stock = StockIdentity(row)
        guard row.quantity(in: location) > 0,
              let current = currentInventory.first(where: { $0.id == row.id }), current.quantity(in: location) > 0,
              StockIdentity(current) == stock else { throw ShowInventorySKULookupFailure.stockChanged }
        guard allowSavedSKUReplacement || ShowInventoryCSVExport.storedSKU(for: current.recountCard) == nil else {
            throw ShowInventorySKULookupFailure.savedSKUExists
        }
        overrides[row.id] = Override(stock: stock, sku: sku)
        message = nil
    }

    func clearSKU(for row: ShowInventoryItem) {
        guard !isResolving, row.quantity(in: location) > 0,
              let entry = overrides[row.id], entry.stock == StockIdentity(row) else { return }
        overrides.removeValue(forKey: row.id)
        attemptedVariants.remove(entry.stock.variant)
        message = nil
    }

    func resolveMissing(in rows: [ShowInventoryItem],
                        currentInventory: @escaping @MainActor () -> [ShowInventoryItem]) async {
        guard !isResolving, !Task.isCancelled else { return }
        let eligible = unresolvedRows(in: rows).filter { Self.supportsLookup(for: $0) }
        let groups = Dictionary(grouping: eligible) { Variant($0.recountCard) }
        var seen = Set<Variant>()
        let ordered = eligible.map { Variant($0.recountCard) }.filter { seen.insert($0).inserted }
        let unseen = ordered.filter { !attemptedVariants.contains($0) }
        let batch = (unseen.isEmpty ? ordered : unseen).prefix(Self.maximumLookupsPerBatch)
        attemptedCount = 0
        resolvedCount = 0
        totalCount = batch.reduce(0) { $0 + (groups[$1]?.count ?? 0) }
        guard !batch.isEmpty else {
            message = "No unresolved rows have a catalog product ID for automatic lookup."
            return
        }

        let token = UUID()
        requestID = token
        isResolving = true
        message = nil
        var failures = 0, consecutiveFailures = 0
        defer {
            if requestID == token {
                lookupTask = nil
                requestID = nil
                isResolving = false
                if Task.isCancelled { message = "SKU lookup stopped." }
            }
        }

        for variant in batch {
            guard requestID == token, !Task.isCancelled else { return }
            guard let lots = groups[variant], var card = lots.first?.recountCard,
                  let productReference = Self.lookupReference(for: card) else { continue }
            card.identity.productID = productReference
            let request = Task { [pricing, card] in
                try await pricing.details(for: card, candidates: [card], forceRefresh: false)
            }
            lookupTask = request
            do {
                let details = try await withTaskCancellationHandler {
                    try await request.value
                } onCancel: { request.cancel() }
                guard requestID == token, !Task.isCancelled else { return }
                consecutiveFailures = 0
                if let sku = Self.validSKU(details.quote?.skuID) {
                    let originalStock = Dictionary(lots.map { ($0.id, StockIdentity($0)) },
                                                   uniquingKeysWith: { first, _ in first })
                    for live in currentInventory() where live.quantity(in: location) > 0 {
                        guard let stock = originalStock[live.id], stock == StockIdentity(live),
                              ShowInventoryCSVExport.storedSKU(for: live.recountCard) == nil else { continue }
                        overrides[live.id] = Override(stock: stock, sku: sku)
                        resolvedCount += 1
                    }
                }
            } catch {
                guard requestID == token, !Task.isCancelled else { return }
                if let lookupError = error as? OpenAPIPricingFailure,
                   lookupError == .catalogUnavailable || lookupError == .unsupportedCard {
                    consecutiveFailures = 0
                } else {
                    failures += lots.count
                    consecutiveFailures += 1
                    if (error as? OpenAPIPricingFailure) == .httpStatus(429) {
                        consecutiveFailures = Self.maximumConsecutiveFailures
                    }
                }
            }
            attemptedVariants.insert(variant)
            attemptedCount += lots.count
            if consecutiveFailures >= Self.maximumConsecutiveFailures { break }
        }
        guard requestID == token else { return }
        message = "Found exact SKUs for \(resolvedCount.formatted()) of \(attemptedCount.formatted()) checked rows."
        if failures > 0 { message?.append(" Some lookups were unavailable.") }
        if attemptedCount < totalCount || batch.count < ordered.count {
            message?.append(" Run another lookup to continue with remaining rows.")
        }
    }

    func cancel() {
        guard isResolving else { return }
        requestID = nil
        lookupTask?.cancel()
        lookupTask = nil
        isResolving = false
        message = "SKU lookup stopped. Resolved entries remain available for this export."
    }

    private func overrideSKU(for row: ShowInventoryItem) -> String? {
        guard row.quantity(in: location) > 0, let entry = overrides[row.id], entry.stock == StockIdentity(row) else { return nil }
        return entry.sku
    }

    private static func validSKU(_ input: String?) -> String? {
        LeftoverStockReconciliation.validSKU(input).map { String($0.drop(while: { $0 == "0" })) }
    }

    nonisolated static func supportsLookup(for item: ShowInventoryItem) -> Bool {
        !item.hasPartialRescanSKU && lookupReference(for: item.recountCard) != nil
    }

    private nonisolated static func lookupReference(for card: CardCandidate) -> String? {
        guard let productID = MarketplaceLinks.tcgplayerProductID(card.identity.productID),
              OpenAPIMarketPricing.categoryID(card.identity.game) != nil else { return nil }
        return "p:\(productID)"
    }
}
