import Foundation
import Observation

/// A read-only snapshot of the exact selection, independent of later research refreshes.
/// Manual entries use the same editor without requiring Research access.
struct GradedTagContext: Sendable {
    let card: String
    // Keep the catalog fields separate for templates. The compact description
    // is still the search term and identifies the card on the checklist.
    let name: String
    let set: String
    let number: String
    let grade: String
    let variant: String
    let valuation: ResearchGradeValuation?

    static let manual = GradedTagContext()
    private init() {
        card = ""
        name = ""
        set = ""
        number = ""
        grade = ""
        variant = ""
        valuation = nil
    }

    @MainActor init(research: ResearchModel) {
        let selected = research.card
        card = [selected.name, selected.set, selected.number].filter { !$0.isEmpty }.joined(separator: " ")
        name = selected.name
        set = selected.set
        number = selected.number
        grade = research.selectedGradeLabel.isEmpty ? "" : research.selectedGrader + " " + research.selectedGradeLabel
        variant = [selected.requiresPrintingSelection == true ? "" : selected.identity.printing,
                   selected.identity.language].filter { !$0.isEmpty }.joined(separator: " · ")
        // Never substitute a raw card price or a different grade for an unavailable grade.
        valuation = research.selectedGrade?.preferredValuation
    }

    var suggestedPrice: String {
        guard let valuation,
              let cents = TagPricing.evaluate(market: valuation.amount,
                  inputs: .init(acquisitionCost: nil)).tag?.integerPriceCents else { return "" }
        return String(cents / 100)
    }
}

/// A manually entered sticker with no inventory identity, quote or cost basis.
struct CustomPriceTagDraft: Equatable, Sendable {
    let priceCents: Int64
    var copies: Int
    let paperSize: InventoryLabelSize
    var isBulk: Bool = false
    var pricePosition: LabelPricePosition = .right
    var gradedCardName: String? = nil
    /// A custom deal is signage only. Its amount is the entire bundle price.
    var promotionQuantity: Int? = nil
    var design: PriceTagDesign? = nil
    var fields = PriceTagContent(price: "")
    var sellerName: String? = nil
    var style: InventoryLabelStyle = .priceOnly

    var designContent: PriceTagContent {
        var value = fields
        value.price = priceText
        return value
    }

    var designedTitle: String? {
        if design == nil, style == .cardDetails {
            let title = [fields.name, fields.number, fields.condition].filter { !$0.isEmpty }.joined(separator: " · ")
            return title.isEmpty ? nil : InventoryLabelDraft.singleLine(title, maximumCharacters: 500)
        }
        guard let design else { return nil }
        let parts = [fields.name, fields.set, fields.number, fields.condition, fields.grade].filter { !$0.isEmpty }
        return parts.isEmpty ? design.name : InventoryLabelDraft.singleLine(parts.joined(separator: " · "), maximumCharacters: 500)
    }

    static func promotionText(quantity: Int, priceCents: Int64) -> String {
        "\(quantity) for $\(priceCents / 100)"
    }

    var isBlankPrice: Bool { !isBulk && promotionQuantity == nil && priceCents == 0 }
    var priceText: String {
        if let promotionQuantity { return Self.promotionText(quantity: promotionQuantity, priceCents: priceCents) }
        return isBlankPrice ? "" : (isBulk ? StickerPrice.twoForOne.displayText : StickerPrice.individual(priceCents).displayText)
    }
    var priceDescription: String { isBlankPrice ? InventoryLabelDraft.blankPriceDescription : priceText }
    /// Copy count is transport work, not part of the printed artwork.
    var artworkDraft: CustomPriceTagDraft {
        var snapshot = self
        snapshot.copies = 1
        // The separate checklist title is never printed in place of a field.
        snapshot.gradedCardName = nil
        return snapshot
    }

    func validate() throws {
        guard ShowBudgetMoney.isValid(priceCents) else { throw InventoryLabelFailure.invalidPrice }
        guard !isBulk || priceCents == 0 else { throw InventoryLabelFailure.invalidPrice }
        if let promotionQuantity {
            guard !isBulk, gradedCardName == nil, (2...999).contains(promotionQuantity), priceCents > 0 else {
                throw InventoryLabelFailure.invalidPrice
            }
        }
        guard priceCents % 100 == 0 else { throw InventoryLabelFailure.wholeDollarRequired }
        guard (1...InventoryLabelDraft.maximumCopies).contains(copies) else { throw InventoryLabelFailure.invalidCopies }
    }
}

