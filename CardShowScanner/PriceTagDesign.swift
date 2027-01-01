import Foundation
import Observation

/// Layout coordinates are fractions of the printable face, independent of the roll
/// and the printer's feed orientation. Text sizes use a 96-dot reference height.
struct PriceTagElement: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, CaseIterable, Codable, Sendable {
        case price, logo, name, set, number, condition, grade, text, horizontalLine, verticalLine

        var title: String {
            switch self {
            case .price: "Price"
            case .logo: "Logo"
            case .name: "Card name"
            case .set: "Set"
            case .number: "Card number"
            case .condition: "Condition"
            case .grade: "Grade"
            case .text: "Custom text"
            case .horizontalLine: "Horizontal line"
            case .verticalLine: "Vertical line"
            }
        }
        var isLine: Bool { self == .horizontalLine || self == .verticalLine }
        var isText: Bool { self != .logo && !isLine }
    }

    enum FontChoice: String, CaseIterable, Codable, Sendable {
        case system, rounded, serif, monospaced
        var title: String { rawValue.capitalized }
    }

    var id = UUID()
    var kind: Kind
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var font: FontChoice = .system
    var fontSize = 18
    var bold = false
    var text = ""

    init(kind: Kind) {
        self.kind = kind
        switch kind {
        case .price:
            (x, y, width, height) = (0.54, 0.08, 0.43, 0.84)
            fontSize = 56
            bold = true
        case .logo:
            (x, y, width, height) = (0.035, 0.12, 0.425, 0.76)
        case .horizontalLine:
            (x, y, width, height) = (0.035, 0.49, 0.43, 0.02)
        case .verticalLine:
            (x, y, width, height) = (0.495, 0.08, 0.01, 0.84)
        case .name, .text:
            (x, y, width, height) = (0.035, 0.05, 0.43, 0.28)
            bold = true
            if kind == .text { text = "Special" }
        case .set, .grade:
            (x, y, width, height) = (0.035, 0.36, 0.43, 0.28)
        case .number, .condition:
            (x, y, width, height) = (0.035, 0.67, 0.43, 0.28)
        }
    }

    private var minimumWidth: Double { kind == .verticalLine ? 0.01 : 0.05 }
    private var minimumHeight: Double { kind == .horizontalLine ? 0.01 : 0.05 }

    var isEmptyCaption: Bool {
        kind == .text && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    mutating func constrain() {
        width = min(1, max(minimumWidth, width))
        height = min(1, max(minimumHeight, height))
        x = max(0, min(1 - width, x))
        y = max(0, min(1 - height, y))
        fontSize = max(6, min(96, fontSize))
    }

    fileprivate var fits: Bool {
        [x, y, width, height].allSatisfy(\.isFinite) && x >= 0 && y >= 0 &&
            width >= minimumWidth && height >= minimumHeight &&
            x + width <= 1.0000001 && y + height <= 1.0000001 && (6...96).contains(fontSize)
    }

    func overlaps(_ other: Self) -> Bool {
        if kind.isLine && other.kind.isLine { return false }
        return min(x + width, other.x + other.width) - max(x, other.x) > 0.0001 &&
            min(y + height, other.y + other.height) - max(y, other.y) > 0.0001
    }
}

struct PriceTagContent: Equatable, Sendable {
    var price: String
    var name = ""
    var set = ""
    var number = ""
    var condition = ""
    var grade = ""

    static let sample = Self(price: "$25", name: "Blastoise", set: "Base Set 2", number: "002/130",
                             condition: "NM", grade: "PSA 8")

    func value(for element: PriceTagElement) -> String {
        switch element.kind {
        case .price: price
        case .name: name
        case .set: set
        case .number: number
        case .condition: condition
        case .grade: grade
        case .text: element.text
        case .logo, .horizontalLine, .verticalLine: ""
        }
    }
}

