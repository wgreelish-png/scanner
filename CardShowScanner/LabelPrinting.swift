import Foundation
import Observation

enum InventoryLabelStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case priceOnly, cardDetails
    var id: Self { self }
    var title: String { self == .priceOnly ? "PokéDen price" : "Card details" }
}

enum LabelPricePosition: String, Codable, CaseIterable, Identifiable, Sendable {
    case left, right
    var id: Self { self }
    var title: String { self == .left ? "Price Left" : "Price Right" }
}

/// One bounded summary per preparation action; artwork and card details never
/// enter diagnostics. Nested durations explain the total and are not additive
/// to it. All timing uses the monotonic clock rather than wall-clock dates.
@MainActor struct LabelPreparationMetrics {
    enum Kind: String { case inventory, custom }
    enum Stage: String { case preview, queue }
    enum Phase: String { case completed, failed, reusedQueue = "reused_queue" }
    enum Work { case render, approvalSave, queueSave }

    private let clock = ContinuousClock()
    private let started = ContinuousClock().now
    private(set) var renderCount = 0
    private(set) var rasterReuseCount = 0
    private var renderMilliseconds = 0
    private var approvalSaveMilliseconds = 0
    private var queueSaveMilliseconds = 0

    mutating func measure<T>(_ work: Work, _ action: () throws -> T) rethrows -> T {
        let beginning = clock.now
        if case .render = work { renderCount += 1 }
        defer {
            let elapsed = Self.milliseconds(beginning.duration(to: clock.now))
            switch work {
            case .render: renderMilliseconds = min(3_600_000, renderMilliseconds + elapsed)
            case .approvalSave: approvalSaveMilliseconds = min(3_600_000, approvalSaveMilliseconds + elapsed)
            case .queueSave: queueSaveMilliseconds = min(3_600_000, queueSaveMilliseconds + elapsed)
            }
        }
        return try action()
    }

    mutating func reusedRaster() { rasterReuseCount = min(250, rasterReuseCount + 1) }

    func record(kind: Kind, stage: Stage, phase: Phase, total: Int) {
        DiagnosticLog.shared.record("label.preparation_summary", [
            "preparation_kind": kind.rawValue, "preparation_stage": stage.rawValue, "phase": phase.rawValue,
            "total": String(max(0, min(250, total))), "render_count": String(min(250, renderCount)),
            "raster_reuse_count": String(rasterReuseCount),
            "preparation_elapsed_ms": String(Self.milliseconds(started.duration(to: clock.now))),
            "render_elapsed_ms": String(renderMilliseconds), "approval_save_ms": String(approvalSaveMilliseconds),
            "queue_save_ms": String(queueSaveMilliseconds)
        ])
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        guard parts.seconds < 3_600 else { return 3_600_000 }
        return max(0, Int(parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000))
    }
}

/// Manual presets retain their original JSON strings. Detected stock carries
/// its own immutable measurements so saved queues never depend on a later
/// catalog lookup or the currently connected roll.
struct InventoryLabelSize: Codable, CaseIterable, Hashable, Identifiable, Sendable {
    private let preset: String?
    let product: NiimbotLabelProduct?
    static let small30x14 = Self(preset: "small30x14")
    static let medium40x12 = Self(preset: "medium40x12")
    static let small30x15 = Self(preset: "small30x15")
    static let large50x14 = Self(preset: "large50x14")
    static let allCases: [Self] = [.small30x14, .medium40x12, .small30x15, .large50x14]

    private init(preset: String) { self.preset = preset; product = nil }
    init(product: NiimbotLabelProduct) throws {
        guard (1...800).contains(product.geometry.feedDots), product.geometry.headDots == 96 else {
            throw NiimbotLabelCatalogFailure.invalidProduct
        }
        preset = nil; self.product = product
    }
    init?(rawValue: String) {
        guard let value = Self.allCases.first(where: { $0.preset == rawValue }) else { return nil }
        self = value
    }

