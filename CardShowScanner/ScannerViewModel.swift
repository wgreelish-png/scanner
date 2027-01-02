import Foundation
import SwiftData
import Observation
import UIKit
import AudioToolbox

struct RescanConditionOption: Equatable, Sendable {
    let condition: String
    let quantity: Int
}

/// Frozen stock for a single count. Use the same product, game, printing and
/// language rules as reconciliation. The condition is what we are looking up.
@MainActor final class RescanConditionIndex {
    private typealias Variant = LeftoverStockReconciliation.Identity
    private struct Copies {
        var total = 0
        var identified: [ShowRescanMatching.Identifier: Int] = [:]

        mutating func add(_ quantity: Int, identifier: ShowRescanMatching.Identifier?) {
            total += quantity
            if let identifier { identified[identifier, default: 0] += quantity }
        }
    }
    private let purpose: LeftoverStockReconciliation.Purpose
    private let baselineMatching: ShowRescanMatching?
    private var matching: ShowRescanMatching?
    private var stock: [Variant: [String: Copies]] = [:]
    private var counted: [Variant: [String: Copies]] = [:]

    init(inventory: [ShowInventoryItem], location: ShowInventoryLocation) {
        purpose = .workingInventory
        let eligible = inventory.filter { $0.quantity(in: location) > 0 }
        baselineMatching = ShowRescanMatching(scanned: [], inventory: eligible)
        matching = baselineMatching
        for lot in eligible {
            include(lot.recountMatchingCard, quantity: lot.quantity(in: location))
        }
    }

    init(baseline: LeftoverStockBaseline, otherLists: [CardList] = []) {
        purpose = .leftoverCount
        baselineMatching = nil
        for row in baseline.rows { include(row.card, quantity: row.quantity) }
        for list in otherLists {
            for row in list.cards { include(row.snapshot, quantity: -row.quantity) }
        }
    }

    private func key(_ identity: CardIdentity) -> Variant {
        var base = identity
        base.condition = ""
        return Variant(base, purpose: purpose)
    }

    private func include(_ card: CardCandidate, quantity: Int) {
        guard quantity != 0 else { return }
        let variant = Variant(card.identity, purpose: purpose)
        guard variant.isComplete else { return }
        let id = matching == nil ? nil : ShowRescanMatching.identifier(card)
        stock[key(card.identity), default: [:]][variant.condition, default: .init()].add(quantity, identifier: id)
    }

    /// A resume or editor can change arbitrary rows. Normal camera captures
    /// update one entry after a successful save, even on long binder runs.
    func refresh(from list: CardList) {
        matching = baselineMatching
        counted.removeAll(keepingCapacity: true)
        for row in list.cards { record(row) }
    }

    fileprivate func record(_ row: InventoryCard) {
        let card = row.snapshot
        matching?.index(card)
        let id = matching == nil ? nil : ShowRescanMatching.identifier(card)
        let condition = Variant(card.identity, purpose: purpose).condition
        counted[key(card.identity), default: [:]][condition, default: .init()].add(row.quantity, identifier: id)
    }

    func options(for card: CardCandidate) -> [RescanConditionOption] {
        let variant = key(card.identity)
        guard let available = stock[variant] else { return [] }
        return CatalogOptions.conditions.compactMap { condition in
            let code = condition.lowercased()
            guard let saved = available[code], saved.total > 0 else { return nil }
            var remaining = saved.total
            if let scanned = counted[variant]?[code] {
                // A conflicting SKU can make an earlier unpriced scan ambiguous.
                // In that case the ledger consumes only exact identifiers. Keep
                // the other copies available when choosing the next condition.
                var probe = card
                probe.identity.condition = condition
                probe.identity.skuID = nil
                if let matching, !matching.canRetain(matching.key(for: probe)) {
                    for (id, quantity) in scanned.identified {
                        remaining -= min(quantity, saved.identified[id] ?? 0)
                    }
                } else {
                    remaining -= scanned.total
                }
            }
            return remaining > 0 ? RescanConditionOption(condition: condition, quantity: remaining) : nil
        }
    }
}

/// Declining a modal suggestion keeps scanning quiet for this scan session.
/// This policy uses uptime so clock/time-zone changes cannot shorten the pause.
struct ScannerManualSearchPromptPolicy {
    static let cooldown: TimeInterval = 120
    private var declinedAt: TimeInterval?

    func shouldPresent(at uptime: TimeInterval) -> Bool {
        guard uptime.isFinite, uptime >= 0 else { return false }
        guard let declinedAt else { return true }
        // Conservatively retain the pause if an injected/invalid clock goes
        // backward; actual process uptime is monotonic.
        return uptime >= declinedAt && uptime - declinedAt >= Self.cooldown
    }

    mutating func declined(at uptime: TimeInterval) {
        guard uptime.isFinite, uptime >= 0 else { return }
        declinedAt = uptime
    }
}

/// A settled recognition is a review snapshot. A candidate tap explicitly confirms it.
@MainActor @Observable final class ScannerViewModel {
    static let scanConditionDefaultsKey = "scannerDefaultCondition"
    static let scanInventoryLocationDefaultsKey = "scannerInventoryLocation"