struct PriceTagDesign: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var elements: [PriceTagElement]
    var borderWidth = 1
    /// One normalized image per template. Queues and receipts only store printer bits.
    var logoPNG: Data?

    static func branded() -> Self {
        Self(name: "Logo & price", elements: [.init(kind: .logo), .init(kind: .verticalLine), .init(kind: .price)])
    }

    /// The seller mark is fixed per template. Only the price and condition
    /// change from copy to copy, even when the same card appears twice.
    static func seller(_ mark: String) -> Self {
        var seller = PriceTagElement(kind: .text)
        seller.text = mark
        seller.y = 0.64
        seller.height = 0.30
        seller.fontSize = 22
        var logo = PriceTagElement(kind: .logo)
        logo.y = 0.06
        logo.height = 0.54
        var price = PriceTagElement(kind: .price)
        price.y = logo.y
        price.height = logo.height
        var condition = PriceTagElement(kind: .condition)
        condition.x = price.x
        condition.y = seller.y
        condition.height = seller.height
        condition.fontSize = seller.fontSize
        condition.bold = true
        return Self(name: "Seller & condition", elements: [seller, logo, .init(kind: .verticalLine), price, condition])
    }

    static func details() -> Self {
        var name = PriceTagElement(kind: .name)
        name.width = 0.93
        var set = PriceTagElement(kind: .set)
        set.width = 0.46
        set.fontSize = 15
        var number = PriceTagElement(kind: .number)
        number.width = 0.265
        number.fontSize = 14
        var condition = PriceTagElement(kind: .condition)
        condition.x = 0.31
        condition.width = 0.18
        condition.bold = true
        var price = PriceTagElement(kind: .price)
        price.y = 0.36
        price.height = 0.59
        return Self(name: "Card & condition", elements: [name, set, number, condition, price])
    }

    static func graded() -> Self {
        var title = PriceTagElement(kind: .name)
        title.width = 0.93
        var grade = PriceTagElement(kind: .grade)
        grade.height = 0.56
        grade.fontSize = 32
        grade.bold = true
        var price = PriceTagElement(kind: .price)
        price.y = grade.y
        price.height = grade.height
        var rule = PriceTagElement(kind: .verticalLine)
        rule.y = grade.y
        rule.height = grade.height
        return Self(name: "Graded card", elements: [title, grade, rule, price])
    }

    static func deal() -> Self {
        var price = PriceTagElement(kind: .price)
        price.x = 0.04
        price.width = 0.92
        price.font = .rounded
        return Self(name: "Bulk deal", elements: [price], borderWidth: 3)
    }

    func validate() throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, name.count <= 48, name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw PriceTagDesignError("Enter a template name up to 48 characters.")
        }
        guard (1...12).contains(elements.count), Set(elements.map(\.id)).count == elements.count,
              (0...4).contains(borderWidth), elements.allSatisfy(\.fits) else {
            throw PriceTagDesignError("Keep up to 12 fields inside the printable area.")
        }
        guard let price = elements.first(where: { $0.kind == .price }),
              elements.filter({ $0.kind == .price }).count == 1,
              elements.filter({ $0.kind == .logo }).count <= 1 else {
            throw PriceTagDesignError("Use one price field and at most one logo.")
        }
        if let other = elements.first(where: { $0.id != price.id && price.overlaps($0) }) {
            throw PriceTagDesignError("Move \(other.kind.title) away from the price so both can print clearly.")
        }
        for (index, element) in elements.enumerated() {
            if let other = elements.prefix(index).first(where: { element.overlaps($0) }) {
                throw PriceTagDesignError("Move or resize \(element.kind.title) so it does not overlap \(other.kind.title).")
            }
            guard element.text.count <= 50, element.text.rangeOfCharacter(from: .controlCharacters) == nil,
                  !element.isEmptyCaption else {
                throw PriceTagDesignError("Use 1–50 characters on one line for custom text.")
            }
        }
        if let logoPNG {
            guard logoPNG.count <= 256 * 1_024,
                  logoPNG.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
                throw PriceTagDesignError("Choose a smaller logo or import it again.")
            }
        }
    }
}

struct PriceTagDesignError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Location defaults refer to the same stable IDs as stock. Hiding or renaming
/// a location leaves its association intact. A failed save never mutates memory.
@MainActor @Observable final class PriceTagDesignStore {
    static var shared: PriceTagDesignStore { InventoryProfiles.shared.resources.priceTags }
    private let url: URL
    private struct Library: Codable {
        var version = 1
        var designs: [PriceTagDesign] = []
        var defaultID: UUID?
        var overrides: [String: UUID] = [:]
        // Absent in older libraries. An empty name records an explicit opt-out.
        var sellerName: String?
        var choice: PriceTagDesignChoice?
        var style: InventoryLabelStyle?

        func validate() throws {
            let ids = Set(designs.map(\.id))
            guard version == 1, ids.count == designs.count, defaultID.map(ids.contains) ?? true,
                  overrides.allSatisfy({ ShowInventoryLocation(rawValue: $0.key) != nil && ids.contains($0.value) }) else {
                throw PriceTagDesignError("Unable to read the saved template settings.")
            }
            if case let .template(id)? = choice, !ids.contains(id) {
                throw PriceTagDesignError("The selected price tag template is unavailable.")
            }
            for design in designs { try design.validate() }
        }
    }
    private var library = Library()
    // A damaged file must never be overwritten to print a built-in label.
    private var recoveryChoice: PriceTagDesignChoice?
    var hasChosenSellerName: Bool { library.sellerName != nil }
    var sellerName: String? { library.sellerName.flatMap(Self.normalizedSellerName) }
    var choice: PriceTagDesignChoice { recoveryChoice ?? library.choice ?? .automatic }
    var style: InventoryLabelStyle { library.style ?? .priceOnly }

