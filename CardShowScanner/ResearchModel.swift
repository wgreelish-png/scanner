import Foundation
import Observation

/// Read-only enrichment. Valuations and selections stay local to this page.
@MainActor @Observable final class ResearchModel {
    private(set) var card: CardCandidate
    private(set) var details: ResearchProductDetails?
    private(set) var selectedVariantKey: String?
    private(set) var selectedGrader: String
    private(set) var selectedGradeLabel: String
    private(set) var loading = false
    private(set) var message: String?
    private let provider: any ResearchProviding
    private let now: () -> Date
    private var checkedAt: Date?
    private var nextCheck: Task<Void, Never>?
    private var lookup: Task<Void, Never>?
    private var requestID = UUID()

    init(card: CardCandidate, provider: any ResearchProviding, grader: String = "RAW", grade: String = "Raw",
         now: @escaping () -> Date = Date.init) {
        self.card = card; self.provider = provider; selectedGrader = grader; selectedGradeLabel = grade
        self.now = now
    }

    var variantKeys: [String] {
        (details?.product.variants ?? [:]).compactMap { key, variant in key == variant.key ? key : nil }.sorted()
    }
    var selectedVariant: ResearchVariant? {
        guard let key = selectedVariantKey, let variant = details?.product.variants[key], key == variant.key else { return nil }
        return variant
    }
    var availableGrades: [ResearchGrade] {
        var seen: Set<String> = []
        return (selectedVariant?.grades ?? []).filter { seen.insert($0.id).inserted }
    }
    var selectedGrade: ResearchGrade? {
        let matches = (selectedVariant?.grades ?? []).filter { $0.grader == selectedGrader && $0.grade == selectedGradeLabel }
        return matches.count == 1 ? matches[0] : nil
    }
    var selectionMessage: String? {
        guard details != nil else { return nil }
        guard selectedVariant != nil else { return "No research matches this exact printing and language. Select a returned variant if appropriate." }
        guard !selectedGradeLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Choose an available research grade." }
        guard selectedGrade != nil else { return "Research is unavailable or ambiguous for \(selectedGrader) \(selectedGradeLabel). No other grade is substituted." }
        return nil
    }

    func refresh(forceRefresh: Bool = true) {
        cancel(); details = nil; message = nil; loading = true
        DiagnosticLog.shared.record("research.lookup_started", ["phase": "product"])
        let requested = card, request = requestID
        lookup = Task { [weak self, provider] in
            do {
                let result = try await provider.research(for: requested, forceRefresh: forceRefresh)
                guard let self, !Task.isCancelled, self.requestID == request else { return }
                self.details = result
                if let key = self.selectedVariantKey, result.product.variants[key]?.key == key {
                    // Preserve an explicit valid variant choice on refresh.
                } else { self.selectedVariantKey = requested.requiresPrintingSelection == true ? nil : Self.matchingVariant(in: result, for: requested.identity) }
                self.loading = false
                self.checkedAt = self.now()
                self.resume()
                DiagnosticLog.shared.record("research.lookup_finished", ["phase": "product"])
                self.recordSelection()
            } catch {
                guard let self, !Task.isCancelled, self.requestID == request else { return }
                self.loading = false
                self.message = (error as? ResearchFailure)?.errorDescription ?? ResearchFailure.networkUnavailable.errorDescription
                DiagnosticLog.shared.record("research.lookup_failed", ServiceDiagnosticFields.failure(error).merging(["phase": "product"]) { _, value in value })
            }
        }
    }
    /// Recheck metadata while this card is visible. Only a successful lookup
    /// schedules a check, so authorization failures require an explicit retry.
    func resume() {
        guard details != nil, let checkedAt, !loading else { return }
        nextCheck?.cancel()
        let age = now().timeIntervalSince(checkedAt)
        let lifetime = BetaAPICadence.researchIndexLifetime
        guard (0..<lifetime).contains(age) else { refresh(forceRefresh: false); return }
        nextCheck = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(lifetime - age)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.resume()
        }
    }

    /// The response contains all variants for one exact product. Changing
    /// printing or language never requires a second request for that product.
    func useLoadedProduct(for draft: CardCandidate) -> Bool {
        guard let details, draft.identity.game == card.identity.game,
              draft.identity.productID == card.identity.productID else { return false }
        card = draft
        selectedVariantKey = draft.requiresPrintingSelection == true ? nil : Self.matchingVariant(in: details, for: draft.identity)
        recordSelection()
        return true
    }

    func changeCard(_ card: CardCandidate, refresh: Bool = true) {
        cancel(); self.card = card; selectedVariantKey = nil; details = nil; message = nil
        if refresh { self.refresh(forceRefresh: false) }
    }
    func selectVariant(_ key: String) { selectedVariantKey = key; recordSelection() }
    func selectGrade(grader: String, grade: String) { selectedGrader = grader; selectedGradeLabel = grade; recordSelection() }
    func cancel() {
        nextCheck?.cancel(); nextCheck = nil
        lookup?.cancel(); lookup = nil; requestID = UUID(); loading = false
    }

    private func recordSelection() {
        guard details != nil else { return }
        let reason: String
        if selectedVariant == nil { reason = "exact_variant_unavailable" }
        else if selectedGradeLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { reason = "grade_not_selected" }
        else if selectedGrade == nil { reason = "exact_grade_unavailable_or_ambiguous" }
        else { reason = "available" }
        DiagnosticLog.shared.record("research.selection_checked", ["phase": "selection", "reason": reason, "accepted": String(selectedGrade != nil)])
    }

    private static func matchingVariant(in details: ResearchProductDetails, for identity: CardIdentity) -> String? {
        let languages = ["English": "EN", "Japanese": "JP", "French": "FR", "German": "DE", "Italian": "IT", "Spanish": "ES",
                         "Portuguese": "PT", "Russian": "RU", "Korean": "KO", "Simplified Chinese": "CS", "Traditional Chinese": "CT"]
        let input = identity.language.trimmingCharacters(in: .whitespacesAndNewlines)
        let language = languages.first { $0.key.caseInsensitiveCompare(input) == .orderedSame }?.value
            ?? (Set(languages.values).contains(input.uppercased()) ? input.uppercased() : nil)
        guard let language else { return nil }
        let printing = normalized(identity.printing)
        let matches = details.product.variants.filter { key, variant in
            key == variant.key && variant.language == language && normalized(variant.finish) == printing
        }
        return matches.count == 1 ? matches.first?.key : nil
    }
    private static func normalized(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }
}