    var result: ScanResult?
    var selected: CardCandidate?
    private(set) var scanCondition: String
    struct ConditionRequest: Identifiable {
        let id = UUID()
        let reviewID: UUID
        let card: CardCandidate
        let options: [RescanConditionOption]
    }
    private(set) var conditionRequest: ConditionRequest?
    private(set) var rescanConditions: RescanConditionIndex?
    private var conditionOverrides: [CardIdentity: String] = [:]
    var confirmed = false
    var paused = false
    private(set) var manualSearchSuspended = false
    var error: String?
    var session: ScanSession?
    private var scanDraft: ScanBatchDraft?
    var waitingForRemoval = false
    var selectionInProgress = false
    private var pendingConfirmation: (@MainActor () -> Void)?
    var saving = false
    var priceLoading = false
    var priceMessage: String?
    var priceConnectionRequired = false
    private var candidatePrintings: [String: [String]] = [:]
    private var chosenPrintings: [String: String] = [:]
    private var consumer: Task<Void, Never>?
    private var priceTask: Task<Void, Never>?
    private var printingOptionsTask: Task<Void, Never>?
    private var confirmationDeadline: Task<Void, Never>?
    private let confirmationTimeout: Duration
    private let quickActionCooldown: Duration
    private var quickActionTask: Task<Void, Never>?
    private(set) var quickActionCoolingDown = false
    private var priceRequestID = UUID()
    private var savedRecognitionRef: String?
    private var savedRecognitionEpisode: UUID?
    private var reviewCaptureMode: ScannerCaptureMode?
    private var pendingBinderCards: [ScanResult] = []
    private(set) var binderPage: BinderReviewPage?
    var hasMoreBinderCards: Bool { !pendingBinderCards.isEmpty }
    // Use the very same queue as advanceBinderReview(). A page can contain
    // gaps and a seller can review the last pocket before the first one.
    var nextBinderPocket: Int? { pendingBinderCards.first?.binderIndex }
    private struct PocketEdits {
        let selected: CardCandidate
        let printings: [String: [String]]
        let chosen: [String: String]
        let conditions: [CardIdentity: String]
    }
    private var pocketEdits: [UUID: PocketEdits] = [:]
    private var manualPocket: ScanResult?
    private var manualInsertion: BinderPlacement?
    var manualPageScanDate: Date? { manualInsertion?.date ?? manualPocket?.pageScanDate }
    var manualPlacement: BinderPlacement? {
        if let manualInsertion { return manualInsertion }
        guard let position = manualPocket?.binderPosition, let date = manualPocket?.pageScanDate else { return nil }
        return BinderPlacement(position: position, date: date)
    }
    private var catalogTask: Task<Void, Never>?
    private var catalogRequestID = UUID()
    private var hostedCatalog: [String: CardCandidate] = [:]
    private var checkedProducts: Set<Int> = []
    private(set) var loadingHostedPrintings = false
    private var lastBinderCaptureID: UUID?
    private var restoredBinderReviewID: UUID?
    private var lastHostedPhotoID: UUID?
    private var actionList: CardList?
    private struct SavedAddition {
        let receipt: ScannerAddReceipt
        var review: ScanResult?
        let printings: [String: [String]]
        let chosenPrintings: [String: String]
        let captureMode: ScannerCaptureMode?
        let choiceID: UUID?
    }
    private var additions: [SavedAddition] = []
    private let provider: any ScannerProvider
    private let pricing: any MarketPricing
    private let diagnostics: DiagnosticLog
    let matchArtwork: ScannerMatchArtworkCache?
    private let conditionDefaults: UserDefaults
    private let inventoryLocationDefaults: UserDefaults
    private var preferredInventoryLocation: ShowInventoryLocation
    private var scopedInventoryLocation: ShowInventoryLocation?
    private var availableInventoryLocations: [ShowInventoryLocation]?
    // An undone confirmation can restore an explicitly unassigned row.
    private var restoredInventoryLocation: ShowInventoryLocation??
    // Injection makes a failed transaction/retry testable without corrupting a store.
    private let customSave: SessionService.CardSave?
    private let undoCard: @MainActor (ScannerAddReceipt, ScanSession, CardList, ModelContext) throws -> Void
    var label: String { provider.label }
    var liveProvider: TCGTrackingScannerProvider? { provider as? TCGTrackingScannerProvider }
    private var currentAddition: SavedAddition? {
        guard let last = additions.last, let session, let list = actionList,
              SessionService.canUndoScannerAdd(last.receipt, session: session, list: list) else { return nil }
        return last
    }
    @ObservationIgnored var onPriceTagCapture: (@MainActor (UUID, Data) -> Void)?
    @ObservationIgnored private weak var binderTagDraft: ShowInventoryScanDraft?

    func configureInventoryTags(draft: ShowInventoryScanDraft?, locations: ShowWebsiteLocations) {
        binderTagDraft = nil
        if let draft, draft.checkPriceTags {
            onPriceTagCapture = { [weak draft] id, image in draft?.readTag(for: id, image: image) }
            if locations.isBinderLocation(draft.location) { binderTagDraft = draft }
        } else {
            onPriceTagCapture = nil
        }
        liveProvider?.setPriceTagCaptureEnabled(draft?.checkPriceTags == true, allowPageWithoutTags: binderTagDraft != nil)
    }
    var lastAddedCard: CardCandidate? { currentAddition?.receipt.card }
    /// A binder pocket confirmed out of order can precede the last row in scan order.
    /// Show the exact card affected by Undo and Add Copy in the collapsed controls.
    var lastAddedItem: InventoryCard? {
        guard let id = currentAddition?.receipt.inventoryID else { return nil }
        return actionList?.cards.first { $0.id == id }
    }
    var canUndoLastAdd: Bool {
        selected == nil && !manualSearchSuspended && !saving && !selectionInProgress && !quickActionCoolingDown && currentAddition != nil
    }
    var canAddAnotherCopy: Bool { canUndoLastAdd }
    var scanInventoryLocation: ShowInventoryLocation? {
        if let scopedInventoryLocation { return scopedInventoryLocation }
        if let restoredInventoryLocation { return restoredInventoryLocation }
        if let availableInventoryLocations, !availableInventoryLocations.contains(preferredInventoryLocation) {
            return availableInventoryLocations.contains(.unassigned) ? .unassigned : nil
        }
        return preferredInventoryLocation
    }
    init(provider: (any ScannerProvider)? = nil, pricing: any MarketPricing = StandardMarketPricing(),
         confirmationTimeout: Duration = .seconds(4),
         quickActionCooldown: Duration = .milliseconds(500),
         conditionDefaults: UserDefaults = .standard,
         inventoryLocationDefaults: UserDefaults = InventoryProfile.current.defaults,
         matchArtwork: ScannerMatchArtworkCache? = nil,
         diagnostics: DiagnosticLog? = nil,
         saveCard: SessionService.CardSave? = nil, undoCard: @escaping @MainActor (ScannerAddReceipt, ScanSession, CardList, ModelContext) throws -> Void = {
             try SessionService.undoScannerAdd($0, session: $1, list: $2, context: $3)
         }) {
        let scannerProvider = provider ?? TCGTrackingScannerProvider()
        self.provider = scannerProvider
        self.diagnostics = diagnostics ?? .shared
        self.matchArtwork = matchArtwork ?? (scannerProvider is TCGTrackingScannerProvider ? .shared : nil)
        self.pricing = pricing; self.customSave = saveCard; self.confirmationTimeout = confirmationTimeout
        self.quickActionCooldown = quickActionCooldown; self.undoCard = undoCard
        self.conditionDefaults = conditionDefaults
        scanCondition = Self.savedScanCondition(from: conditionDefaults)
        self.inventoryLocationDefaults = inventoryLocationDefaults
        preferredInventoryLocation = Self.savedInventoryLocation(from: inventoryLocationDefaults)
    }

    static func preferredCondition(_ condition: String?) -> String {
        guard let condition, CatalogOptions.conditions.contains(condition) else { return "Near Mint" }
        return condition
    }

    private static func savedScanCondition(from defaults: UserDefaults) -> String {
        preferredCondition(defaults.string(forKey: scanConditionDefaultsKey))
    }

    func setScanCondition(_ condition: String) {
        guard !saving, !selectionInProgress, CatalogOptions.conditions.contains(condition) else { return }
        scanCondition = condition
        conditionDefaults.set(condition, forKey: Self.scanConditionDefaultsKey)
    }

    func useRescanConditions(_ index: RescanConditionIndex?) {
        guard selected == nil, !saving, !selectionInProgress else { return }
        rescanConditions = index
        refreshRescanCount()
    }

    private func refreshRescanCount() {
        if let rescanConditions, let list = scanDraft?.list ?? actionList {
            rescanConditions.refresh(from: list)
        }
    }

    // A manual correction applies only to this candidate and finish, and
    // must survive late price responses that supply a condition-specific SKU.
    private func conditionKey(_ card: CardCandidate) -> CardIdentity {
        var key = card.identity
        key.skuID = nil
        key.condition = ""
        return key
    }

    func conditionOptions(for card: CardCandidate) -> [RescanConditionOption] {
        guard let rescanConditions, conditionOverrides[conditionKey(card)] == nil else { return [] }
        return rescanConditions.options(for: card)
    }

    private func applyingCondition(to card: CardCandidate) -> CardCandidate {
        guard rescanConditions != nil else { return card.withCondition(selected?.identity.condition ?? scanCondition) }
        if let corrected = conditionOverrides[conditionKey(card)] { return card.withCondition(corrected) }
        let options = conditionOptions(for: card)
        return card.withCondition(options.count == 1 ? options[0].condition : scanCondition)
    }