    var id: Self { self }
    var rawValue: String {
        if let preset { return preset }
        guard let product else { return "" }
        // Existing preparation caches use this identity. Include the complete
        // profile, not just its barcode, so changed geometry cannot reuse art.
        let values = [product.width, product.height, Double(product.rotation), Double(product.paperType), Double(product.flags)]
            + product.inputAreas.flatMap { [$0.x, $0.y, $0.width, $0.height] }
        return "stock:" + product.code + ":" + values.map { String($0) }.joined(separator: ":")
    }
    var geometry: LabelPrintGeometry? { product?.geometry }
    var title: String {
        if let product {
            func value(_ number: Double) -> String {
                number.rounded() == number ? String(Int(number)) : String(number)
            }
            return "\(value(product.width)) × \(value(product.height)) mm"
        }
        switch preset {
        case "medium40x12": return "40 × 12 mm"
        case "small30x15": return "30 × 15 mm"
        case "large50x14": return "50 × 14 mm"
        default: return "30 × 14 mm"
        }
    }
    var feedDots: Int {
        if let geometry { return geometry.feedDots }
        switch preset {
        case "medium40x12": return 320
        case "large50x14": return 400
        default: return 240
        }
    }
    var headDots: Int { 96 }

    private enum CodingKeys: String, CodingKey { case product }
    init(from decoder: Decoder) throws {
        if let value = try? decoder.singleValueContainer().decode(String.self) {
            guard let preset = Self(rawValue: value) else { throw NiimbotLabelCatalogFailure.invalidProduct }
            self = preset
        } else {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(product: values.decode(NiimbotLabelProduct.self, forKey: .product))
        }
    }
    func encode(to encoder: Encoder) throws {
        if let preset {
            var value = encoder.singleValueContainer(); try value.encode(preset)
        } else {
            var value = encoder.container(keyedBy: CodingKeys.self); try value.encode(product, forKey: .product)
        }
    }
}

/// RFID detection applies to this connection only. It never overwrites the
/// remembered manual paper choice or the independently saved price position.
@MainActor @Observable final class LabelPaperPreferences {
    static let shared: LabelPaperPreferences = {
        let fixture = ProcessInfo.processInfo.arguments.first(where: {
            $0.hasPrefix("--show-transactions-fixture-id=")
        }).map { String($0.dropFirst("--show-transactions-fixture-id=".count)) }
        let key = fixture.map { "niimbotLabelSize.fixture." + $0 } ?? "niimbotLabelSize"
        let positionKey = fixture.map { "niimbotLabelPricePosition.fixture." + $0 } ?? "niimbotLabelPricePosition"
        return LabelPaperPreferences(defaults: .standard, key: key, pricePositionKey: positionKey)
    }()

    private(set) var manualSize: InventoryLabelSize
    private(set) var detectedProduct: NiimbotLabelProduct?
    private(set) var pricePosition: LabelPricePosition
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String
    @ObservationIgnored private let pricePositionKey: String

    convenience init(defaults: UserDefaults = .standard) {
        self.init(defaults: defaults, key: "niimbotLabelSize", pricePositionKey: "niimbotLabelPricePosition")
    }

    private init(defaults: UserDefaults, key: String, pricePositionKey: String) {
        self.defaults = defaults
        self.key = key
        self.pricePositionKey = pricePositionKey
        manualSize = defaults.string(forKey: key).flatMap(InventoryLabelSize.init(rawValue:)) ?? .small30x14
        pricePosition = defaults.string(forKey: pricePositionKey).flatMap(LabelPricePosition.init(rawValue:)) ?? .right
    }

    var size: InventoryLabelSize {
        if let detectedProduct, let size = try? InventoryLabelSize(product: detectedProduct) { return size }
        return manualSize
    }

    var availableSizes: [InventoryLabelSize] {
        if size.product != nil { return InventoryLabelSize.allCases + [size] }
        return InventoryLabelSize.allCases
    }

    func updateDetectedProduct(_ product: NiimbotLabelProduct?) {
        detectedProduct = product
    }

    func select(_ size: InventoryLabelSize) {
        guard detectedProduct == nil, Self.isManual(size) else { return }
        manualSize = size
        defaults.set(size.rawValue, forKey: key)
    }

    private static func isManual(_ size: InventoryLabelSize) -> Bool { InventoryLabelSize.allCases.contains(size) }

    func selectPricePosition(_ position: LabelPricePosition) {
        pricePosition = position
        defaults.set(position.rawValue, forKey: pricePositionKey)
    }
}

/// Identification for matching a physical sticker after printing. The card can
/// be edited, moved or sold before the user returns to the printed order.
struct LabelCardDetails: Codable, Equatable, Sendable {
    let game: String
    let set: String
    let number: String
    let printing: String
    let condition: String
    let language: String
    private let artwork: URL?

