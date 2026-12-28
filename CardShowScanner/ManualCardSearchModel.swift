import Foundation
import Observation
import SwiftData

@MainActor @Observable final class ManualCardSearchModel {
    private(set) var query = ""
    private(set) var filters = CardCatalogFilters()
    private(set) var game: String
    private(set) var results: [CardCandidate] = []
    private(set) var isSearching = false
    private(set) var error: String?
    private(set) var isSuspendedForSelection = false
    private let catalog: any CardCatalogSearching
    private let debounce: Duration
    private var task: Task<Void, Never>?
    private var requestID = UUID()
    private var searchNeededOnReturn = false

    init(game: String, catalog: any CardCatalogSearching = CachedCardCatalog.shared, debounce: Duration = .milliseconds(150)) {
        self.game = game; self.catalog = catalog; self.debounce = debounce
    }
    var hasCriteria: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !filters.isEmpty }
    func load() { scheduleSearch() }
    func changeGame(_ game: String) {
        guard TCGGameRegistry.scannerKey(for: game) != nil, game != self.game else { return }
        self.game = game; results = []; filters = .init(); scheduleSearch()
    }
    func updateQuery(_ value: String) {
        let value = String(value.prefix(256))
        guard value != query else { return }
        query = value; scheduleSearch()
    }
    func updateSetFilter(_ value: String) {
        let value = String(value.prefix(256))
        guard value != filters.set else { return }
        filters.set = value; scheduleSearch()
    }
    func updateNumberFilter(_ value: String) {
        let value = String(value.prefix(64))
        guard value != filters.number else { return }
        filters.number = value; scheduleSearch()
    }
    func clearFilters() { filters = .init(); scheduleSearch() }

    /// A confirmation page needs the chosen snapshot, not live typeahead work.
    /// Keep completed results so Back does not reload an unchanged catalog.
    func suspendForSelection() {
        searchNeededOnReturn = searchNeededOnReturn || isSearching
        isSuspendedForSelection = true
        cancel()
    }
    func resumeAfterSelection() {
        guard isSuspendedForSelection else { return }
        isSuspendedForSelection = false
        if searchNeededOnReturn { searchNeededOnReturn = false; scheduleSearch() }
    }

    private func scheduleSearch() {
        cancel()
        if isSuspendedForSelection { searchNeededOnReturn = true; return }
        error = nil; isSearching = true
        if !hasCriteria { results = [] }
        let query = query, game = game, filters = filters, id = requestID, delay = debounce
        let hasCriteria = hasCriteria
        task = Task { [weak self, catalog] in
            do {
                if hasCriteria { try await Task.sleep(for: delay) }
                try Task.checkCancellation()
                let cards = try await catalog.search(query, game: game, limit: 5, filters: filters)
                guard let self, !Task.isCancelled, self.requestID == id, !self.isSuspendedForSelection else { return }
                self.results = Array(cards.prefix(5)); self.isSearching = false; self.task = nil
                DiagnosticLog.shared.record("catalog.search_finished", ["records": String(self.results.count)], sampleEvery: 1)
            } catch {
                guard let self, !Task.isCancelled, self.requestID == id, !self.isSuspendedForSelection else { return }
                self.isSearching = false; self.task = nil
                self.results = []
                self.error = (error as? CardCatalogFailure)?.errorDescription ?? "The saved catalog could not be searched. Retry, or check the database in the scanner."
                DiagnosticLog.shared.failure("catalog.search_failed", error)
            }
        }
    }
    func cancel() { task?.cancel(); task = nil; requestID = UUID(); isSearching = false }
}

/// Search and pricing are drafts. Only an explicit Add commits a quantity-one row.
@MainActor @Observable final class ManualCardAddModel {
    private(set) var pricing: CardEditorPricingModel
    private let provider: any MarketPricing
    private let initialCondition: String
    private let rescanConditions: (@MainActor (CardCandidate) -> [RescanConditionOption])?
    private(set) var rescanOptions: [RescanConditionOption]
    var needsConditionChoice: Bool { rescanOptions.count > 1 }
    private(set) var isSaving = false
    private(set) var isSaved = false
    private(set) var error: String?
    var needsSessionSwitch = false
    private let saveCard: SessionService.CardSave

    init(card: CardCandidate, pricing: any MarketPricing = StandardMarketPricing(), initialCondition: String = "Near Mint",
         rescanConditions: (@MainActor (CardCandidate) -> [RescanConditionOption])? = nil,
         saveCard: @escaping SessionService.CardSave = {
             try SessionService.add($0, session: $1, list: $2, context: $3, recognitionRef: $4, inventoryLocation: $5)
         }) {
        let fallback = CatalogOptions.conditions.contains(initialCondition) ? initialCondition : "Near Mint"
        let matches = rescanConditions?(card) ?? []
        self.initialCondition = fallback
        self.rescanConditions = rescanConditions
        self.rescanOptions = matches
        self.provider = pricing
        self.pricing = Self.makePricing(card: card, provider: pricing, fallback: fallback, matches: matches)
        self.saveCard = saveCard
    }