    func cancelConditionChoice() { conditionRequest = nil }

    func confirmCondition(_ condition: String, request: ConditionRequest, list: CardList, context: ModelContext) {
        guard request.id == conditionRequest?.id, request.reviewID == result?.id,
              !selectionInProgress, !saving, CatalogOptions.conditions.contains(condition),
              let selected, conditionKey(selected) == conditionKey(request.card) else { return }
        conditionRequest = nil
        conditionOverrides[conditionKey(request.card)] = condition
        // Even if this is the normal scanner default, the unresolved match
        // never had a usable quote. Always request this condition's price.
        selectAndAdd(request.card, list: list, context: context, reviewID: request.reviewID, resolvingCondition: true)
    }

    static func preferredLocation(_ rawValue: String?, in locations: [ShowInventoryLocation]? = nil) -> ShowInventoryLocation {
        guard let rawValue, let location = ShowInventoryLocation(rawValue: rawValue),
              locations?.contains(location) ?? true else { return .unassigned }
        return location
    }

    private static func savedInventoryLocation(from defaults: UserDefaults) -> ShowInventoryLocation {
        preferredLocation(defaults.string(forKey: scanInventoryLocationDefaultsKey))
    }

    func updateAvailableInventoryLocations(_ locations: [ShowInventoryLocation]) {
        if locations != availableInventoryLocations { availableInventoryLocations = locations }
    }

    func setScanInventoryLocation(_ location: ShowInventoryLocation) {
        guard scopedInventoryLocation == nil, selected == nil, !saving, !selectionInProgress,
              availableInventoryLocations?.contains(location) ?? true,
              ShowInventoryLocation(rawValue: location.rawValue) != nil else { return }
        preferredInventoryLocation = location
        inventoryLocationDefaults.set(location.rawValue, forKey: Self.scanInventoryLocationDefaultsKey)
    }

    func start(game: String, list: CardList, context: ModelContext, session: ScanSession, draft: ScanBatchDraft? = nil,
               inventoryLocation: ShowInventoryLocation? = nil) {
        guard consumer == nil, !paused, !manualSearchSuspended else { return }
        guard session.isActive, session.listID == list.id, session.game == game else {
            error = BatchFailure.unavailable.localizedDescription; return
        }
        scanCondition = Self.savedScanCondition(from: conditionDefaults)
        preferredInventoryLocation = Self.savedInventoryLocation(from: inventoryLocationDefaults)
        scopedInventoryLocation = inventoryLocation
        self.session = session; actionList = list; scanDraft = draft
        refreshRescanCount()
        diagnostics.record("scanner.start", ["provider": liveProvider == nil ? "mock" : "live"])
        if selected == nil { waitingForRemoval = false; savedRecognitionRef = nil; savedRecognitionEpisode = nil }
        Task { [pricing] in await pricing.prepare() }
        provider.start(game: game)
        let stream = provider.results
        consumer = Task { [weak self] in
            for await scan in stream {
                guard let self, !Task.isCancelled else { return }
                self.receive(scan)
            }
        }
    }
    func receive(_ scan: ScanResult) {
        guard !paused, !manualSearchSuspended, !saving, selected == nil else {
            diagnostics.record("recognition.held", sampleEvery: 5); return
        }
        if !scan.visible { waitingForRemoval = false; savedRecognitionRef = nil; savedRecognitionEpisode = nil; return }
        guard !scan.same, let first = scan.candidates.first else { return }
        if scan.binderIndex != nil {
            guard scan.id != lastBinderCaptureID else { return }
            if onPriceTagCapture != nil {
                guard let draft = binderTagDraft, !draft.isReadingTags,
                      draft.location == scopedInventoryLocation, draft.batch.list.id == session?.listID,
                      !scan.hostedBinderPageImage, scan.priceTagImageData == nil,
                      scan.binderRemainder.allSatisfy({ $0.binderIndex != nil && !$0.hostedBinderPageImage && $0.priceTagImageData == nil })
                else { return }
            }
            lastBinderCaptureID = scan.id
            waitingForRemoval = false; savedRecognitionRef = nil; savedRecognitionEpisode = nil
        } else if waitingForRemoval {
            // The bridge has already settled these full results. A different
            // card uses the normal accepted/tentative gates. After real absence,
            // the normalizer also assigns a new episode even for the same art;
            // its preceding hide can be coalesced by the newest-only stream.
            let changedCard = savedRecognitionRef.map { first.identity.productID != $0 } ?? false
            let newEpisode = savedRecognitionEpisode.map { scan.id != $0 } ?? false
            guard (scan.source != .visual || scan.requestedComparison || first.confidence >= 50), changedCard || newEpisode else { return }
            waitingForRemoval = false; self.savedRecognitionRef = nil; savedRecognitionEpisode = nil
            diagnostics.record("recognition.next_card", ["reason": changedCard ? "different_match" : "new_episode"])
        }
        var firstReview = scan
        firstReview.binderRemainder = []
        firstReview.binderPreview = nil
        clearPage()
        if scan.binderIndex != nil {
            var cards = [firstReview] + scan.binderRemainder
            guard cards.count <= 20, Set(cards.map(\.id)).count == cards.count,
                  cards.allSatisfy({ !$0.candidates.isEmpty && $0.binderRemainder.isEmpty }) else { return }
            // Allocate one timestamp per physical position before the first tap.
            // All stock, saved-list and label paths already use this order.
            let last = (scanDraft?.list ?? actionList)?.orderedCards.last?.addedAt ?? Date.distantPast
            let sessionStart = (scanDraft?.session ?? session)?.startedAt ?? Date.distantPast
            let start = max(Date.now, sessionStart, last).addingTimeInterval(0.02)
            let positions = BinderPosition.positions(for: cards)
            for i in cards.indices {
                cards[i].binderPosition = positions[i]
                cards[i].binderIndex = positions[i].slot
                cards[i].binderCount = positions.last?.slot
                cards[i].pageScanDate = start.addingTimeInterval(Double(positions[i].slot) * 0.02)
            }
            binderPage = BinderReviewPage(reviews: cards, preview: scan.binderPreview)
            firstReview = cards.removeFirst()
            pendingBinderCards = cards
        }
        reviewCaptureMode = liveProvider?.captureMode
        presentReview(firstReview, first: first)
    }