    init(card: CardCandidate) {
        game = InventoryLabelDraft.singleLine(card.identity.game, maximumCharacters: 100)
        set = InventoryLabelDraft.singleLine(card.set, maximumCharacters: 300)
        number = InventoryLabelDraft.singleLine(card.number, maximumCharacters: 100)
        printing = InventoryLabelDraft.singleLine(card.identity.printing, maximumCharacters: 150)
        condition = InventoryLabelDraft.shortCondition(card.identity.condition)
        language = InventoryLabelDraft.singleLine(card.identity.language, maximumCharacters: 100)
        artwork = Self.catalogArtwork(card.imageURL)
    }

    var summary: String {
        let collector = number.isEmpty || number.hasPrefix("#") ? number : "#" + number
        return [set, collector, printing, condition, language].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    // Printing screens only consult the artwork cache. Never save credentials,
    // query strings, file URLs or image bytes in a receipt.
    private static func catalogArtwork(_ url: URL?) -> URL? {
        guard let url, url.absoluteString.utf8.count <= 2_048, url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return nil }
        return url
    }

    var imageURL: URL? { Self.catalogArtwork(artwork) }

    var isValid: Bool {
        game.count <= 100 && set.count <= 300 && number.count <= 100 && printing.count <= 150 &&
            condition.count <= 100 && language.count <= 100 && artwork == imageURL
    }
}

