import Foundation

extension ShowInventoryItem {
    var hasPartialRescanSKU: Bool { observedRescanSKU != nil && recountedSKU == nil }
}

/// A local stock list for one physical storage location.
struct PhysicalInventoryCSVExport {
    let rows: [ExportRow]

    init(inventory: [ShowInventoryItem], location: ShowInventoryLocation) {
        rows = inventory.compactMap { item in
            let quantity = item.quantity(in: location)
            return quantity > 0 ? ExportRow(card: item.recountCard, quantity: quantity) : nil
        }
    }

    var quantity: Int { rows.reduce(0) { $0 + $1.quantity } }
    var csv: String { CSVExportService.render(rows) }
}

/// Captures one inventory revision for the website's bulk CSV importer.
struct ShowInventoryCSVExport: Sendable {
    enum Mode: String, CaseIterable, Identifiable, Sendable {
        case allStock, additionsOnly
        var id: Self { self }
    }

    struct Row: Equatable, Identifiable, Sendable {
        let skuID: String
        let card: CardCandidate
        let quantity: Int
        var id: String { skuID }
    }

    enum Failure: LocalizedError {
        case unavailableWebsiteBaseline, unresolvedStock, emptyExport
        var errorDescription: String? {
            switch self {
            case .unavailableWebsiteBaseline: return "Refresh Website Counts to compare your inventory with Card Show."
            case .unresolvedStock: return "Review the inventory rows with SKU or quantity issues before exporting."
            case .emptyExport: return "There are no copies to export in this mode."
            }
        }
    }

    let hasWebsiteBaseline: Bool
    let availableQuantity: Int
    let issues: [LeftoverStockIssue]
    private let stock: [Row]
    private let additions: [Row]
    private let addedQuantity: Int

    init(inventory: [ShowInventoryItem], websiteRows: [ShowInventorySeed]?, resolvedSKUs: [UUID: String] = [:]) {
        let source = websiteRows.flatMap(Self.validWebsiteRows)
        hasWebsiteBaseline = source != nil
        let websiteBySKU = resolvedSKUs.isEmpty ? [:] : Dictionary(grouping: source ?? []) { $0.card.identity.skuID ?? "" }
        let counts = inventory.filter { $0.quantity != 0 }.sorted { $0.id.uuidString < $1.id.uuidString }.map { item in
            var card = item.recountCard
            let override = resolvedSKUs[item.id]
            let reviewedSKU = Self.canonicalSKU(override)
            if let override {
                // A manual correction still has to agree with the website and every other lot.
                let sku = reviewedSKU ?? override
                if Self.hasNativeCatalogID(card), let matches = websiteBySKU[sku], matches.count == 1,
                   let website = matches.first?.card, MarketplaceLinks.tcgplayerProductID(website.identity.productID) != nil,
                   LeftoverStockReconciliation.matchesWebsiteVariant(card, website) {
                    card.identity.productID = website.identity.productID
                }
                card.identity.skuID = sku
            } else if Self.hasNativeCatalogID(card) {
                card.identity.skuID = nil
            } else if let sku = Self.storedSKU(for: card) {
                card.identity.skuID = sku
            }
            return LeftoverStockCountRow(id: item.id, card: card, quantity: item.quantity,
                requiresExplicitSKU: item.hasPartialRescanSKU && reviewedSKU == nil)
        }
        let comparison = LeftoverStockReconciliation.compareRows(source: source ?? [], counts: counts, purpose: .workingInventory)
        issues = comparison.issues
        availableQuantity = comparison.countedQuantity
        guard issues.isEmpty else {
            stock = []; additions = []; addedQuantity = 0
            return
        }

        let available = comparison.rows.filter { $0.countedQuantity > 0 }.sorted {
            $0.skuID.count == $1.skuID.count ? $0.skuID < $1.skuID : $0.skuID.count < $1.skuID.count
        }
        stock = available.map { Row(skuID: $0.skuID, card: $0.card, quantity: $0.countedQuantity) }
        additions = source == nil ? [] : available.compactMap { row in
            guard row.delta > 0 else { return nil }
            return Row(skuID: row.skuID, card: row.card, quantity: row.delta)
        }
        addedQuantity = additions.reduce(0) { $0 + $1.quantity }
    }