    /// A hosted result only opens an editable review. The normal confirmation
    /// path remains responsible for pricing and adding each physical card.
    @discardableResult
    func reviewHosted(_ detections: [NSPDetection], photo: NSPPhoto, pack: NSPPack, replacing reviewID: UUID?) -> Bool {
        guard consumer != nil, !paused, !manualSearchSuspended, !saving, !selectionInProgress, conditionRequest == nil,
              onPriceTagCapture == nil, liveProvider?.priceTagCaptureEnabled != true,
              let session = scanDraft?.session ?? self.session, session.isActive, let game = session.game,
              session.listID == (scanDraft?.list ?? actionList)?.id, pack.localGame != nil,
              NSPCatalog.pack(forGame: game) == pack, !photo.jpeg.isEmpty, lastHostedPhotoID != photo.id,
              (1...20).contains(detections.count), detections.count == 1 || (photo.binder && reviewID == nil),
              Set(detections.map(\.id)).count == detections.count else { return false }

        var reviews: [ScanResult] = []
        for (index, detection) in detections.enumerated() {
            var products = Set<String>()
            let matches = detection.matches.compactMap { $0.reviewSuggestion(game: game, pack: pack) }
                .filter { products.insert($0.identity.productID).inserted }
            guard let first = matches.first, let lead = detection.matches.first else { return false }
            let accepted = detection.accepted && lead.candidate(game: game, pack: pack)?.identity.productID == first.identity.productID
            reviews.append(ScanResult(id: detection.id, candidates: matches, accepted: accepted, same: false,
                                      capturedImageData: photo.jpeg, source: .hosted,
                                      binderIndex: photo.binder ? index + 1 : nil, binderCount: photo.binder ? detections.count : nil,
                                      hostedProductIDs: products, hostedBinderPageImage: photo.binder,
                                      binderOutline: photo.binder ? detection.outline : nil,
                                      variantFlagged: detection.needsVariantReview))
        }
        var first = reviews.removeFirst()
        if let reviewID {
            guard var local = result, local.id == reviewID, local.source != .hosted,
                  local.priceTagImageData == nil, let selected else { return false }
            local.source = .hosted
            local.accepted = first.accepted
            local.requestedComparison = false
            local.hostedProductIDs = first.hostedProductIDs
            local.variantFlagged = local.variantFlagged || first.variantFlagged
            local.heldLocalProductID = local.candidates.first?.identity.productID
            local.capturedImageData = local.capturedImageData ?? photo.jpeg
            // Keep the user's printing choice and native price evidence for matching
            // products. Distinct local alternatives remain reachable after the check.
            let originals = local.candidates.map { $0.identity.productID == selected.identity.productID ? selected : $0 }
            local.candidates = first.candidates.map { hosted in
                guard var original = originals.first(where: { $0.identity.productID == hosted.identity.productID }) else { return hosted }
                original.printings = Array(Set(original.printings + hosted.printings + [original.identity.printing])).sorted()
                return original
            } + originals.filter { !first.hostedProductIDs.contains($0.identity.productID) }
            result = local
            binderPage?.update(local.id, name: local.candidates.first?.name, check: local.needsVariantReview || !local.accepted)
            resolveHostedPrintings(in: local)
            matchArtwork?.prefetch(local.candidates, quality: CardImageQuality.current())
            if let suggested = local.candidates.first, suggested.identity.productID != selected.identity.productID {
                let next = reviewCandidate(suggested)
                self.selected = next
                confirmed = next.requiresPrintingSelection != true && conditionOptions(for: next).count <= 1
                refreshPrice(forceRefresh: false)
            }
        } else {
            guard result == nil, selected == nil else { return false }
            first.binderRemainder = reviews
            if photo.binder { first.binderPreview = photo.jpeg }
            receive(first)
            guard result?.id == first.id else { return false }
        }
        lastHostedPhotoID = photo.id
        return true
    }

    private func presentReview(_ scan: ScanResult, first: CardCandidate) {
        matchArtwork?.prefetch(scan.candidates, quality: CardImageQuality.current())
        result = scan; candidatePrintings = [:]; chosenPrintings = [:]; restoredInventoryLocation = nil
        conditionOverrides = [:]
        conditionRequest = nil
        let card: CardCandidate
        if let edits = pocketEdits.removeValue(forKey: scan.id) {
            candidatePrintings = edits.printings
            chosenPrintings = edits.chosen
            conditionOverrides = edits.conditions
            card = rescanConditions == nil ? edits.selected : applyingCondition(to: edits.selected)
        } else {
            card = rescanConditions == nil ? first.withCondition(scanCondition) : applyingCondition(to: first)
        }
        selected = card
        resolveHostedPrintings(in: scan)
        confirmed = !card.requiresPrintingSelection.orFalse && conditionOptions(for: card).count <= 1
        error = nil
        refreshPrice(forceRefresh: false)
        diagnostics.record("recognition.result", ["episode": scan.id.uuidString, "candidates": String(scan.candidates.count), "accepted": String(scan.accepted), "confidence": String(Int(first.confidence)), "source": scan.source.rawValue])
    }
    /// Read the local catalog once per page. Apply only exact product matches
    /// to the active pocket, preserving any edits made while the pack loaded.
    private func resolveHostedPrintings(in scan: ScanResult) {
        catalogTask?.cancel()
        catalogRequestID = UUID()
        loadingHostedPrintings = false
        guard scan.source == .hosted, let game = scan.candidates.first?.identity.game else { return }
        applyHostedProducts(to: scan.id)
        var ids = Set<Int>()
        for card in [scan] + pendingBinderCards where card.source == .hosted {
            for ref in card.hostedProductIDs where ref.hasPrefix("p:") {
                if let id = Int(ref.dropFirst(2)), !checkedProducts.contains(id) { ids.insert(id) }
            }
        }
        guard !ids.isEmpty else { return }
        let requestID = catalogRequestID, reviewID = scan.id, productIDs = ids
        loadingHostedPrintings = true
        catalogTask = Task { [weak self] in
            let rows = await CachedCardCatalog.shared.hostedProducts(game: game, ids: productIDs)
            guard let self, !Task.isCancelled, requestID == self.catalogRequestID else { return }
            self.loadingHostedPrintings = false
            guard self.result?.id == reviewID else { return }
            self.checkedProducts.formUnion(productIDs)
            for row in rows.values { self.hostedCatalog[row.identity.productID] = row }
            self.applyHostedProducts(to: reviewID)
        }
    }

    private func applyHostedProducts(to reviewID: UUID) {
        guard !hostedCatalog.isEmpty, var review = result, review.id == reviewID else { return }
        for i in review.candidates.indices {
            let ref = review.candidates[i].identity.productID
            guard review.hostedProductIDs.contains(ref), let row = hostedCatalog[ref] else { continue }
            let choices = Set(review.candidates[i].printings + row.printings)
            review.candidates[i].printings = choices.sorted()
            if review.candidates[i].imageURL == nil { review.candidates[i].imageURL = row.imageURL }
            if selected?.identity.productID == ref, selected?.imageURL == nil {
                selected?.imageURL = row.imageURL
            }
        }
        result = review
        matchArtwork?.prefetch(review.candidates, quality: CardImageQuality.current())
    }

    func stop() {
        if consumer != nil { diagnostics.record("scanner.stop") }
        provider.stop(); consumer?.cancel(); consumer = nil
        // Keep the pending review and price selection across navigation/backgrounding.
    }
    /// Catalog entry pauses recognition in the existing camera document. A real
    /// navigation/background stop still retires that document and its stream.
    @discardableResult func suspendForManualSearch(discardSelection: Bool = false) -> Bool {
        guard !saving, !selectionInProgress, !manualSearchSuspended,
              selected == nil || discardSelection else { return false }
        conditionRequest = nil
        manualSearchSuspended = true
        priceTask?.cancel(); priceRequestID = UUID(); priceLoading = false
        printingOptionsTask?.cancel(); printingOptionsTask = nil
        if discardSelection {
            if let result, result.pageScanDate != nil {
                rememberPocket()
                manualPocket = result
            }
            result = nil; selected = nil; confirmed = false; candidatePrintings = [:]; chosenPrintings = [:]
            restoredInventoryLocation = nil
            waitingForRemoval = false; savedRecognitionRef = nil; savedRecognitionEpisode = nil
            priceMessage = nil; priceConnectionRequired = false; error = nil
        }
        // A binder photo already holds the preview. Catalog entry between its
        // pockets can leave that still held through the entire handoff.
        if manualPocket == nil { provider.suspendForManualSearch() }
        return true
    }
    @discardableResult func suspendForBinderInsertion(at slot: Int) -> Bool {
        guard let current = result, let position = current.binderPosition, binderPage != nil,
              !quickActionCoolingDown, conditionRequest == nil, let list = scanDraft?.list ?? actionList else { return false }
        var dates: [Int: Date] = [:]
        for review in [current] + pendingBinderCards {
            if let index = review.binderIndex { dates[index] = review.pageScanDate }
        }
        var previous = (scanDraft?.session ?? session)?.startedAt
        for row in list.cards {
            if row.binderPageID == position.pageID, let index = row.binderSlot { dates[index] = row.addedAt }
            else { previous = max(previous ?? .distantPast, row.addedAt) }
        }
        guard let placement = BinderPlacement(pageID: position.pageID, slot: slot, dates: dates,
                                               before: previous, after: nil, columns: position.columns),
              suspendForManualSearch(discardSelection: true) else { return false }
        manualInsertion = placement
        return true
    }