@MainActor @Observable final class CustomPriceTagModel {
    typealias Render = @MainActor (CustomPriceTagDraft) throws -> LabelRaster
    enum Kind: Hashable { case individual, bulk, promotion }
    var kind: Kind = .individual
    var price = ""
    var isBulk: Bool {
        get { kind == .bulk }
        set { kind = newValue ? .bulk : .individual }
    }
    var promotionQuantity = "3"
    var promotionPrice = "5"
    var design: PriceTagDesign?
    var sellerName: String?
    var style: InventoryLabelStyle = .priceOnly
    var builtInStyle: InventoryLabelStyle {
        design == nil && kind == .individual && graded == nil ? style : .priceOnly
    }
    var setName: String
    var number: String
    var condition = ""
    var copies = "1"
    var paperSize: InventoryLabelSize
    var pricePosition: LabelPricePosition
    let graded: GradedTagContext?
    var cardDescription: String
    var grade: String
    private(set) var error: String?
    private(set) var preparing = false
    @ObservationIgnored private let queue: LabelPrintQueue
    @ObservationIgnored private let render: Render
    @ObservationIgnored private var rasterCache: (draft: CustomPriceTagDraft, raster: LabelRaster)?
    private var preparedDraft: CustomPriceTagDraft?
    private var preparedIDs: Set<UUID> = []

    init(queue: LabelPrintQueue? = nil, paperSize: InventoryLabelSize = .small30x14,
         pricePosition: LabelPricePosition = .right,
         graded: GradedTagContext? = nil,
         render: @escaping Render = { try InventoryLabelRenderer.renderRaster($0) }) {
        self.queue = queue ?? .shared
        self.paperSize = paperSize
        self.pricePosition = pricePosition
        self.graded = graded
        self.render = render
        cardDescription = graded?.card ?? ""
        setName = graded?.set ?? ""
        number = graded?.number ?? ""
        grade = graded?.grade ?? ""
        price = graded?.suggestedPrice ?? ""
    }