/// Edits stay in the draft. Its ID identifies the inventory lot or saved list row
/// from which the user opened label preparation.
struct InventoryLabelDraft: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let cardName: String
    let cardNumber: String
    let condition: String
    let cardDetails: LabelCardDetails?
    var askingPriceText: String
    var copies: Int = 1
    var style: InventoryLabelStyle = .priceOnly
    var design: PriceTagDesign?
    var sellerName: String?
    var styleTitle: String { design?.name ?? style.title }
    var usesPricePosition: Bool { design == nil && style == .priceOnly }
    var paperSize: InventoryLabelSize = .small30x14
    var pricePosition: LabelPricePosition = .right
    var marketValue: Decimal?
    var profitInputs: TagProfitInputs
    var isBulk = false
    var isManualOverride = false
    static let maximumCopies = 100
    static let blankPriceDescription = "Blank price · write in"

    init(item: ShowInventoryItem, preferences: TagPricingPreferences = .init(), approval: TagApprovalRecord? = nil) {
        self.init(id: item.id, card: item.card, inputs: preferences.profitInputs(for: item), approval: approval)
    }

    init(savedRowID: UUID, card: CardCandidate, preferences: TagPricingPreferences = .init()) {
        self.init(id: savedRowID, card: card, inputs: preferences.profitInputs(acquisitionCost: nil), approval: nil)
    }

    private init(id: UUID, card: CardCandidate, inputs: TagProfitInputs, approval: TagApprovalRecord?) {
        self.id = id
        cardName = Self.singleLine(card.name, maximumCharacters: 500)
        let details = LabelCardDetails(card: card)
        cardDetails = details
        cardNumber = details.number
        condition = details.condition
        marketValue = card.marketPrice
        profitInputs = inputs
        // A saved sticker takes precedence over a missing quote. Without one,
        // zero or unavailable prices leave room for a handwritten amount.
        let fallback = marketValue.map { $0 > 0 } == true
            ? TagPricing.evaluate(market: marketValue, inputs: profitInputs).tag : nil
        let tag = approval?.approvedTag ?? fallback
        isBulk = tag == .twoForOne
        isManualOverride = approval?.isManualOverride ?? false
        askingPriceText = tag?.integerPriceCents.map(Self.inputText)
            ?? (marketValue == 0 && approval == nil ? Self.inputText(0) : "")
    }

    private enum CodingKeys: String, CodingKey {
        case id, cardName, cardNumber, condition, askingPriceText, copies, style, paperSize, pricePosition
        case marketValue, profitInputs, isBulk, isManualOverride, cardDetails, design, sellerName
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        cardName = try values.decode(String.self, forKey: .cardName)
        cardNumber = try values.decode(String.self, forKey: .cardNumber)
        condition = try values.decode(String.self, forKey: .condition)
        cardDetails = try values.decodeIfPresent(LabelCardDetails.self, forKey: .cardDetails)
        askingPriceText = try values.decode(String.self, forKey: .askingPriceText)
        copies = try values.decode(Int.self, forKey: .copies)
        style = try values.decode(InventoryLabelStyle.self, forKey: .style)
        design = try values.decodeIfPresent(PriceTagDesign.self, forKey: .design)
        sellerName = try values.decodeIfPresent(String.self, forKey: .sellerName)
        paperSize = try values.decode(InventoryLabelSize.self, forKey: .paperSize)
        if values.contains(.pricePosition) {
            pricePosition = try values.decode(LabelPricePosition.self, forKey: .pricePosition)
        } else { pricePosition = .right }
        marketValue = try values.decodeIfPresent(Decimal.self, forKey: .marketValue)
        profitInputs = try values.decode(TagProfitInputs.self, forKey: .profitInputs)
        isBulk = try values.decode(Bool.self, forKey: .isBulk)
        isManualOverride = try values.decode(Bool.self, forKey: .isManualOverride)
    }

    var priceCents: Int64? { isBulk ? nil : ShowBudgetMoney.parse(askingPriceText) }
    var isBlankPrice: Bool {
        !isBulk && (askingPriceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || priceCents == 0)
    }
    var tag: StickerPrice? {
        if isBulk { return .twoForOne }
        guard let cents = priceCents, cents % 100 == 0 else { return nil }
        return .individual(cents)
    }
    var priceText: String? { isBlankPrice ? "" : tag?.displayText }
    var priceDescription: String { isBlankPrice ? Self.blankPriceDescription : (priceText ?? "Needs input") }
    var previewDescription: String {
        var fields = [styleTitle, priceDescription, paperSize.title]
        if usesPricePosition {
            fields.append(pricePosition.title)
            if let seller = sellerName?.trimmingCharacters(in: .whitespacesAndNewlines), !seller.isEmpty {
                fields.append("Seller " + seller)
                if !isBulk && !isBlankPrice && !condition.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    fields.append(Self.shortCondition(condition))
                }
            }
        }
        return fields.joined(separator: ", ")
    }
    var pricing: TagPriceEvaluation { TagPricing.evaluate(market: marketValue, inputs: profitInputs) }
    var pricingWarnings: [String] {
        if isBulk { return pricing.reasons.map(\.message) }
        guard let cents = priceCents else { return [InventoryLabelFailure.invalidPrice.localizedDescription] }
        var reasons = TagPricing.validateActualPriceCents(cents, inputs: profitInputs)
        for reason in pricing.reasons where reason == .missingMarket || reason == .invalidMarket {
            if !reasons.contains(reason) { reasons.append(reason) }
        }
        if cents % 100 != 0 { return [InventoryLabelFailure.wholeDollarRequired.localizedDescription] + reasons.map(\.message) }
        return reasons.map(\.message)
    }
    var suggestedOfferCents: Int64? {
        guard !isBulk, pricingWarnings.isEmpty, let priceCents, let floor = pricing.preferredFloorCents else { return nil }
        return TagPricing.suggestedOfferCents(stickerCents: priceCents, preferredFloorCents: floor)
    }

    mutating func useSuggestedPrice() {
        let suggestion = pricing.tag
        isBulk = suggestion == .twoForOne
        askingPriceText = suggestion?.integerPriceCents.map(Self.inputText) ?? ""
        isManualOverride = false
    }

    func validate() throws {
        if let cardDetails {
            guard cardDetails.isValid, cardDetails.number == cardNumber, cardDetails.condition == condition else {
                throw InventoryLabelFailure.invalidText
            }
        }
        guard !cardName.isEmpty, cardName.count <= 500, cardNumber.count <= 100,
              condition.count <= 100, askingPriceText.count <= 40 else { throw InventoryLabelFailure.invalidText }
        if !isBulk && !isBlankPrice {
            guard let priceCents else { throw InventoryLabelFailure.invalidPrice }
            guard priceCents % 100 == 0 else { throw InventoryLabelFailure.wholeDollarRequired }
        }
        guard (1...Self.maximumCopies).contains(copies) else { throw InventoryLabelFailure.invalidCopies }
    }

    static func inputText(_ cents: Int64) -> String {
        "\(cents / 100)." + String(format: "%02lld", cents % 100)
    }
    static func singleLine(_ text: String, maximumCharacters: Int) -> String {
        String(text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ").prefix(maximumCharacters))
    }
    static func shortCondition(_ text: String) -> String {
        let value = singleLine(text, maximumCharacters: 100)
        switch value.lowercased() {
        case "near mint", "nm": return "NM"
        case "lightly played", "lp": return "LP"
        case "moderately played", "mp": return "MP"
        case "heavily played", "hp": return "HP"
        case "damaged", "dmg": return "DMG"
        default: return value.isEmpty ? "Unknown" : value
        }
    }
}