    @discardableResult func resumeBinderAfterManualSearch() -> Bool {
        guard manualSearchSuspended, var pocket = manualPocket else { return false }
        manualPocket = nil
        let list = scanDraft?.list ?? actionList
        if let insertion = manualInsertion {
            manualInsertion = nil
            if let row = list?.cards.first(where: { $0.binderPosition == insertion.position &&
                abs($0.addedAt.timeIntervalSince(insertion.date)) < 0.000001 }) {
                additions.removeAll()
                do { try binderTagDraft?.skipBinderPageTag(for: row.id) }
                catch { diagnostics.record("show_inventory.draft_tag_save_failed") }
                binderPage?.insert(insertion, rowID: row.id, name: row.snapshot.name)
                let last = binderPage?.pockets.last?.index
                func reindex(_ review: inout ScanResult) {
                    guard let index = review.binderIndex else { return }
                    let slot = insertion.shifted(index)
                    review.binderPosition = BinderPosition(pageID: insertion.position.pageID, slot: slot,
                                                           columns: insertion.position.columns)
                    review.binderIndex = slot
                    review.binderCount = last
                }
                reindex(&pocket)
                for index in pendingBinderCards.indices { reindex(&pendingBinderCards[index]) }
                refreshRescanCount()
            }
            // Search inserted a separate card (or was cancelled). Restore the
            // seller's current selection and continue with the same detection.
            guard let first = pocket.candidates.first else { return false }
            manualSearchSuspended = false
            presentReview(pocket, first: first)
            return true
        }
        let saved = pocket.pageScanDate.flatMap { date in
            list?.cards.first { $0.binderPosition == pocket.binderPosition && abs($0.addedAt.timeIntervalSince(date)) < 0.000001 }
        }
        guard let saved else {
            // Closing Search without saving is not an instruction to skip this pocket.
            guard let first = pocket.candidates.first else { return false }
            manualSearchSuspended = false
            presentReview(pocket, first: first)
            return true
        }
        // This manual insertion may sort ahead of the previous confirmation.
        // Retire its quick actions, even when the tail of the list is unchanged.
        additions.removeAll()
        do { try binderTagDraft?.skipBinderPageTag(for: saved.id) }
        catch { diagnostics.record("show_inventory.draft_tag_save_failed") }
        binderPage?.complete(pocket.id, as: .added, name: saved.snapshot.name)
        pocketEdits[pocket.id] = nil
        if pendingBinderCards.isEmpty { clearPage(); return false }
        refreshRescanCount()
        manualSearchSuspended = false
        return advanceBinderReview()
    }
    func didInsertSavedPocket() {
        additions.removeAll()
        refreshRescanCount()
    }

    func resumeAfterManualSearch() {
        guard manualSearchSuspended, manualPocket == nil, pendingBinderCards.isEmpty else { return }
        refreshRescanCount()
        manualSearchSuspended = false
        // A background stop requires start's session validation and a new
        // stream; dismissing catalog entry alone cannot resurrect capture.
        if consumer != nil, !paused { provider.resumeAfterManualSearch() }
    }
    func togglePause(game: String, list: CardList, context: ModelContext, session: ScanSession) {
        paused.toggle()
        if paused { stop() }
        else { start(game: game, list: scanDraft?.list ?? list, context: context,
                     session: scanDraft?.session ?? session, draft: scanDraft, inventoryLocation: scopedInventoryLocation) }
    }
    /// A catalog choice is never inserted into the visual ranking. Keep the
    /// original lead for camera release, undo and recognition diagnostics.
    var patternVersions: [CardCandidate] {
        guard let result else { return [] }
        return PokemonPatternCatalog.versions(for: result)
    }

    private func availableMatch(_ productID: String) -> CardCandidate? {
        result?.candidates.first { $0.identity.productID == productID }
            ?? patternVersions.first { $0.identity.productID == productID }
    }

    func choose(_ candidate: CardCandidate) {
        guard !selectionInProgress, !saving, conditionRequest == nil else { return }
        guard result == nil || availableMatch(candidate.identity.productID)?.id == candidate.id else { return }
        let card = reviewCandidate(candidate)
        selected = card; confirmed = card.requiresPrintingSelection != true && conditionOptions(for: card).count <= 1
        refreshPrice(forceRefresh: false)
    }

    /// The frozen match order stays intact while printing choices follow each product.
    func reviewCandidate(_ candidate: CardCandidate) -> CardCandidate {
        if let selected, selected.identity.productID == candidate.identity.productID { return selected }
        var card = candidate
        if let printing = chosenPrintings[candidate.identity.productID] {
            card.identity.printing = printing
            card.identity.skuID = nil
            card.marketPrice = nil
            card.marketPriceMetadata = nil
            card.requiresPrintingSelection = false
        }
        return applyingCondition(to: card)
    }

    func selectAndAdd(_ candidate: CardCandidate, list: CardList, context: ModelContext, reviewID: UUID? = nil) {
        selectAndAdd(candidate, list: list, context: context, reviewID: reviewID, resolvingCondition: false)
    }