    private var gradedIdentity: (card: String, grade: String)? {
        guard let graded, kind == .individual else { return nil }
        let label = grade.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return nil }
        // Research already includes its set and collector number. For manual
        // tags only the fields in the current design belong in the lookup.
        if !graded.card.isEmpty { return (graded.card, label) }
        let name = cardDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let parts = [name, printedField(.set, setName), printedField(.number, number)]
        return (parts.filter { !$0.isEmpty }.joined(separator: " "), label)
    }

    var gradedCardName: String? {
        guard let identity = gradedIdentity, let graded else { return nil }
        let parts = [identity.card, identity.grade, graded.variant]
        let name = parts.filter { !$0.isEmpty }.joined(separator: " · ")
        return name.count <= 500 ? name : nil
    }

    /// Only the card description and grade go to eBay, after a tap in the editor.
    var soldListingsURL: URL? {
        guard let identity = gradedIdentity, gradedCardName != nil else { return nil }
        var url = URLComponents(string: "https://www.ebay.com/sch/i.html")
        url?.queryItems = [
            URLQueryItem(name: "_nkw", value: identity.card + " " + identity.grade),
            URLQueryItem(name: "LH_Sold", value: "1"),
            URLQueryItem(name: "LH_Complete", value: "1")
        ]
        let query = url?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        url?.percentEncodedQuery = query
        return url?.url
    }

    var draft: CustomPriceTagDraft? {
        guard var value = artworkDraft, let count = Int(copies), graded == nil || gradedCardName != nil else { return nil }
        value.copies = count
        value.gradedCardName = gradedCardName
        return (try? value.validate()) != nil ? value : nil
    }

    func uses(_ kind: PriceTagElement.Kind) -> Bool {
        if let design { return design.elements.contains(where: { $0.kind == kind }) }
        if builtInStyle == .cardDetails { return kind == .name || kind == .number || kind == .condition }
        return kind == .condition && self.kind == .individual && sellerName != nil
    }

    /// A failed load is different from a profile with no saved default.
    /// Never substitute a built-in sticker until the seller explicitly picks it.
    func designIsReady(for choice: PriceTagDesignChoice, location: ShowInventoryLocation?,
                       in store: PriceTagDesignStore) -> Bool {
        guard choice == .builtIn || store.error == nil else { return false }
        return design == choice.resolve(for: location, in: store)
            && sellerName == store.sellerName && style == store.style
    }

    private func printedField(_ kind: PriceTagElement.Kind, _ text: String) -> String {
        uses(kind) ? InventoryLabelDraft.singleLine(text, maximumCharacters: 500) : ""
    }

    var artworkDraft: CustomPriceTagDraft? {
        var quantity: Int? = nil
        let amount: Int64?
        switch kind {
        case .individual: amount = ShowBudgetMoney.parse(price)
        case .bulk: amount = 0
        case .promotion:
            guard let count = Int(promotionQuantity) else { return nil }
            quantity = count
            amount = ShowBudgetMoney.parse(promotionPrice)
        }
        guard let cents = amount else { return nil }
        let name = graded.flatMap { $0.name.isEmpty ? nil : $0.name } ?? cardDescription
        let tagCondition = printedField(.condition, condition)
        let fields = PriceTagContent(price: "", name: printedField(.name, name), set: printedField(.set, setName),
                                     number: printedField(.number, number),
                                     condition: design == nil && !tagCondition.isEmpty
                                         ? InventoryLabelDraft.shortCondition(tagCondition) : tagCondition,
                                     grade: printedField(.grade, grade))
        let draft = CustomPriceTagDraft(priceCents: cents, copies: 1, paperSize: paperSize, isBulk: isBulk,
                                        pricePosition: pricePosition, promotionQuantity: quantity, design: design, fields: fields,
                                        sellerName: design == nil && builtInStyle == .priceOnly ? sellerName : nil,
                                        style: builtInStyle)
        return (try? draft.validate()) != nil ? draft : nil
    }

    var hasPreparedQueue: Bool {
        guard queue.isLoaded, let preparedDraft, preparedDraft == draft, !preparedIDs.isEmpty else { return false }
        // A partial run can have the same IDs. Only reuse a complete unsent batch.
        return queue.entries.count == preparedIDs.count &&
            queue.entries.allSatisfy { $0.state == .pending && preparedIDs.contains($0.id) }
    }

    /// A preview prepares the same immutable printer bits used by Prepare.
    /// Keep only this model's latest exact artwork, including its roll profile.
    func previewRaster(for draft: CustomPriceTagDraft) throws -> LabelRaster {
        var metrics = LabelPreparationMetrics()
        var phase = LabelPreparationMetrics.Phase.failed
        defer { metrics.record(kind: .custom, stage: .preview, phase: phase, total: 1) }
        let prepared = try raster(for: draft, metrics: &metrics)
        if prepared.reused { metrics.reusedRaster() }
        phase = .completed
        return prepared.raster
    }

    private func raster(for draft: CustomPriceTagDraft, metrics: inout LabelPreparationMetrics)
        throws -> (raster: LabelRaster, reused: Bool) {
        try draft.validate()
        if let cached = rasterCache, cached.draft == draft.artworkDraft { return (cached.raster, true) }
        let raster = try metrics.measure(.render) { try self.render(draft) }
        try raster.validate()
        rasterCache = (draft.artworkDraft, raster)
        return (raster, false)
    }

    /// Persists pending labels only. Transport still needs an explicit Print action.
    @discardableResult func prepare(replacingUnprinted: Bool = false) -> Bool {
        guard !preparing else { return false }
        if hasPreparedQueue {
            error = nil
            LabelPreparationMetrics().record(kind: .custom, stage: .queue, phase: .reusedQueue,
                                            total: preparedIDs.count)
            return true
        }
        guard let draft else {
            if graded != nil && gradedCardName == nil {
                error = "Enter a card and grade for the printed order."
            } else if kind == .promotion {
                error = "Enter 2–999 cards per deal, a positive whole-dollar total and 1–100 labels."
            } else {
                error = isBulk ? "Enter 1–100 copies for the bulk price tag." : "Enter a whole-dollar price and 1–100 copies."
            }
            return false
        }
        preparing = true; error = nil
        var metrics = LabelPreparationMetrics()
        var phase = LabelPreparationMetrics.Phase.failed
        defer {
            preparing = false
            metrics.record(kind: .custom, stage: .queue, phase: phase, total: draft.copies)
        }
        do {
            guard queue.isLoaded else { throw LabelPrintQueueFailure.notLoaded }
            guard queue.canPrepareNewBatch,
                  replacingUnprinted || queue.entries.allSatisfy({ $0.state == .completed }) else {
                throw LabelPrintQueueFailure.unfinishedQueue
            }
            let prepared = try raster(for: draft, metrics: &metrics)
            let entries = try (1...draft.copies).map { copy in
                let entry = try LabelQueueEntry(customPriceCents: draft.priceCents, raster: prepared.raster,
                    copyNumber: copy, paperSize: draft.paperSize, isBulk: draft.isBulk, gradedCardName: draft.gradedCardName,
                    promotionQuantity: draft.promotionQuantity,
                    designName: draft.design?.name ?? (draft.style == .cardDetails ? draft.style.title : nil),
                    designedTitle: draft.designedTitle)
                if prepared.reused || copy > 1 { metrics.reusedRaster() }
                return entry
            }
            try metrics.measure(.queueSave) { try queue.replaceForNewBatch(with: entries) }
            preparedDraft = draft
            preparedIDs = Set(entries.lazy.map(\.id))
            phase = .completed
            DiagnosticLog.shared.record("labels.custom_prepared", ["quantity": String(entries.count)])
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}