/// One-bit rows in printer orientation: MSB first, black=1. This same raster
/// supplies the preview and the wire encoder, so the two cannot drift apart.
struct LabelRaster: Codable, Equatable, Sendable {
    let width: Int
    let height: Int
    let data: Data

    func validate() throws {
        guard width == 96, (1...800).contains(height), data.count == 12 * height,
              data.contains(where: { $0 != 0 }) else { throw InventoryLabelFailure.invalidRaster }
    }
}

enum InventoryLabelFailure: Error, LocalizedError, Equatable {
    case invalidPrice, invalidCopies, invalidRaster, invalidText, wholeDollarRequired
    var errorDescription: String? {
        switch self {
        case .invalidPrice: return "Enter a valid asking price before preparing this label."
        case .invalidCopies: return "Choose between 1 and \(InventoryLabelDraft.maximumCopies) labels per card."
        case .invalidRaster: return "This label could not be prepared for the selected paper."
        case .invalidText: return "Review the card information before preparing its label."
        case .wholeDollarRequired: return "Individual price tags use whole dollars. Review this price before printing."
        }
    }
}

enum LabelPrinterIssue: String, Error, Codable, LocalizedError, Equatable, Sendable {
    case notConnected, bluetoothUnavailable, permissionDenied, notActive, unsupportedPrinter
    case invalidLabel, printerNotReady, printerBusy, writeFailed, responseTimeout
    case connectionLost, unsupportedResponse, cancelled, paperMismatch

    var errorDescription: String? {
        switch self {
        case .notConnected: return "Connect your printer before printing."
        case .bluetoothUnavailable: return "Turn on Bluetooth to find your printer."
        case .permissionDenied: return "Allow Bluetooth access for this app in iPhone Settings."
        case .notActive: return "Keep the app open while printing. Review the queue before continuing."
        case .unsupportedPrinter: return "This printer or firmware has not been identified as a supported D110 or D110-M."
        case .invalidLabel: return "Review this label and its paper size before printing."
        case .printerNotReady: return "Check that the printer is on, closed and loaded with labels."
        case .printerBusy: return "The printer is busy. Wait for its current job to finish."
        case .writeFailed: return "The printer connection could not send this label."
        case .responseTimeout: return "The printer did not confirm completion. Check its output before retrying."
        case .connectionLost: return "The printer disconnected. Check its output before retrying."
        case .unsupportedResponse: return "The printer returned an unsupported reply. Check its output before retrying."
        case .cancelled: return "Printing stopped. Check the current label before retrying."
        case .paperMismatch: return "Check that the selected label size matches the paper in your printer."
        }
    }
}

enum LabelSendOutcome: Equatable, Sendable {
    case completed
    case notSent(LabelPrinterIssue)
    case uncertain(LabelPrinterIssue)
}

@MainActor protocol LabelPrinterSending: AnyObject {
    func printLabel(_ raster: LabelRaster) async -> LabelSendOutcome
    func cancelPrinting()
}

/// Every callback is awaited: the queue must persist the next sending state
/// before radio writes, and each confirmed receipt before advancing a page.
@MainActor protocol LabelBatchPrinterSending: LabelPrinterSending {
    func printBatch(
        _ rasters: [LabelRaster],
        beforePage: @escaping @MainActor (Int) async throws -> Void,
        afterPage: @escaping @MainActor (Int) async throws -> Void
    ) async -> LabelSendOutcome
}

/// A printer may buffer several physical copies. Each group is journaled
/// before dispatch; cumulative completion proofs are saved atomically.
@MainActor protocol LabelContinuousPrinterSending: LabelPrinterSending {
    func printContinuously(
        _ rasters: [LabelRaster],
        beforePages: @escaping @MainActor ([Int]) async throws -> Void,
        afterPages: @escaping @MainActor ([Int]) async throws -> Void
    ) async -> LabelSendOutcome
}