    private func selectAndAdd(_ candidate: CardCandidate, list: CardList, context: ModelContext,
                              reviewID: UUID?, resolvingCondition: Bool) {
        guard !selectionInProgress, !saving, conditionRequest == nil, (scanDraft?.session ?? session)?.isActive == true,
              reviewID == nil || reviewID == result?.id,
              let result, let match = availableMatch(candidate.identity.productID) else { return }
        // Printing and a returned SKU change the draft's Identifiable ID. Match
        // its stable product to the frozen result, then keep the user's edits.
        var card = reviewCandidate(match)
        guard !card.identity.printing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error = printings(for: match).isEmpty
                ? "No verified printing is available. Use Search Manually to check this product."
                : "Choose this product’s printing before adding."
            return
        }
        if resolvingCondition { card = applyingCondition(to: card) }
        let choices = conditionOptions(for: card)
        if choices.count > 1 {
            selected = card
            confirmed = false
            conditionRequest = ConditionRequest(reviewID: result.id, card: card, options: choices)
            refreshPrice(forceRefresh: false)
            return
        }
        card.requiresPrintingSelection = false
        let alreadyQuoted = !resolvingCondition && !priceLoading && selected?.identity.productID == card.identity.productID &&
            selected?.identity.printing == card.identity.printing && selected?.identity.condition == card.identity.condition
        selected = card; confirmed = true; selectionInProgress = true
        if let index = result.candidates.firstIndex(where: { $0.identity.productID == match.identity.productID }) {
            diagnostics.record("recognition.selected", ["candidate_index": String(index)])
        }
        let inventoryLocation = scanInventoryLocation
        pendingConfirmation = { [weak self] in
            guard let self else { return }
            self.addSelected(list: list, context: context, inventoryLocation: inventoryLocation)
            self.selectionInProgress = false
        }
        if alreadyQuoted { finishPendingConfirmation() }
        else {
            refreshPrice(forceRefresh: false)
            let timeout = confirmationTimeout
            confirmationDeadline = Task { [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                guard let self, !Task.isCancelled, self.pendingConfirmation != nil else { return }
                self.priceTask?.cancel(); self.priceRequestID = UUID(); self.priceLoading = false
                self.selected?.marketPrice = nil; self.selected?.identity.skuID = nil; self.selected?.marketPriceMetadata = nil
                self.priceMessage = "Price unavailable."
                self.diagnostics.record("pricing.confirmation_timeout")
                self.finishPendingConfirmation()
            }
        }
    }
    private func finishPendingConfirmation() {
        confirmationDeadline?.cancel(); confirmationDeadline = nil
        let confirmation = pendingConfirmation
        pendingConfirmation = nil
        confirmation?()
    }
    func confirmPrinting() {
        guard selected?.identity.printing.isEmpty == false else { return }
        selected?.requiresPrintingSelection = false
        confirmed = selected.map { conditionOptions(for: $0).count <= 1 } ?? false
    }
    func changePrinting(_ printing: String) {
        guard let selected else { return }
        changePrinting(printing, for: selected)
    }
    func printings(for candidate: CardCandidate) -> [String] {
        let card = reviewCandidate(candidate)
        let catalog = candidatePrintings[candidate.identity.productID] ?? []
        let hosted = result?.hostedProductIDs.contains(candidate.identity.productID) == true
            ? result?.candidates.first { $0.identity.productID == candidate.identity.productID }?.printings ?? [] : []
        return Set((catalog.isEmpty ? card.printings : catalog) + hosted + [card.identity.printing])
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.sorted()
    }
    /// A visible match menu edits that candidate without confirming or saving it.
    /// Printing labels belong to a product; never carry a finish to another match.
    func changePrinting(_ printing: String, for candidate: CardCandidate) {
        guard !selectionInProgress, !saving, conditionRequest == nil,
              result == nil || availableMatch(candidate.identity.productID) != nil else { return }
        var card = reviewCandidate(candidate)
        card.printings = printings(for: candidate)
        guard !printing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              card.printings.contains(printing) || printing == card.identity.printing else { return }
        card.identity.printing = printing
        card.identity.skuID = nil; card.marketPrice = nil; card.requiresPrintingSelection = false
        if rescanConditions != nil { card = applyingCondition(to: card) }
        chosenPrintings[candidate.identity.productID] = printing
        selected = card; confirmed = conditionOptions(for: card).count <= 1; refreshPrice(forceRefresh: false)
    }
    func changeCondition(_ condition: String, for candidate: CardCandidate? = nil) {
        if let candidate {
            guard rescanConditions != nil, !selectionInProgress, !saving, conditionRequest == nil,
                  CatalogOptions.conditions.contains(condition),
                  availableMatch(candidate.identity.productID)?.id == candidate.id else { return }
            selected = reviewCandidate(candidate)
        }
        guard !selectionInProgress, !saving, conditionRequest == nil, let card = selected,
              CatalogOptions.conditions.contains(condition) else { return }
        if rescanConditions != nil {
            conditionOverrides[conditionKey(card)] = condition
            confirmed = card.requiresPrintingSelection != true
        }
        selected = card.withCondition(condition)
        refreshPrice(forceRefresh: false)
    }
    /// A source change keeps the frozen physical card and selections, but the
    /// previous provider's quote and any queued confirmation must be retired.
    func pricingSourceChanged() {
        guard !saving else { return }
        pendingConfirmation = nil; confirmationDeadline?.cancel(); confirmationDeadline = nil
        selectionInProgress = false; candidatePrintings = [:]
        if selected != nil { refreshPrice(forceRefresh: true) }
        else {
            priceTask?.cancel(); priceRequestID = UUID(); priceLoading = false
            printingOptionsTask?.cancel(); printingOptionsTask = nil; priceConnectionRequired = false
        }
    }
    func refreshPrice(forceRefresh: Bool = true) {
        printingOptionsTask?.cancel(); printingOptionsTask = nil
        priceTask?.cancel(); priceRequestID = UUID()
        priceConnectionRequired = false
        guard var card = selected else { return }
        // Never retain a quote for a previous printing or condition.
        card.marketPrice = nil; card.identity.skuID = nil; card.marketPriceMetadata = nil; selected = card
        guard !card.identity.printing.isEmpty, conditionOptions(for: card).count <= 1 else {
            priceLoading = false; priceMessage = nil
            return
        }
        let requestID = priceRequestID
        let requestCard = card
        let frozenCandidates = result?.candidates ?? [requestCard]
        diagnostics.record("pricing.started")
        priceLoading = true; priceMessage = nil
        priceTask = Task { [weak self, pricing] in
            do {
                let details = try await pricing.details(for: requestCard, candidates: frozenCandidates, forceRefresh: forceRefresh)
                guard let self, !Task.isCancelled, self.priceRequestID == requestID, self.selected?.identity == requestCard.identity else { return }
                let quote = details.quote
                let frozenRefs = Set(self.result?.candidates.map { $0.identity.productID } ?? [])
                for (ref, printings) in details.printingsByProduct where frozenRefs.contains(ref) && !printings.isEmpty {
                    self.candidatePrintings[ref] = printings
                }
                if !details.printings.isEmpty { self.selected?.printings = details.printings }
                self.selected?.marketPrice = quote?.marketPrice
                self.selected?.identity.skuID = quote?.skuID
                self.selected?.marketPriceMetadata = quote?.marketPrice == nil ? nil : details.metadata
                self.priceLoading = false
                self.diagnostics.record("pricing.finished", ["priced": String(quote?.marketPrice != nil),
                    "source": details.metadata?.source.rawValue ?? "unspecified"])
                self.priceMessage = quote?.marketPrice == nil ? "Market value unavailable for this printing and condition." : nil
                self.finishPendingConfirmation()
                if self.priceRequestID == requestID, details.metadata?.source == .openAPI {
                    self.prefetchPrintingOptions(for: frozenCandidates, requestID: requestID)
                }
            } catch {
                guard let self, !Task.isCancelled, self.priceRequestID == requestID else { return }
                self.priceLoading = false
                self.diagnostics.record("pricing.failed", ServiceDiagnosticFields.failure(error))
                self.priceMessage = (error as? MarketPricingFailure)?.errorDescription
                    ?? (error as? OpenAPIPricingFailure)?.errorDescription
                    ?? "Price unavailable. You can still add the card."
                if let failure = error as? MarketPricingFailure, case .accessRejected = failure {
                    self.priceConnectionRequired = true
                }
                self.finishPendingConfirmation()
            }
        }
    }
    /// Other reprints can belong to different sets. Their printing menus load
    /// independently after the selected price so they never delay confirmation.
    private func prefetchPrintingOptions(for candidates: [CardCandidate], requestID: UUID) {
        guard selected != nil, let reviewID = result?.id else { return }
        let missing = candidates.prefix(5).filter {
            $0.identity.productID != selected?.identity.productID && candidatePrintings[$0.identity.productID] == nil
        }.map(reviewCandidate)
        guard !missing.isEmpty else { return }
        printingOptionsTask = Task { [weak self, pricing] in
            for candidate in missing {
                guard !Task.isCancelled, let self, self.priceRequestID == requestID,
                      self.result?.id == reviewID, self.selected != nil else { return }
                do {
                    let details = try await pricing.details(for: candidate, candidates: [candidate], forceRefresh: false)
                    guard !Task.isCancelled, self.priceRequestID == requestID,
                          self.result?.id == reviewID, self.selected != nil else { return }
                    if !details.printings.isEmpty { self.candidatePrintings[candidate.identity.productID] = details.printings }
                } catch {
                    guard !Task.isCancelled, self.priceRequestID == requestID else { return }
                    self.diagnostics.record("pricing.printing_options_failed", ["provider": "openapi"])
                }
            }
        }
    }
    /// Visiting the website keeps the physical-card review and invalidates old quotes.
    @discardableResult func suspendForPricingConnection() -> Bool {
        guard !selectionInProgress, !saving else { return false }
        priceTask?.cancel(); priceRequestID = UUID(); priceLoading = false
        printingOptionsTask?.cancel(); printingOptionsTask = nil
        selected?.marketPrice = nil; selected?.identity.skuID = nil; selected?.marketPriceMetadata = nil
        stop()
        return true
    }
    func addSelected(list: CardList, context: ModelContext) {
        addSelected(list: list, context: context, inventoryLocation: scanInventoryLocation)
    }

