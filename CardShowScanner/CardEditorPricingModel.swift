import Foundation
import Observation

/// Pricing for an inventory edit stays in a draft until the user explicitly saves.
@MainActor @Observable final class CardEditorPricingModel {
    var card: CardCandidate
    private(set) var price: String
    private(set) var priceLoading = false
    private(set) var priceMessage: String?
    private(set) var priceConnectionRequired = false
    private(set) var languages: [String] = []
    private let pricing: any MarketPricing
    private let manualPriceAllowed: Bool
    private let listMarket: ListMarketPrices?
    private(set) var refreshingMarket = false

    var displayedMarket: ListMarketValue {
        listMarket?.value(for: card) ?? ListMarketValue(price: card.marketPrice, metadata: card.marketPriceMetadata, isFallback: false)
    }
    private var lookup: Task<Void, Never>?
    private var requestID = UUID()
    private var resumeQuoteAfterNavigation = false

    init(card: CardCandidate, pricing: any MarketPricing = StandardMarketPricing(), manualPriceAllowed: Bool = true,
         listMarket: ListMarketPrices? = nil) {
        self.listMarket = listMarket
        self.card = card
        self.price = CSVExportService.number(card.marketPrice)
        self.pricing = pricing
        self.manualPriceAllowed = manualPriceAllowed
    }

    func changeIdentity(_ change: (inout CardIdentity) -> Void) {
        let previous = Self.priceIdentity(card.identity)
        change(&card.identity)
        if card.identity.condition != previous.condition { card.printingQuotes = nil }
        if Self.priceIdentity(card.identity) != previous { fetchPrice(forceRefresh: false) }
    }

    /// A catalog correction replaces only the draft. Keep the owner's selected
    /// condition/language, and retain the printing only when the new card has it.
    func replaceCard(with candidate: CardCandidate) {
        let previous = card.identity
        cancelLookup()
        var replacement = candidate.withCondition(previous.condition)
        replacement.identity.language = previous.language
        if candidate.printings.contains(previous.printing) {
            replacement.identity.printing = previous.printing
        }
        card = replacement
        fetchPrice(forceRefresh: false)
    }

    /// Ordinary confirmation uses the shared daily cache; explicit Refresh
    /// asks the provider to validate a newer quote.
    func loadInitialPrice() { fetchPrice(forceRefresh: false) }
    func refreshPrice() { fetchPrice(forceRefresh: true) }
    func pricingSourceChanged() { fetchPrice(forceRefresh: true) }

    /// A retained tab or pushed research page keeps this edit draft, but its
    /// price request must stop while the editor is not visible.
    func suspendForNavigation() {
        let interruptedQuote = priceLoading || resumeQuoteAfterNavigation
        cancelLookup()
        resumeQuoteAfterNavigation = interruptedQuote
    }

    /// Resume only an interrupted exact-selection lookup. A completed or manual
    /// quote stays intact while ordinary catalog choices refresh from cache.
    func resumeAfterNavigation() {
        if resumeQuoteAfterNavigation {
            resumeQuoteAfterNavigation = false
            fetchPrice(forceRefresh: false)
        } else {
            loadPrintingOptions()
        }
    }