    func rows(for mode: Mode) -> [Row] { mode == .allStock ? stock : additions }

    func quantity(for mode: Mode) -> Int {
        guard issues.isEmpty else { return 0 }
        return mode == .allStock ? availableQuantity : addedQuantity
    }

    func csv(for mode: Mode) throws -> String {
        guard mode != .additionsOnly || hasWebsiteBaseline else { throw Failure.unavailableWebsiteBaseline }
        guard issues.isEmpty else { throw Failure.unresolvedStock }
        let selected = rows(for: mode)
        guard !selected.isEmpty else { throw Failure.emptyExport }
        return LeftoverStockReconciliation.websiteStockCSV(
            rows: selected.map { (skuID: $0.skuID, card: $0.card, quantity: $0.quantity) },
            location: "Card Show")
    }

    /// Other scanner catalogs store a numeric variant ID in the same field.
    /// Only an independently verified TCGplayer SKU can be used for those cards.
    static func storedSKU(for card: CardCandidate) -> String? {
        hasNativeCatalogID(card) ? nil : canonicalSKU(card.identity.skuID)
    }

    private static func hasNativeCatalogID(_ card: CardCandidate) -> Bool {
        let reference = card.identity.productID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return reference.hasPrefix("t:") || reference.hasPrefix("ts:") || reference.hasPrefix("u:")
    }

    private static func canonicalSKU(_ raw: String?) -> String? {
        guard let sku = LeftoverStockReconciliation.validSKU(raw) else { return nil }
        return String(sku.drop(while: { $0 == "0" }))
    }

    fileprivate static func validWebsiteRows(_ seeds: [ShowInventorySeed]) -> [LeftoverStockSourceRow]? {
        guard seeds.count <= LeftoverStockReconciliation.maximumSourceRows else { return nil }
        let rows = seeds.map { seed in
            var card = seed.card
            card.identity.skuID = storedSKU(for: card)
            return LeftoverStockSourceRow(inventoryID: seed.sourceInventoryID, card: card, quantity: seed.quantity)
        }
        guard (try? LeftoverStockReconciliation.validateSourceRows(rows, purpose: .workingInventory)) != nil
        else { return nil }
        return rows
    }
}

/// A complete read from the current signed-in account, scoped to this export preview.
struct ShowInventoryExportWebsiteSnapshot: Sendable {
    let location: CardShowInventoryLocation
    let seeds: [ShowInventorySeed]
    let fetchedAt: Date

    @MainActor static func fetch(using provider: any CardShowInventoryProviding, expectedLocationID: Int?) async throws -> Self {
        try Task.checkCancellation()
        let response = try await provider.fetch(expectedLocationID: expectedLocationID)
        try Task.checkCancellation()
        if let expectedLocationID, response.location.id != expectedLocationID { throw CardShowInventoryFailure.locationChanged }
        let result = try await validated(response)
        try Task.checkCancellation()
        return result
    }

    private static func validated(_ response: CardShowInventorySnapshot) async throws -> Self {
        guard response.location.id > 0, CardShowInventoryDecoder.isCardShowLocationName(response.location.name),
              response.fetchedAt.timeIntervalSince1970.isFinite,
              response.rows.count <= LeftoverStockReconciliation.maximumSourceRows
        else { throw CardShowInventoryFailure.invalidResponse }
        let seeds = response.rows.map { ShowInventorySeed(sourceInventoryID: $0.inventoryID, card: $0.card, quantity: $0.quantity) }
        guard ShowInventoryCSVExport.validWebsiteRows(seeds) != nil else { throw CardShowInventoryFailure.invalidResponse }
        return Self(location: response.location, seeds: seeds, fetchedAt: response.fetchedAt)
    }
}

extension ShowBudgetBook {
    /// Captures the website quantities before sales, transfers, and local scans. An empty location has a saved ID.
    /// The export checks these rows once for valid TCGplayer SKUs and unambiguous variants.
    var websiteRowsForExport: [ShowInventorySeed]? {
        guard let location = inventorySourceLocationID, location > 0 else { return nil }
        if let latest = inventoryReconciliations.last {
            guard latest.sourceLocationID == location else { return nil }
            return latest.sourceRows
        }
        return try? initialWebsiteSourceRows()
    }
}
