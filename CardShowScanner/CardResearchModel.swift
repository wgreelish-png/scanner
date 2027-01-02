import Foundation
import Observation

enum CardResearchSection: String, CaseIterable, Identifiable {
    case market, graded
    var id: Self { self }
    var title: String { self == .market ? "Market" : "Graded" }
}

/// A read-only card copy coordinates two independently cached services. Only
/// the visible mode loads; changing research selections never edits inventory.
@MainActor @Observable final class CardResearchModel {
    private(set) var card: CardCandidate
    private(set) var section: CardResearchSection
    let market: MarketInsightsModel
    let graded: ResearchModel
    var marketWindow = 30
    private var visible = false
    private var marketAttempted = false
    private var gradedAttempted = false

    init(card: CardCandidate, initialSection: CardResearchSection = .market,
         grader: String = "PSA", grade: String = "",
         publicPricing: any MarketPricing = StandardMarketPricing(),
         opportunities: any OpportunitiesProviding = ConfiguredOpportunitiesProvider(),
         research: any ResearchProviding = ConfiguredResearchProvider(),
         now: @escaping () -> Date = Date.init) {
        self.card = card; section = initialSection
        market = MarketInsightsModel(card: card, publicPricing: publicPricing, opportunities: opportunities)
        graded = ResearchModel(card: card, provider: research, grader: grader, grade: grade, now: now)
    }

    /// Research can clear a SKU while switching variants. Never pair the saved
    /// price with a different printing, condition, language or known SKU.
    func savedReference(for saved: CardCandidate) -> Decimal? {
        let selected = card.identity, original = saved.identity
        guard section == .market, market.publicDetails?.quote?.marketPrice == nil,
              card.requiresPrintingSelection != true, saved.requiresPrintingSelection != true,
              original.game == selected.game, original.productID == selected.productID,
              original.printing == selected.printing, original.language == selected.language,
              original.condition == selected.condition,
              selected.skuID == nil || original.skuID == nil || original.skuID == selected.skuID,
              MarketDetails.hasPrice(saved.marketPrice) else { return nil }
        return saved.marketPrice
    }

    var printings: [String] {
        let returned = graded.variantKeys.compactMap { graded.details?.product.variants[$0]?.finish }
        return Array(Set(card.printings + [card.identity.printing] + (market.publicDetails?.printings ?? []) + returned)).sorted()
    }
    var languages: [String] {
        if section == .market {
            return market.publicDetails?.availableLanguages(for: card.identity.language) ?? []
        }
        return pricedGradesByLanguage.compactMap { language, grades in
            grades.contains {
                $0.grader == graded.selectedGrader &&
                (graded.selectedGradeLabel.isEmpty || $0.grade == graded.selectedGradeLabel)
            } ? language : nil
        }.sorted()
    }

    private var pricedGradesByLanguage: [String: [ResearchGrade]] {
        let variants = graded.variantKeys.compactMap { graded.details?.product.variants[$0] }
            .filter {
                Self.normalized($0.finish) == Self.normalized(card.identity.printing) &&
                $0.language.count == 2 && $0.language == $0.language.uppercased()
            }
        let groups = Dictionary(grouping: variants) { MarketDetails.languageName($0.language) ?? "" }
        return groups.filter { !$0.key.isEmpty && $0.value.count == 1 }.mapValues { variants in
            Dictionary(grouping: variants[0].grades, by: \.id).values.compactMap { matches in
                guard matches.count == 1, let grade = matches.first, grade.preferredValuation != nil else { return nil }
                return grade
            }
        }
    }

    struct GradedChoice: Identifiable, Hashable {
        let language: String
        let grader: String
        let grade: String
        var id: Self { self }
        var label: String { "\(language) · \(grader) \(grade)" }
    }

    /// Escape the grade/language dependency when the selected grade has no
    /// priced result in another language. The user chooses both fields together.
    var otherGradedChoices: [GradedChoice] {
        guard section == .graded, card.requiresPrintingSelection != true else { return [] }
        let visibleLanguages = Set(languages)
        let current = MarketDetails.languageName(card.identity.language)
        var choices = [GradedChoice]()
        for (language, grades) in pricedGradesByLanguage where language != current && !visibleLanguages.contains(language) {
            choices += grades.map { GradedChoice(language: language, grader: $0.grader, grade: $0.grade) }
        }
        return choices.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    func selectGradedChoice(_ choice: GradedChoice) {
        guard otherGradedChoices.contains(choice) else { return }
        graded.selectGrade(grader: choice.grader, grade: choice.grade)
        selectLanguage(choice.language)
    }

    func start() {
        guard !visible else { return }
        visible = true; loadActiveIfNeeded()
    }
    func stop() {
        visible = false; retireMarket(); retireGraded()
    }
    func selectSection(_ section: CardResearchSection) {
        guard self.section != section else { return }
        if self.section == .market { retireMarket() } else { retireGraded() }
        self.section = section
        if visible { loadActiveIfNeeded() }
        DiagnosticLog.shared.record("card_research.mode_changed", ["phase": section.rawValue])
    }
    func selectCondition(_ condition: String) {
        guard CatalogOptions.conditions.contains(condition), condition != card.identity.condition else { return }
        var draft = card; draft.identity.condition = condition; changeCard(draft)
    }
    func selectPrinting(_ printing: String) {
        guard printings.contains(printing), printing != card.identity.printing || card.requiresPrintingSelection == true else { return }
        var draft = card; draft.printings = printings; draft.identity.printing = printing
        draft.requiresPrintingSelection = false; changeVariant(draft)
    }
    func selectLanguage(_ language: String) {
        guard languages.contains(language), language != card.identity.language else { return }
        var draft = card; draft.identity.language = language; changeVariant(draft)
    }
    private func changeVariant(_ card: CardCandidate) {
        var draft = card
        draft.identity.skuID = nil; draft.marketPrice = nil; draft.marketPriceMetadata = nil
        guard section == .graded, graded.useLoadedProduct(for: draft) else { changeCard(draft); return }
        self.card = draft
        market.changeCard(draft, refresh: false)
        marketAttempted = false
    }
    func changeCard(_ card: CardCandidate) {
        var draft = card
        draft.identity.skuID = nil; draft.marketPrice = nil; draft.marketPriceMetadata = nil
        self.card = draft
        market.changeCard(draft, refresh: false); graded.changeCard(draft, refresh: false)
        marketAttempted = false; gradedAttempted = false
        if visible { loadActiveIfNeeded() }
    }
    func refresh() {
        guard visible else { return }
        if section == .market { marketAttempted = true; market.refresh() }
        else { gradedAttempted = true; graded.refresh() }
    }

    /// Connection changes can alter Beta account identity and entitlement.
    /// Invalidate both modes, but reload only the visible mode using normal caches.
    func connectionDidChange() {
        market.changeCard(card, refresh: false); graded.changeCard(card, refresh: false)
        marketAttempted = false; gradedAttempted = false
        if visible { loadActiveIfNeeded() }
    }

    private func loadActiveIfNeeded() {
        switch section {
        case .market:
            guard !marketAttempted else { return }
            marketAttempted = true; market.refresh(forceRefresh: false)
        case .graded:
            guard !gradedAttempted else { graded.resume(); return }
            gradedAttempted = true; graded.refresh(forceRefresh: false)
        }
    }
    private func retireMarket() {
        if market.publicLoading || market.activityLoading { marketAttempted = false }
        market.cancel()
    }
    private func retireGraded() {
        if graded.loading { gradedAttempted = false }
        graded.cancel()
    }
    private static func normalized(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }
}