    private func fetchPrice(forceRefresh: Bool) {
        cancelLookup()
        languages = []
        card.marketPrice = nil; card.identity.skuID = nil; card.marketPriceMetadata = nil; price = ""
        priceMessage = nil; priceConnectionRequired = false; priceLoading = true
        let request = requestID
        let requestedCard = card
        DiagnosticLog.shared.record("inventory.pricing_started", ["phase": "editor"])
        lookup = Task { [weak self, pricing] in
            do {
                let details = try await pricing.details(for: requestedCard, candidates: [requestedCard], forceRefresh: forceRefresh)
                guard let self, !Task.isCancelled, self.requestID == request,
                      Self.priceIdentity(self.card.identity) == Self.priceIdentity(requestedCard.identity) else { return }
                let quote = details.quote
                self.languages = details.availableLanguages(for: requestedCard.identity.language)
                if !details.printings.isEmpty { self.card.printings = details.printings }
                self.card.marketPrice = quote?.marketPrice
                self.card.identity.skuID = quote?.skuID
                self.card.marketPriceMetadata = quote?.marketPrice == nil ? nil : details.metadata
                self.price = CSVExportService.number(quote?.marketPrice)
                self.priceLoading = false
                self.priceMessage = quote?.marketPrice == nil ? "Market value unavailable for this printing and condition." : nil
                DiagnosticLog.shared.record("inventory.pricing_finished", ["phase": "editor", "priced": String(quote?.marketPrice != nil)])
                await self.listMarket?.received(details, for: self.card)
            } catch {
                guard let self, !Task.isCancelled, self.requestID == request,
                      Self.priceIdentity(self.card.identity) == Self.priceIdentity(requestedCard.identity) else { return }
                self.priceLoading = false
                self.priceMessage = (error as? MarketPricingFailure)?.errorDescription
                    ?? (error as? OpenAPIPricingFailure)?.errorDescription ?? (self.manualPriceAllowed
                    ? "Price unavailable. Retry Market Price or enter a price manually."
                    : "Price unavailable. Retry Market Price, or add this card without a market value.")
                var fields = ServiceDiagnosticFields.failure(error)
                fields["phase"] = "editor"
                if let failure = error as? MarketPricingFailure, case .accessRejected = failure {
                    self.priceConnectionRequired = true
                }
                DiagnosticLog.shared.record("inventory.pricing_failed", fields)
            }
        }
    }

    /// Opening an editor refreshes catalog choices without replacing a saved quote.
    func loadPrintingOptions(forceRefresh: Bool = false) {
        guard !priceLoading else { return }
        cancelLookup()
        refreshingMarket = forceRefresh
        if forceRefresh { priceMessage = nil }
        languages = []
        let request = requestID
        let requestedCard = card
        lookup = Task { [weak self, pricing] in
            do {
                let details = try await pricing.details(for: requestedCard, candidates: [requestedCard], forceRefresh: forceRefresh)
                guard let self, !Task.isCancelled, self.requestID == request,
                      Self.priceIdentity(self.card.identity) == Self.priceIdentity(requestedCard.identity) else { return }
                self.languages = details.availableLanguages(for: requestedCard.identity.language)
                if !details.printings.isEmpty { self.card.printings = details.printings }
                self.refreshingMarket = false
                if self.priceConnectionRequired || self.listMarket != nil {
                    self.priceConnectionRequired = false; self.priceMessage = nil
                }
                await self.listMarket?.received(details, for: requestedCard)
            } catch {
                // The existing draft and printing choices remain usable offline.
                guard let self, !Task.isCancelled, self.requestID == request else { return }
                self.refreshingMarket = false
                if forceRefresh { self.priceMessage = "Couldn’t refresh the market price. Your saved value is unchanged." }
                if let failure = error as? MarketPricingFailure, case .accessRejected = failure {
                    self.priceConnectionRequired = true; self.priceMessage = failure.errorDescription
                }
                DiagnosticLog.shared.record("inventory.pricing_failed", ["phase": "editor", "reason": "printing_options"])
            }
        }
    }

    func setPrice(_ text: String) {
        cancelLookup()
        card.marketPriceMetadata = nil
        price = text
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = Decimal(string: normalized, locale: Locale(identifier: "en_US_POSIX"))
        if normalized.range(of: #"^[0-9]+(?:\.[0-9]{1,6})?$"#, options: .regularExpression) != nil,
           let parsed, !parsed.isNaN, parsed >= 0 {
            card.marketPrice = parsed
        } else { card.marketPrice = nil }
        priceMessage = nil; priceConnectionRequired = false
    }

    func setSKU(_ text: String) {
        cancelLookup()
        card.marketPriceMetadata = nil
        card.identity.skuID = text.isEmpty ? nil : text
        priceMessage = nil; priceConnectionRequired = false
    }

    func cancelLookup() {
        lookup?.cancel(); lookup = nil; requestID = UUID(); priceLoading = false; refreshingMarket = false
        resumeQuoteAfterNavigation = false
    }

    private static func priceIdentity(_ identity: CardIdentity) -> CardIdentity {
        var key = identity; key.skuID = nil; return key
    }
}