    private static func makePricing(card: CardCandidate, provider: any MarketPricing, fallback: String,
                                    matches: [RescanConditionOption]) -> CardEditorPricingModel {
        let condition = matches.count == 1 ? matches[0].condition : fallback
        var draft = card.withCondition(condition)
        draft.marketPrice = nil
        draft.identity.skuID = nil
        draft.marketPriceMetadata = nil
        return CardEditorPricingModel(card: draft, pricing: provider, manualPriceAllowed: false)
    }

    func loadInitialPrice() {
        if !needsConditionChoice { pricing.loadInitialPrice() }
    }

    func changePrinting(_ printing: String) {
        guard !isSaving, !isSaved, pricing.card.identity.printing != printing else { return }
        guard let rescanConditions else {
            pricing.changeIdentity { $0.printing = printing }
            return
        }
        // A different printing can have a different set of surviving copies.
        // Discard the previous quote and SKU even if the new choice is pending.
        pricing.cancelLookup()
        var card = pricing.card
        card.identity.printing = printing
        card.identity.skuID = nil
        card.printingQuotes = nil
        rescanOptions = rescanConditions(card)
        pricing = Self.makePricing(card: card, provider: provider, fallback: initialCondition, matches: rescanOptions)
        loadInitialPrice()
    }

    func chooseCondition(_ condition: String) {
        guard !isSaving, !isSaved, CatalogOptions.conditions.contains(condition) else { return }
        let pending = needsConditionChoice
        rescanOptions = []
        if pending && pricing.card.identity.condition == condition {
            // Confirming the scanner default is still an explicit selection.
            pricing.loadInitialPrice()
        } else {
            pricing.changeIdentity { $0.condition = condition }
        }
    }

    @discardableResult func add(to list: CardList, context: ModelContext, finishingOtherSession: Bool = false,
                               draft: ScanBatchDraft? = nil, usesIsolatedDraft: Bool = false,
                               inventoryLocation: ShowInventoryLocation? = nil) -> Bool {
        guard !isSaving, !isSaved, !needsConditionChoice, !pricing.priceLoading else { return false }
        isSaving = true; error = nil
        defer { isSaving = false }
        do {
            guard !usesIsolatedDraft || draft != nil else { throw BatchFailure.unavailable }
            if let draft, !draft.isCommitted || usesIsolatedDraft {
                guard list.id == draft.list.id else { throw BatchFailure.unavailable }
                if draft.isCommitted {
                    // Only the staged inventory session may contain multiple
                    // games. Keep it in its own store and use its current game.
                    guard draft.list.modelContext === context, draft.session.modelContext === context else {
                        throw BatchFailure.unavailable
                    }
                }
                try SessionService.commitDraft(draft, card: pricing.card, context: context,
                    inventoryLocation: inventoryLocation, saveCard: saveCard)
                isSaved = true; needsSessionSwitch = false
                DiagnosticLog.shared.record("catalog.card_added", ["priced": String(pricing.card.marketPrice != nil)])
                return true
            }
            let list = draft?.list ?? list
            if let current = try SessionService.active(context: context), current.listID != list.id, !finishingOtherSession {
                needsSessionSwitch = true
                return false
            }
            let card = pricing.card
            let batch = try SessionService.continueList(list, game: card.identity.game, context: context, finishingOtherSession: finishingOtherSession)
            try SessionService.withScanSave(session: batch, list: list, context: context) {
                try saveCard(card, batch, list, context, nil, inventoryLocation)
            }
            isSaved = true; needsSessionSwitch = false
            DiagnosticLog.shared.record("catalog.card_added", ["priced": String(card.marketPrice != nil)])
            return true
        } catch {
            self.error = "The card was not added. Your selection is kept; retry Add to List."
            DiagnosticLog.shared.failure("catalog.add_failed", error)
            return false
        }
    }

    @discardableResult func addToInventory(quantity: Int,
                                          save: @MainActor (CardCandidate, Int) throws -> Void) -> Bool {
        guard !isSaving, !isSaved, !needsConditionChoice, !pricing.priceLoading,
              (1...ShowBudgetBook.maximumQuantity).contains(quantity) else { return false }
        isSaving = true; error = nil
        defer { isSaving = false }
        do {
            try save(pricing.card, quantity)
            isSaved = true
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}
