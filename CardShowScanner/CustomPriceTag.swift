import Foundation
import Observation

/// A read-only snapshot of the exact selection, independent of later research refreshes.
/// Manual entries use the same editor without requiring Research access.
struct GradedTagContext: Sendable {
    let card: String
    let grade: String
    let variant: String
    let valuation: ResearchGradeValuation?

    static let manual = GradedTagContext()
    private init() {
        card = ""
        grade = ""
        variant = ""
        valuation = nil
    }

    @MainActor init(research: ResearchModel) {
        let selected = research.card
        card = [selected.name, selected.set, selected.number].filter { !$0.isEmpty }.joined(separator: " ")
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
    let copies: Int
    let paperSize: InventoryLabelSize
    var isBulk: Bool = false
    var pricePosition: LabelPricePosition = .right
    /// Identity changes invalidate a prepared queue, but do not alter the branded artwork.
    var gradedCardName: String? = nil

    var isBlankPrice: Bool { !isBulk && priceCents == 0 }
    var priceText: String {
        isBlankPrice ? "" : (isBulk ? StickerPrice.twoForOne.displayText : StickerPrice.individual(priceCents).displayText)
    }
    var priceDescription: String { isBlankPrice ? InventoryLabelDraft.blankPriceDescription : priceText }
    /// Copy count is transport work, not part of the printed artwork.
    var artworkDraft: CustomPriceTagDraft {
        CustomPriceTagDraft(priceCents: priceCents, copies: 1, paperSize: paperSize,
                            isBulk: isBulk, pricePosition: pricePosition)
    }

    func validate() throws {
        guard ShowBudgetMoney.isValid(priceCents) else { throw InventoryLabelFailure.invalidPrice }
        guard !isBulk || priceCents == 0 else { throw InventoryLabelFailure.invalidPrice }
        guard priceCents % 100 == 0 else { throw InventoryLabelFailure.wholeDollarRequired }
        guard (1...InventoryLabelDraft.maximumCopies).contains(copies) else { throw InventoryLabelFailure.invalidCopies }
    }
}

@MainActor @Observable final class CustomPriceTagModel {
    typealias Render = @MainActor (CustomPriceTagDraft) throws -> LabelRaster
    var price = ""
    var isBulk = false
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
        grade = graded?.grade ?? ""
        price = graded?.suggestedPrice ?? ""
    }

    private var gradedIdentity: (card: String, grade: String)? {
        guard graded != nil, !isBulk else { return nil }
        let card = cardDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = grade.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !card.isEmpty, !label.isEmpty else { return nil }
        return (card, label)
    }

    var gradedCardName: String? {
        guard let identity = gradedIdentity, let graded else { return nil }
        let name = [identity.card, identity.grade, graded.variant].filter { !$0.isEmpty }.joined(separator: " · ")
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
        guard let artworkDraft, let count = Int(copies), graded == nil || gradedCardName != nil else { return nil }
        let draft = CustomPriceTagDraft(priceCents: artworkDraft.priceCents, copies: count, paperSize: paperSize,
                                       isBulk: isBulk, pricePosition: pricePosition, gradedCardName: gradedCardName)
        return (try? draft.validate()) != nil ? draft : nil
    }

    var artworkDraft: CustomPriceTagDraft? {
        let amount: Int64? = isBulk ? 0 : ShowBudgetMoney.parse(price)
        guard let cents = amount else { return nil }
        let draft = CustomPriceTagDraft(priceCents: cents, copies: 1, paperSize: paperSize,
                                       isBulk: isBulk, pricePosition: pricePosition)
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
                    copyNumber: copy, paperSize: draft.paperSize, isBulk: draft.isBulk, gradedCardName: draft.gradedCardName)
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