    nonisolated static func normalizedSellerName(_ value: String) -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...12).contains(text.count), text.utf8.count <= 96,
              text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return nil }
        return text
    }

    func setSellerName(_ name: String?) throws {
        var next = library
        if let name {
            guard let normalized = Self.normalizedSellerName(name) else {
                throw PriceTagDesignError("Use a name with 1–12 characters on one line.")
            }
            next.sellerName = normalized
        } else {
            next.sellerName = ""
        }
        try persist(next)
    }

    func setChoice(_ value: PriceTagDesignChoice) throws {
        if error != nil, value == .builtIn {
            recoveryChoice = .builtIn
            return
        }
        var next = library
        next.choice = value == .automatic ? nil : value
        try persist(next)
    }

    func setStyle(_ value: InventoryLabelStyle) throws {
        var next = library
        next.style = value
        try persist(next)
    }

    /// Snapshot the live preferences at both preview and queue preparation.
    func configured(_ draft: InventoryLabelDraft, for location: ShowInventoryLocation?,
                    using selection: PriceTagDesignChoice? = nil) -> InventoryLabelDraft {
        var result = draft
        result.style = style
        result.design = (selection ?? choice).resolve(for: location, in: self)
        result.sellerName = result.usesPricePosition ? sellerName : nil
        return result
    }
    private(set) var error: String?
    var designs: [PriceTagDesign] { library.designs }
    var defaultID: UUID? { library.defaultID }
    private static let limit = 16 * 1_024 * 1_024

    init(url: URL) {
        self.url = url
        reload()
    }

    func reload() {
        recoveryChoice = nil
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= Self.limit else {
                throw PriceTagDesignError("The price tag library is too large.")
            }
            let data = try Data(contentsOf: url)
            let decoded = try PropertyListDecoder().decode(Library.self, from: data)
            try decoded.validate()
            library = decoded
            error = nil
        } catch let failure as CocoaError where failure.code == .fileReadNoSuchFile || failure.code == .fileNoSuchFile {
            library = Library()
            error = nil
        } catch {
            self.error = "Saved templates could not be loaded. Your file has been preserved. Try again before changing templates."
        }
    }

    func design(_ id: UUID?) -> PriceTagDesign? {
        guard let id else { return nil }
        return designs.first { $0.id == id }
    }

    func assignedID(for location: ShowInventoryLocation) -> UUID? { library.overrides[location.rawValue] }

    func preferred(for location: ShowInventoryLocation?) -> PriceTagDesign? {
        design(location.flatMap { assignedID(for: $0) } ?? defaultID)
    }

    func save(_ design: PriceTagDesign) throws {
        var item = design
        item.name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        try item.validate()
        guard !designs.contains(where: { $0.id != item.id && $0.name.localizedCaseInsensitiveCompare(item.name) == .orderedSame }) else {
            throw PriceTagDesignError("Choose a different template name. That name is already in use.")
        }
        var updated = library
        if let index = designs.firstIndex(where: { $0.id == item.id }) {
            updated.designs[index] = item
        } else {
            updated.designs.append(item)
        }
        try persist(updated)
    }

    func delete(_ id: UUID) throws {
        var updated = library
        updated.designs.removeAll { $0.id == id }
        if defaultID == id { updated.defaultID = nil }
        if updated.choice == .template(id) { updated.choice = nil }
        if updated.designs.isEmpty { updated.choice = nil }
        updated.overrides = updated.overrides.filter { $0.value != id }
        try persist(updated)
    }

    func setDefault(_ id: UUID?, for location: ShowInventoryLocation? = nil) throws {
        guard id == nil || design(id) != nil else { throw PriceTagDesignError("Select a saved template.") }
        var updated = library
        // An explicit default assignment must take effect immediately, even
        // when an earlier batch selected one template for every location.
        updated.choice = nil
        if let location {
            updated.overrides[location.rawValue] = id
        } else {
            updated.defaultID = id
        }
        try persist(updated)
    }

    private func persist(_ updated: Library) throws {
        if let error { throw PriceTagDesignError(error) }
        try updated.validate()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(updated)
        guard data.count <= Self.limit else {
            throw PriceTagDesignError("The template library is full. Delete an unused template or use a smaller logo.")
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        library = updated
    }
}

enum PriceTagDesignChoice: Hashable, Codable, Sendable {
    case automatic, builtIn, template(UUID)

    @MainActor func resolve(for location: ShowInventoryLocation?, in store: PriceTagDesignStore) -> PriceTagDesign? {
        switch self {
        case .automatic: return store.preferred(for: location)
        case .builtIn: return nil
        case .template(let id): return store.design(id) ?? store.preferred(for: location)
        }
    }

    @MainActor func resolve(for location: ShowInventoryLocation?) -> PriceTagDesign? {
        resolve(for: location, in: .shared)
    }
}