    private func addSelected(list: CardList, context: ModelContext, inventoryLocation: ShowInventoryLocation?) {
        let list = scanDraft?.list ?? list
        guard confirmed, !saving, !priceLoading, conditionRequest == nil, let selected,
              !selected.identity.printing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, conditionOptions(for: selected).count <= 1,
              let session = scanDraft?.session ?? self.session else { return }
        saving = true
        defer { saving = false }
        // A hosted check can change the top suggestion while the local camera
        // still waits for the original recognized physical card to leave the frame.
        let originalRef = result?.heldLocalProductID ?? result?.candidates.first?.identity.productID
        let recognitionRef = originalRef ?? selected.identity.productID
        let episode = result?.id
        let previousIDs = Set(list.cards.map(\.id)), previousRef = session.lastConsumedRecognitionRef
        let review = result, printingChoices = candidatePrintings
        let placement = review?.binderPosition.flatMap { position in
            review?.pageScanDate.map { BinderPlacement(position: position, date: $0) }
        }
        let saveCard = customSave ?? SessionService.scannerSave(at: review?.pageScanDate, placement: placement)
        do {
            let savedSession: ScanSession, savedList: CardList
            if let draft = scanDraft {
                try SessionService.commitDraft(draft, card: selected, context: context,
                    recognitionRef: originalRef, inventoryLocation: inventoryLocation, saveCard: saveCard)
                savedSession = draft.session; savedList = draft.list
                self.session = savedSession; actionList = savedList
            } else {
                try SessionService.withScanSave(session: session, list: list, context: context) {
                    try saveCard(selected, session, list, context, originalRef, inventoryLocation)
                }
                savedSession = session; savedList = list
            }
            let choiceID = recordVisualChoice(in: review, selected: selected)
            rememberAddition(previousIDs: previousIDs, previousRef: previousRef, list: savedList,
                             session: savedSession, review: review, printings: printingChoices, choiceID: choiceID)
            if let review { binderPage?.complete(review.id, as: .added, name: selected.name) }
            if !advanceBinderReview() {
                clearPage()
                // Only a committed transaction releases the review snapshot.
                priceTask?.cancel(); priceRequestID = UUID()
                result = nil; candidatePrintings = [:]; chosenPrintings = [:]
                restoredInventoryLocation = nil
                self.selected = nil; confirmed = false; priceMessage = nil; priceConnectionRequired = false
                waitingForRemoval = true; savedRecognitionRef = recognitionRef; savedRecognitionEpisode = episode; error = nil
                if let liveProvider, liveProvider.captureMode == .live {
                    liveProvider.releaseReview(recognitionRef: recognitionRef)
                }
            }
            coolDownQuickActions()
            diagnostics.record("add.saved", ["priced": String(selected.marketPrice != nil)])
            if UserDefaults.standard.object(forKey: "haptics") as? Bool ?? true {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            if UserDefaults.standard.bool(forKey: "sound") { AudioServicesPlaySystemSound(1104) }
        } catch {
            self.error = "The card was not saved. Your selection is kept; tap your match again to retry."
            diagnostics.failure("persistence.failed", error)
        }
    }
    /// Confirms a separate physical copy with the last committed quote and current destination.
    func addAnotherCopy(list: CardList, context: ModelContext) {
        let list = scanDraft?.list ?? list
        guard canAddAnotherCopy, let last = currentAddition, let session,
              last.receipt.listID == list.id else { return }
        saving = true
        defer { saving = false }
        let location = scanInventoryLocation
        let previousIDs = Set(list.cards.map(\.id)), previousRef = session.lastConsumedRecognitionRef
        do {
            try SessionService.withScanSave(session: session, list: list, context: context) {
                let saveCard = self.customSave ?? SessionService.scannerSave(at: nil)
                try saveCard(last.receipt.card, session, list, context, last.receipt.consumedRecognitionRef, location)
            }
            rememberAddition(previousIDs: previousIDs, previousRef: previousRef, list: list,
                             session: session, review: nil, printings: [:])
            error = nil; coolDownQuickActions()
            diagnostics.record("add.copy_saved", ["priced": String(last.receipt.card.marketPrice != nil)])
        } catch {
            self.error = "The copy was not saved. Tap Add Another Copy to retry."
            diagnostics.failure("persistence.copy_failed", error)
        }
    }
    /// Undo is available only for this scanner's latest unchanged physical row.
    /// A scanned match reopens for correction; undoing a copy stays camera-ready.
    func undoLastAdd(list: CardList, context: ModelContext) {
        let list = scanDraft?.list ?? list
        guard canUndoLastAdd, let last = currentAddition, let session,
              last.receipt.listID == list.id else { return }
        saving = true
        defer { saving = false }
        do {
            try undoCard(last.receipt, session, list, context)
            refreshRescanCount()
            additions.removeLast()
            error = nil; coolDownQuickActions()
            if var review = last.review {
                // Undo restores one saved card. Its original page is already closed.
                if review.binderIndex != nil { restoredBinderReviewID = review.id }
                review.binderIndex = nil
                review.binderCount = nil
                if let choiceID = last.choiceID {
                    diagnostics.record("recognition.choice_undone", ["choice_id": choiceID.uuidString, "episode": review.id.uuidString])
                }
                reviewCaptureMode = last.captureMode
                matchArtwork?.prefetch(review.candidates, quality: CardImageQuality.current())
                confirmationDeadline?.cancel(); confirmationDeadline = nil; pendingConfirmation = nil
                priceTask?.cancel(); priceRequestID = UUID(); priceLoading = false
                conditionRequest = nil; conditionOverrides = [:]
                if rescanConditions != nil {
                    conditionOverrides[conditionKey(last.receipt.card)] = last.receipt.card.identity.condition
                }
                result = review; selected = last.receipt.card; confirmed = true
                restoredInventoryLocation = .some(last.receipt.inventoryLocation)
                candidatePrintings = last.printings
                chosenPrintings = last.chosenPrintings
                resolveHostedPrintings(in: review)
                waitingForRemoval = false; savedRecognitionRef = nil; savedRecognitionEpisode = nil
                priceMessage = nil; priceConnectionRequired = false
                refreshPrice(forceRefresh: false)
            }
            diagnostics.record("add.undone")
        } catch {
            self.error = "The card could not be undone. It is still saved; tap Undo Last Add to retry."
            diagnostics.failure("persistence.undo_failed", error)
        }
    }

    @discardableResult
    func deleteScannedRow(_ item: InventoryCard, session: ScanSession, list: CardList, context: ModelContext) -> Bool {
        let session = scanDraft?.session ?? session
        let list = scanDraft?.list ?? list
        guard session.isActive, !saving, !selectionInProgress, selected == nil else { return false }
        let rowID = item.id
        saving = true
        defer { saving = false }
        do {
            try SessionService.removeScannedRow(item, from: list, session: session, context: context)
            refreshRescanCount()
            // Older quick actions rely on a contiguous chain of saved additions.
            // Newer rows keep their own Undo and Add Another Copy actions.
            if let index = additions.firstIndex(where: { $0.receipt.inventoryID == rowID }) {
                additions.removeSubrange(...index)
            }
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func recordVisualChoice(in review: ScanResult?, selected: CardCandidate) -> UUID? {
        guard diagnostics.enabled, !(provider is MockScannerProvider),
              let review, review.source == .visual, (1...5).contains(review.candidates.count),
              let first = review.candidates.first,
              let index = review.candidates.firstIndex(where: { $0.identity.productID == selected.identity.productID }) else { return nil }
        let picked = review.candidates[index]
        guard first.confidence.isFinite, picked.confidence.isFinite else { return nil }
        func score(_ confidence: Double) -> String { String(Int(min(100, max(0, confidence)).rounded())) }
        let choiceID = UUID()
        var fields = [
            "choice_id": choiceID.uuidString, "episode": review.id.uuidString, "source": review.source.rawValue,
            "candidate_index": String(index), "candidates": String(review.candidates.count),
            "first_confidence": score(first.confidence), "selected_confidence": score(picked.confidence),
            "accepted": String(review.accepted)
        ]
        if let reviewCaptureMode { fields["capture_mode"] = reviewCaptureMode.rawValue }
        diagnostics.record("recognition.choice", fields)
        return choiceID
    }

    private func rememberAddition(previousIDs: Set<UUID>, previousRef: String?, list: CardList,
                                  session: ScanSession, review: ScanResult?, printings: [String: [String]], choiceID: UUID? = nil) {
        actionList = list
        guard let row = list.cards.first(where: { !previousIDs.contains($0.id) }), row.quantity == 1 else {
            refreshRescanCount()
            return
        }
        rescanConditions?.record(row)
        // Keep a small undo history without retaining a JPEG for every scanned card.
        for index in additions.indices {
            additions[index].review?.capturedImageData = nil
            additions[index].review?.priceTagImageData = nil
        }
        if let review, review.binderIndex != nil || review.id == restoredBinderReviewID {
            do { try binderTagDraft?.skipBinderPageTag(for: row.id) }
            catch { diagnostics.record("show_inventory.draft_tag_save_failed") }
        } else if let image = review?.priceTagImageData {
            onPriceTagCapture?(row.id, image)
        }
        additions.append(SavedAddition(receipt: ScannerAddReceipt(item: row, session: session, list: list,
            previousRecognitionRef: previousRef, pageInsertion: review?.pageScanDate != nil), review: review, printings: printings,
            chosenPrintings: review == nil ? [:] : chosenPrintings,
            captureMode: review == nil ? nil : reviewCaptureMode, choiceID: choiceID))
        if additions.count > 20 { additions.removeFirst(additions.count - 20) }
    }
    private func coolDownQuickActions() {
        quickActionTask?.cancel(); quickActionTask = nil
        guard quickActionCooldown > .zero else { quickActionCoolingDown = false; return }
        quickActionCoolingDown = true
        let delay = quickActionCooldown
        quickActionTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.quickActionCoolingDown = false; self.quickActionTask = nil
        }
    }
    private func clearPage() {
        pendingBinderCards.removeAll()
        hostedCatalog.removeAll()
        checkedProducts.removeAll()
        pocketEdits.removeAll()
        binderPage = nil
        manualPocket = nil
        manualInsertion = nil
        catalogTask?.cancel()
        catalogRequestID = UUID()
        loadingHostedPrintings = false
    }

    private func rememberPocket() {
        guard let result, let selected else { return }
        pocketEdits[result.id] = PocketEdits(selected: selected, printings: candidatePrintings,
            chosen: chosenPrintings, conditions: conditionOverrides)
    }

    func selectBinderPocket(_ id: UUID, from currentID: UUID) {
        guard let current = result, current.id == currentID, current.binderIndex != nil,
              (scanDraft?.session ?? session)?.isActive == true,
              !selectionInProgress, !saving, !quickActionCoolingDown, !manualSearchSuspended,
              conditionRequest == nil, let index = pendingBinderCards.firstIndex(where: { $0.id == id }),
              let first = pendingBinderCards[index].candidates.first else { return }
        rememberPocket()
        let next = pendingBinderCards.remove(at: index)
        pendingBinderCards.append(current)
        pendingBinderCards.sort { ($0.binderIndex ?? 0) < ($1.binderIndex ?? 0) }
        presentReview(next, first: first)
    }

    private func advanceBinderReview() -> Bool {
        guard !pendingBinderCards.isEmpty else { return false }
        let next = pendingBinderCards.removeFirst()
        guard let first = next.candidates.first else {
            pendingBinderCards.removeAll()
            return false
        }
        presentReview(next, first: first)
        return true
    }

    func skipBinderCard() {
        guard result?.binderIndex != nil, !selectionInProgress, !saving, !quickActionCoolingDown else { return }
        if let result { binderPage?.complete(result.id, as: .skipped) }
        if advanceBinderReview() { coolDownQuickActions() }
        else { scanNextCard() }
    }

    func scanNextCard() {
        clearPage()
        conditionRequest = nil; conditionOverrides = [:]
        confirmationDeadline?.cancel(); confirmationDeadline = nil
        pendingConfirmation = nil; selectionInProgress = false
        // Intentional re-arm allows a second identical physical copy without identity merging.
        priceTask?.cancel(); priceRequestID = UUID(); priceLoading = false
        printingOptionsTask?.cancel(); printingOptionsTask = nil
        result = nil; candidatePrintings = [:]; chosenPrintings = [:]; selected = nil; confirmed = false
        restoredInventoryLocation = nil
        waitingForRemoval = false; savedRecognitionRef = nil; savedRecognitionEpisode = nil; priceMessage = nil; priceConnectionRequired = false; error = nil
        if let liveProvider, liveProvider.captureMode == .live { liveProvider.resetRecognition() }
        diagnostics.record("recognition.rearmed")
    }
}

private extension Optional where Wrapped == Bool {
    var orFalse: Bool { self ?? false }
}
