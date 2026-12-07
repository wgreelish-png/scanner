import XCTest
@testable import CardShowScanner

@MainActor final class ShowInventoryCSVExportTests: XCTestCase {
    private final class Disk {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var bytes: Data?
    }

    private final class WebsiteProvider: CardShowInventoryProviding {
        private var responses: [Result<CardShowInventorySnapshot, CardShowInventoryFailure>]
        private(set) var expectedLocations: [Int] = []

        init(_ responses: [Result<CardShowInventorySnapshot, CardShowInventoryFailure>]) {
            self.responses = responses
        }

        func fetch(expectedLocationID: Int?) async throws -> CardShowInventorySnapshot {
            XCTFail("An export must name its physical inventory")
            throw CardShowInventoryFailure.locationNotFound
        }

        func fetch(locationID: Int) async throws -> CardShowInventorySnapshot {
            expectedLocations.append(locationID)
            return try XCTUnwrap(responses.isEmpty ? nil : responses.removeFirst()).get()
        }

        func cancel() {}
    }

    private let header = "tcgplayer_sku,name,set_name,collector_number,condition,foil,language,quantity,location"

    private func store(_ disk: Disk) -> ShowBudgetStore {
        ShowBudgetStore(url: disk.url, read: { _ in disk.bytes }, write: { bytes, _ in disk.bytes = bytes },
            now: { Date(timeIntervalSince1970: 1_800_000_000) })
    }

    private func card(_ product: String = "p:421", sku: String? = "42101", game: String = "Pokémon",
                      printing: String = "Normal", condition: String = "Near Mint", language: String = "English") -> CardCandidate {
        CardCandidate(identity: .init(game: game, productID: product, skuID: sku, printing: printing,
            language: language, condition: condition), name: "Fixture card " + product, set: "Fixture set", number: "1",
            marketPrice: Decimal(string: "734.12"), confidence: 100, printings: [printing])
    }

    private func seed(_ id: Int, _ card: CardCandidate, _ quantity: Int) -> ShowInventorySeed {
        ShowInventorySeed(sourceInventoryID: id, card: card, quantity: quantity)
    }

    private func quantities(_ export: ShowInventoryCSVExport, _ mode: ShowInventoryCSVExport.Mode) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: export.rows(for: mode).map { ($0.skuID, $0.quantity) })
    }

    private func makeExport(inventory: [ShowInventoryItem], websiteRows: [ShowInventorySeed]?,
                            resolvedSKUs: [UUID: String] = [:], location: ShowInventoryLocation = .topLoaders) -> ShowInventoryCSVExport {
        let destination = CardShowInventoryLocation(id: location.websiteID ?? (location == .binder ? 10 : 9), name: location.fixtureWebsiteName)
        let website = websiteRows.map { ShowInventoryExportWebsiteSnapshot(location: destination, seeds: $0, fetchedAt: .distantPast) }
        return ShowInventoryCSVExport(inventory: inventory, location: location, destination: destination,
            website: website, resolvedSKUs: resolvedSKUs)
    }

    func testPhysicalAndWebsiteCSVsUseOnlySelectedStorageAndItsOwnWebsiteCounts() throws {
        let disk = Disk(), ledger = store(disk)
        let shared = card()
        let topOnly = card("p:424", sku: "42401")
        let binderOnly = card("p:425", sku: "42501")
        try ledger.addOwnedInventory(listID: UUID(), listName: "Top loader stock",
            rows: [.init(card: shared, quantity: 5), .init(card: topOnly, quantity: 1)], location: .topLoaders)
        try ledger.addOwnedInventory(listID: UUID(), listName: "Binder stock",
            rows: [.init(card: binderOnly, quantity: 2)], location: .binder)
        let split = try XCTUnwrap(ledger.inventory.first(where: { $0.card == shared }))
        try ledger.moveInventory(itemID: split.id, quantity: 2, from: .topLoaders, to: .binder)
        let reopened = store(disk)
        let before = disk.bytes
        let binder = PhysicalInventoryCSVExport(inventory: reopened.inventory, location: .binder)
        XCTAssertEqual(binder.quantity, 4)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: binder.rows.map { ($0.card.name, $0.quantity) }),
                       [shared.name: 2, binderOnly.name: 2])
        XCTAssertTrue(binder.csv.contains(binderOnly.name))
        XCTAssertFalse(binder.csv.contains(topOnly.name))
        XCTAssertFalse(binder.csv.hasPrefix(header))

        let top = PhysicalInventoryCSVExport(inventory: reopened.inventory, location: .topLoaders)
        XCTAssertEqual(top.quantity, 4)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: top.rows.map { ($0.card.name, $0.quantity) }),
                       [shared.name: 3, topOnly.name: 1])

        let topExport = makeExport(inventory: reopened.inventory,
            websiteRows: [seed(1, shared, 1), seed(2, topOnly, 1)], location: .topLoaders)
        let binderExport = makeExport(inventory: reopened.inventory,
            websiteRows: [seed(3, shared, 4), seed(4, binderOnly, 1)], location: .binder)
        XCTAssertEqual(quantities(topExport, .allStock), ["42101": 3, "42401": 1])
        XCTAssertEqual(quantities(topExport, .additionsOnly), ["42101": 2])
        XCTAssertEqual(quantities(binderExport, .allStock), ["42101": 2, "42501": 2])
        XCTAssertEqual(quantities(binderExport, .additionsOnly), ["42501": 1])
        for (export, name) in [(topExport, "Card Show - Toploaders"), (binderExport, "Card Show - Binder")] {
            for mode in ShowInventoryCSVExport.Mode.allCases {
                let csv = try export.csv(for: mode)
                XCTAssertTrue(csv.hasPrefix(header))
                XCTAssertTrue(csv.split(whereSeparator: \.isNewline).dropFirst().allSatisfy { $0.hasSuffix(",\"\(name)\"") })
            }
        }
        XCTAssertEqual(disk.bytes, before)
    }

    func testSavedComparisonsExcludeLegacyCombinedCountsAndRejectAnotherPhysicalScope() throws {
        let disk = Disk(), ledger = store(disk), shared = card()
        try ledger.seedInventory([seed(3, shared, 11)], sourceLocationID: 9)
        let topDestination = CardShowInventoryLocation(id: 21, name: "Card Show - Toploaders")
        let binderDestination = CardShowInventoryLocation(id: 20, name: "Card Show - Binder")
        XCTAssertNil(ShowInventoryExportWebsiteSnapshot.saved(in: ledger.book, for: .topLoaders, destination: topDestination))
        XCTAssertNil(ShowInventoryExportWebsiteSnapshot.saved(in: ledger.book, for: .binder, destination: binderDestination))

        try ledger.seedInventory([seed(10, shared, 3)], sourceLocationID: 20, scope: .binder)
        try ledger.seedInventory([], sourceLocationID: 21, scope: .topLoaders)
        let book = store(disk).book
        let fromBinder = try XCTUnwrap(ShowInventoryExportWebsiteSnapshot.saved(in: book, for: .binder, destination: binderDestination))
        let fromTop = try XCTUnwrap(ShowInventoryExportWebsiteSnapshot.saved(in: book, for: .topLoaders, destination: topDestination))
        XCTAssertEqual(fromBinder.location, .init(id: 20, name: "Card Show - Binder"))
        XCTAssertEqual(fromBinder.seeds, [seed(10, shared, 3)])
        XCTAssertEqual(fromTop.location, .init(id: 21, name: "Card Show - Toploaders"))
        XCTAssertTrue(fromTop.seeds.isEmpty)

        let wrong = ShowInventoryCSVExport(inventory: book.inventory, location: .topLoaders, destination: topDestination, website: fromBinder)
        let correct = ShowInventoryCSVExport(inventory: book.inventory, location: .topLoaders, destination: topDestination, website: fromTop)
        XCTAssertFalse(wrong.hasWebsiteBaseline)
        XCTAssertThrowsError(try wrong.csv(for: .additionsOnly))
        XCTAssertTrue(correct.hasWebsiteBaseline)
        XCTAssertEqual(quantities(correct, .additionsOnly), ["42101": 11])
    }

    func testNamedWebsiteExportUsesItsStableIDAndExactRenamedCSVLabel() throws {
        let disk = Disk(), ledger = store(disk), shared = card()
        let scope = ShowInventoryLocation.website(417)
        let old = CardShowInventoryLocation(id: 417, name: "Vendor table")
        let renamed = CardShowInventoryLocation(id: 417, name: "=Friday, \"Main table\"")
        let other = CardShowInventoryLocation(id: 612, name: renamed.name)
        try ledger.seedInventory([seed(1, shared, 2)], sourceLocationID: old.id, scope: scope)
        try ledger.addOwnedInventory(listID: UUID(), listName: "New stock", rows: [.init(card: shared)], location: scope)
        try ledger.addOwnedInventory(listID: UUID(), listName: "Other stock", rows: [.init(card: shared, quantity: 6)], location: .website(other.id))
        let snapshot = try XCTUnwrap(ShowInventoryExportWebsiteSnapshot.saved(in: ledger.book, for: scope, destination: old))
        let export = ShowInventoryCSVExport(inventory: ledger.inventory, location: scope, destination: renamed, website: snapshot)
        XCTAssertEqual(quantities(export, .allStock), ["42101": 3])
        XCTAssertEqual(quantities(export, .additionsOnly), ["42101": 1])
        XCTAssertTrue(try export.csv(for: .additionsOnly).contains(",\"=Friday, \"\"Main table\"\"\"\r\n"))
        XCTAssertEqual(ShowInventoryExportWebsiteSnapshot.saved(in: ledger.book, for: scope, destination: renamed)?.location, renamed)

        let differentID = ShowInventoryCSVExport(inventory: ledger.inventory, location: scope, destination: other, website: snapshot)
        XCTAssertNil(differentID.destination)
        XCTAssertFalse(differentID.hasWebsiteBaseline)
        XCTAssertThrowsError(try differentID.csv(for: .allStock))
        let unverified = ShowInventoryCSVExport(inventory: ledger.inventory, location: scope, destination: nil, website: snapshot)
        XCTAssertThrowsError(try unverified.csv(for: .allStock))
    }

    func testAllAndAdditionsUseAvailableStockAcrossImportedAndLocalLotsAfterSaleAndUndo() throws {
        let disk = Disk(), ledger = store(disk)
        let shared = card(), soldOut = card("422", sku: "42201")
        let declining = card("423", sku: "42301"), noCopies = card("424", sku: "42401")
        let new = card("425", sku: "42501")
        let website = [seed(1, shared, 3), seed(2, soldOut, 1), seed(3, declining, 2), seed(4, noCopies, 0)]
        try ledger.seedInventory(website, sourceLocationID: 9, scope: .topLoaders)
        try ledger.addOwnedInventory(listID: UUID(), listName: "New stock",
            rows: [.init(card: shared, quantity: 4), .init(card: new, quantity: 2)])
        let show = try ledger.create(name: "Show", startingCents: 10_000)
        let importedShared = try XCTUnwrap(ledger.inventory.first { $0.sourceInventoryID == 1 })
        let localShared = try XCTUnwrap(ledger.inventory.first { $0.isLocalAcquisition && $0.card.identity == shared.identity })
        let soldLot = try XCTUnwrap(ledger.inventory.first { $0.sourceInventoryID == 2 })
        let decliningLot = try XCTUnwrap(ledger.inventory.first { $0.sourceInventoryID == 3 })
        let sale = try ledger.recordTransaction(.init(kind: .sale, outgoing: [
            .init(inventoryID: importedShared.id, quantity: 2), .init(inventoryID: localShared.id, quantity: 1),
            .init(inventoryID: soldLot.id, quantity: 1), .init(inventoryID: decliningLot.id, quantity: 1)
        ], saleReceivedCents: 500), showID: show)

        let reopened = store(disk)
        XCTAssertEqual(reopened.book.websiteSourceRows(in: .topLoaders), website)
        let beforeExport = disk.bytes
        let saleExport = makeExport(inventory: reopened.inventory, websiteRows: reopened.book.websiteSourceRows(in: .topLoaders))
        XCTAssertTrue(saleExport.issues.isEmpty)
        XCTAssertEqual(saleExport.availableQuantity, 7)
        XCTAssertEqual(quantities(saleExport, .allStock), ["42101": 4, "42301": 1, "42501": 2])
        XCTAssertEqual(quantities(saleExport, .additionsOnly), ["42101": 1, "42501": 2])
        XCTAssertEqual(saleExport.quantity(for: .additionsOnly), 3)
        XCTAssertFalse(try saleExport.csv(for: .allStock).contains("42201"))
        XCTAssertEqual(disk.bytes, beforeExport)
        XCTAssertEqual(reopened.transactions, [sale])

        try reopened.undoTransaction(sale.id)
        let undone = store(disk)
        let restored = makeExport(inventory: undone.inventory, websiteRows: undone.book.websiteSourceRows(in: .topLoaders))
        XCTAssertEqual(quantities(restored, .allStock), ["42101": 7, "42201": 1, "42301": 2, "42501": 2])
        XCTAssertEqual(quantities(restored, .additionsOnly), ["42101": 4, "42501": 2])
    }

    func testWebsiteBaselineFollowsLatestSuccessfulRefreshAndDistinguishesKnownEmptyFromUnavailable() throws {
        let disk = Disk(), ledger = store(disk), original = card()
        XCTAssertNil(ledger.book.websiteSourceRows(in: .topLoaders))
        try ledger.addOwnedInventory(listID: UUID(), listName: "Local stock", rows: [.init(card: original, quantity: 2)])
        let local = makeExport(inventory: ledger.inventory, websiteRows: ledger.book.websiteSourceRows(in: .topLoaders))
        XCTAssertFalse(local.hasWebsiteBaseline)
        XCTAssertEqual(quantities(local, .allStock), ["42101": 2])
        XCTAssertNoThrow(try local.csv(for: .allStock))
        XCTAssertThrowsError(try local.csv(for: .additionsOnly))

        try ledger.seedInventory([], sourceLocationID: 9, scope: .topLoaders)
        XCTAssertEqual(store(disk).book.websiteSourceRows(in: .topLoaders), [])
        let knownEmpty = makeExport(inventory: ledger.inventory, websiteRows: ledger.book.websiteSourceRows(in: .topLoaders))
        XCTAssertTrue(knownEmpty.hasWebsiteBaseline)
        XCTAssertEqual(quantities(knownEmpty, .additionsOnly), ["42101": 2])
        XCTAssertEqual(try knownEmpty.csv(for: .additionsOnly), try knownEmpty.csv(for: .allStock))

        let fetched = [seed(11, original, 2), seed(12, card("422", sku: "42201"), 1)]
        try ledger.reconcileInventory(fetched, sourceLocationID: 9, snapshotID: Data("first website refresh".utf8), mode: .replace, scope: .topLoaders)
        let reopened = store(disk)
        XCTAssertEqual(reopened.book.websiteSourceRows(in: .topLoaders), fetched)
        let matching = makeExport(inventory: reopened.inventory, websiteRows: reopened.book.websiteSourceRows(in: .topLoaders))
        XCTAssertEqual(quantities(matching, .allStock), ["42101": 2, "42201": 1])
        XCTAssertTrue(matching.rows(for: .additionsOnly).isEmpty)
        XCTAssertThrowsError(try matching.csv(for: .additionsOnly))
    }

    func testReadOnlyWebsiteRefreshSuppressesUploadedAdditionsWithoutChangingWorkingStock() async throws {
        let disk = Disk(), ledger = store(disk)
        let normal = card()
        let wrongFoil = card(sku: "42101", printing: "Holofoil")
        let correctFoil = card(sku: "42102", printing: "Holofoil")
        try ledger.seedInventory([seed(1, normal, 2)], sourceLocationID: 9, scope: .binder)
        try ledger.addOwnedInventory(listID: UUID(), listName: "Foils for the show",
            rows: [.init(card: wrongFoil, quantity: 3)], location: .binder)
        let show = try ledger.create(name: "Show", startingCents: 10_000)
        let soldLot = try XCTUnwrap(ledger.inventory.first { $0.sourceInventoryID == 1 })
        let foilLot = try XCTUnwrap(ledger.inventory.first { $0.isLocalAcquisition })
        let sale = try ledger.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: soldLot.id, quantity: 2)], saleReceivedCents: 500, location: .binder), showID: show)

        let resolver = ShowInventorySKUResolver(location: .binder)
        try resolver.setSKU("42102", for: foilLot, currentInventory: ledger.inventory, allowSavedSKUReplacement: true)
        let overrides = resolver.skuOverrides(for: ledger.inventory)
        let destination = CardShowInventoryLocation(id: 9, name: "Card Show - Binder")
        let cached = ShowInventoryCSVExport(inventory: ledger.inventory, location: .binder, destination: destination,
            website: .saved(in: ledger.book, for: .binder, destination: destination), resolvedSKUs: overrides)
        XCTAssertEqual(quantities(cached, .additionsOnly), ["42102": 3])
        let fullBefore = try cached.csv(for: .allStock)
        let beforeBook = ledger.book
        let beforeBytes = disk.bytes

        let snapshot = CardShowInventorySnapshot(location: destination, rows: [
            .init(inventoryID: 91, card: normal, quantity: 5),
            .init(inventoryID: 92, card: correctFoil, quantity: 3),
            .init(inventoryID: 93, card: card("p:427", sku: "42701"), quantity: 20)
        ], fetchedAt: Date(timeIntervalSince1970: 1_900_000_000))
        let provider = WebsiteProvider([.success(snapshot)])
        let refreshed = try await ShowInventoryExportWebsiteSnapshot.fetch(using: provider, locationID: destination.id)
        XCTAssertEqual(provider.expectedLocations, [9])
        XCTAssertEqual(refreshed.location, snapshot.location)
        XCTAssertEqual(refreshed.fetchedAt, snapshot.fetchedAt)
        XCTAssertEqual(refreshed.seeds.map(\.sourceInventoryID), [91, 92, 93])

        XCTAssertEqual(resolver.skuOverrides(for: ledger.inventory), [foilLot.id: "42102"])
        let export = ShowInventoryCSVExport(inventory: ledger.inventory, location: .binder, destination: destination, website: refreshed,
            resolvedSKUs: resolver.skuOverrides(for: ledger.inventory))
        XCTAssertEqual(quantities(export, .allStock), ["42102": 3])
        XCTAssertEqual(try export.csv(for: .allStock), fullBefore)
        XCTAssertEqual(export.quantity(for: .additionsOnly), 0)
        XCTAssertThrowsError(try export.csv(for: .additionsOnly))
        XCTAssertEqual(ledger.inventory.first { $0.id == soldLot.id }?.quantity, 0)
        XCTAssertEqual(ledger.inventory.first { $0.id == foilLot.id }?.card.identity.skuID, "42101")
        XCTAssertEqual(ledger.transactions, [sale])
        XCTAssertEqual(ledger.book, beforeBook)
        XCTAssertEqual(disk.bytes, beforeBytes)
    }

    func testRejectedWebsiteExportRefreshReturnsNoComparisonForWrongLocationOrIncompleteStock() async throws {
        let date = Date(timeIntervalSince1970: 1_900_000_000)
        let location = CardShowInventoryLocation(id: 10, name: ShowInventoryLocation.topLoaders.fixtureWebsiteName)
        let row = CardShowInventoryRow(inventoryID: 91, card: card(), quantity: 2)
        let incomplete = CardShowInventorySnapshot(location: location, rows: [row, row], fetchedAt: date)
        let wrongLocation = CardShowInventorySnapshot(location: .init(id: 10, name: " "),
            rows: [row], fetchedAt: date)
        let changedLocation = CardShowInventorySnapshot(location: .init(id: 11, name: ShowInventoryLocation.topLoaders.fixtureWebsiteName),
            rows: [row], fetchedAt: date)
        let empty = CardShowInventorySnapshot(location: location, rows: [], fetchedAt: date)
        let provider = WebsiteProvider([.failure(.signInRequired), .failure(.networkUnavailable),
            .success(wrongLocation), .success(incomplete), .success(changedLocation), .success(empty)])

        let failures: [CardShowInventoryFailure] = [.signInRequired, .networkUnavailable,
            .invalidResponse, .invalidResponse, .locationChanged]
        for expected in failures {
            do {
                _ = try await ShowInventoryExportWebsiteSnapshot.fetch(using: provider, locationID: 10)
                XCTFail("A rejected website response must not publish a comparison.")
            } catch {
                XCTAssertEqual(error as? CardShowInventoryFailure, expected)
            }
        }
        let result = try await ShowInventoryExportWebsiteSnapshot.fetch(using: provider, locationID: 10)
        XCTAssertTrue(result.seeds.isEmpty)
        XCTAssertTrue(ShowInventoryCSVExport(inventory: [], location: .topLoaders, destination: location, website: result).hasWebsiteBaseline)
        XCTAssertEqual(provider.expectedLocations, [10, 10, 10, 10, 10, 10])
    }

    func testGamePrintingConditionAndLanguageAllParticipateInUniqueSKUResolution() throws {
        let variants = [
            card(sku: "50001"), card(sku: "50002", printing: "Holofoil"),
            card(sku: "50003", condition: "Lightly Played"), card(sku: "50004", language: "Japanese"),
            card(sku: "50005", game: "Yu-Gi-Oh!")
        ]
        let website = variants.enumerated().map { seed($0.offset + 1, $0.element, 1) }
        var missingFoil = variants[1]
        missingFoil.identity.skuID = nil
        missingFoil.identity.game = "Pokemon"
        missingFoil.identity.productID = "421"
        let stock = variants.filter { $0.identity.printing != "Holofoil" }
            .map { ShowInventoryItem(card: $0, quantity: 1) } + [ShowInventoryItem(card: missingFoil, quantity: 3)]
        let export = makeExport(inventory: stock, websiteRows: website)
        XCTAssertTrue(export.issues.isEmpty)
        XCTAssertEqual(quantities(export, .allStock), ["50001": 1, "50002": 3, "50003": 1, "50004": 1, "50005": 1])
        XCTAssertEqual(quantities(export, .additionsOnly), ["50002": 2])
        let foil = try XCTUnwrap(export.rows(for: .additionsOnly).first)
        XCTAssertEqual(foil.card.identity.printing, "Holofoil")
        XCTAssertEqual(foil.card.identity.language, "English")
        XCTAssertEqual(foil.card.identity.condition, "Near Mint")
    }

    func testMissingSKURequiresUniqueEvidenceAndMalformedOrConflictingSKUsBlockExport() throws {
        let missing = ShowInventoryItem(card: card("12345", sku: nil), quantity: 2)
        let unresolved = makeExport(inventory: [missing], websiteRows: nil)
        XCTAssertTrue(unresolved.issues.contains { $0.kind == .unresolvedCard && $0.rowIDs.contains(missing.id) })
        XCTAssertThrowsError(try unresolved.csv(for: .allStock))

        let known = ShowInventoryItem(card: card("12345", sku: "94001"), quantity: 1)
        let inferred = makeExport(inventory: [missing, known], websiteRows: nil)
        XCTAssertTrue(inferred.issues.isEmpty)
        XCTAssertEqual(quantities(inferred, .allStock), ["94001": 3])
        let resolved = makeExport(inventory: [missing], websiteRows: nil, resolvedSKUs: [missing.id: "94001"])
        XCTAssertTrue(resolved.issues.isEmpty)
        XCTAssertEqual(quantities(resolved, .allStock), ["94001": 2])

        let another = ShowInventoryItem(card: card("12345", sku: "94002"), quantity: 1)
        let ambiguous = makeExport(inventory: [missing, known, another], websiteRows: nil)
        XCTAssertTrue(ambiguous.issues.contains { $0.kind == .ambiguousIdentity })
        XCTAssertThrowsError(try ambiguous.csv(for: .allStock))

        let differentCondition = ShowInventoryItem(card: card("12345", sku: "94001", condition: "Lightly Played"), quantity: 1)
        let conflicting = makeExport(inventory: [known, differentCondition], websiteRows: nil)
        XCTAssertTrue(conflicting.issues.contains { $0.kind == .conflictingSKU })
        XCTAssertThrowsError(try conflicting.csv(for: .allStock))

        for sku in ["0", "1e3", " 94001", "123456789012345678901"] {
            let bad = ShowInventoryItem(card: card("12345", sku: sku), quantity: 1)
            let invalid = makeExport(inventory: [known, bad], websiteRows: nil)
            XCTAssertTrue(invalid.issues.contains { $0.kind == .invalidSKU && $0.rowIDs.contains(bad.id) }, sku)
            XCTAssertThrowsError(try invalid.csv(for: .allStock))
        }
    }

    func testExportOnlyCorrectionOfWrongSavedSKULeavesWorkingStockAndLedgerUntouched() throws {
        let disk = Disk(), ledger = store(disk)
        let normal = card(sku: "42101")
        let foilWithWrongSavedSKU = card(sku: "42101", printing: "Holofoil")
        try ledger.seedInventory([seed(1, normal, 2)], sourceLocationID: 9, scope: .topLoaders)
        try ledger.addOwnedInventory(listID: UUID(), listName: "Wrong saved variant",
            rows: [.init(card: foilWithWrongSavedSKU, quantity: 3)])
        let foilLot = try XCTUnwrap(ledger.inventory.first { $0.isLocalAcquisition })
        let beforeExport = disk.bytes
        let conflicting = makeExport(inventory: ledger.inventory, websiteRows: ledger.book.websiteSourceRows(in: .topLoaders))
        XCTAssertTrue(conflicting.issues.contains { $0.kind == .conflictingSKU && $0.rowIDs.contains(foilLot.id) })
        XCTAssertThrowsError(try conflicting.csv(for: .allStock))

        let corrected = makeExport(inventory: ledger.inventory, websiteRows: ledger.book.websiteSourceRows(in: .topLoaders),
            resolvedSKUs: [foilLot.id: "42102"])
        let additions = try corrected.csv(for: .additionsOnly)
        XCTAssertTrue(additions.contains("\"42102\""))
        XCTAssertFalse(additions.contains("\"42101\""))
        XCTAssertEqual(quantities(corrected, .allStock), ["42101": 2, "42102": 3])
        XCTAssertEqual(quantities(corrected, .additionsOnly), ["42102": 3])
        XCTAssertEqual(disk.bytes, beforeExport)
        XCTAssertEqual(store(disk).inventory.first { $0.id == foilLot.id }?.card.identity, foilWithWrongSavedSKU.identity)
    }

    func testRecountedSKUReplacesStaleCorrectionInPhysicalAndWebsiteExports() throws {
        let disk = Disk(), ledger = store(disk)
        let unverified = card("421", sku: nil)
        try ledger.addOwnedInventory(listID: UUID(), listName: "Before the show",
            rows: [.init(card: unverified, quantity: 3)])
        let lot = try XCTUnwrap(ledger.inventory.first)
        let resolver = ShowInventorySKUResolver()
        try resolver.setSKU("11111", for: lot, currentInventory: ledger.inventory)
        XCTAssertEqual(resolver.skuOverrides(for: ledger.inventory), [lot.id: "11111"])

        var verified = unverified
        verified.identity.productID = "p:421"
        verified.identity.skuID = "42101"
        let rows = (0..<3).map { _ in ShowIncomingCard(card: verified) }
        try ledger.replaceWithOwnedCount(rows, expectedInventory: ledger.inventory, expectedRescanID: nil)
        let live = store(disk)
        XCTAssertTrue(live.isLoaded)
        let counted = try XCTUnwrap(live.inventory.first { $0.id == lot.id })
        XCTAssertEqual(counted.recountedSKU, "42101")
        XCTAssertEqual(counted.card, unverified)
        let overrides = resolver.skuOverrides(for: live.inventory)
        XCTAssertTrue(overrides.isEmpty)

        let physical = PhysicalInventoryCSVExport(inventory: live.inventory, location: .topLoaders)
        XCTAssertEqual(physical.quantity, 3)
        XCTAssertEqual(physical.rows.first?.card.identity.skuID, "42101")
        XCTAssertTrue(physical.csv.contains("\"42101\""))
        XCTAssertFalse(physical.csv.contains("\"11111\""))
        let website = makeExport(inventory: live.inventory, websiteRows: [seed(1, verified, 1)],
            resolvedSKUs: overrides)
        XCTAssertEqual(quantities(website, .allStock), ["42101": 3])
        XCTAssertEqual(quantities(website, .additionsOnly), ["42101": 2])
        let csv = try website.csv(for: .additionsOnly)
        XCTAssertTrue(csv.contains("\"42101\""))
        XCTAssertFalse(csv.contains("\"11111\""))
    }

    func testPartiallyObservedSKURequiresReviewWhenWebsiteHasADifferentSKU() throws {
        let disk = Disk(), ledger = store(disk)
        let unverified = card(sku: nil)
        try ledger.addOwnedInventory(listID: UUID(), listName: "Original stock",
            rows: [.init(card: unverified, quantity: 3)])
        let original = try XCTUnwrap(ledger.inventory.first)
        let resolver = ShowInventorySKUResolver()
        let websiteSKU = "42102"
        try resolver.setSKU(websiteSKU, for: original, currentInventory: ledger.inventory)

        let observedSKU = "42101"
        try ledger.replaceWithOwnedCount([.init(card: card(sku: observedSKU)), .init(card: unverified, quantity: 2)],
            expectedInventory: ledger.inventory, expectedRescanID: nil)
        let live = store(disk)
        let partial = try XCTUnwrap(live.inventory.first { $0.id == original.id })
        XCTAssertEqual(partial.observedRescanSKU, observedSKU)
        XCTAssertNil(partial.recountCard.identity.skuID)
        XCTAssertFalse(ShowInventorySKUResolver.supportsLookup(for: partial))
        XCTAssertTrue(resolver.skuOverrides(for: live.inventory).isEmpty)
        let website = [seed(1, card(sku: websiteSKU), 1)]
        let blocked = makeExport(inventory: live.inventory, websiteRows: website)
        XCTAssertEqual(blocked.availableQuantity, 3)
        XCTAssertTrue(blocked.issues.contains { $0.kind == .unresolvedCard && $0.rowIDs == [partial.id] })
        XCTAssertThrowsError(try blocked.csv(for: .allStock))
        XCTAssertThrowsError(try blocked.csv(for: .additionsOnly))
        let blank = makeExport(inventory: live.inventory, websiteRows: website, resolvedSKUs: [partial.id: ""])
        XCTAssertThrowsError(try blank.csv(for: .additionsOnly))

        try resolver.setSKU(websiteSKU, for: partial, currentInventory: live.inventory)
        let reviewed = makeExport(inventory: live.inventory, websiteRows: website,
            resolvedSKUs: resolver.skuOverrides(for: live.inventory))
        XCTAssertTrue(reviewed.issues.isEmpty)
        XCTAssertEqual(quantities(reviewed, .allStock), [websiteSKU: 3])
        XCTAssertEqual(quantities(reviewed, .additionsOnly), [websiteSKU: 2])
        XCTAssertFalse(try reviewed.csv(for: .additionsOnly).contains("\"\(observedSKU)\""))
        XCTAssertNil(store(disk).inventory.first?.recountCard.identity.skuID)
    }

    func testInvalidImmutableWebsiteRowsBlockAdditionsWhileIndependentWorkingStockCanExport() throws {
        let known = ShowInventoryItem(card: card("429", sku: "42901"), quantity: 2)
        let conflictingSKU = [seed(1, card(), 3), seed(2, card("422", sku: "42101"), 4)]
        let missingSKU = [seed(1, card("423", sku: nil), 3)]
        for website in [conflictingSKU, missingSKU] {
            let export = makeExport(inventory: [known], websiteRows: website)
            XCTAssertFalse(export.hasWebsiteBaseline)
            XCTAssertEqual(quantities(export, .allStock), ["42901": 2])
            XCTAssertNoThrow(try export.csv(for: .allStock))
            XCTAssertThrowsError(try export.csv(for: .additionsOnly))
        }
        let reviewed = makeExport(inventory: [known], websiteRows: conflictingSKU,
            resolvedSKUs: [known.id: "42902"])
        XCTAssertEqual(quantities(reviewed, .allStock), ["42902": 2])
        XCTAssertThrowsError(try reviewed.csv(for: .additionsOnly))
    }

    func testTrackingCatalogIDsRequireAnIndependentlyConfirmedTCGplayerSKU() throws {
        for product in ["t:710", "ts:710", "u:710"] {
            let stock = ShowInventoryItem(card: card(product, sku: "71001"), quantity: 1)
            let export = makeExport(inventory: [stock], websiteRows: nil)
            XCTAssertThrowsError(try export.csv(for: .allStock), product)

            let confirmed = makeExport(inventory: [stock], websiteRows: nil,
                resolvedSKUs: [stock.id: "88001"])
            let csv = try confirmed.csv(for: .allStock)
            XCTAssertTrue(csv.contains("\"88001\""))
            XCTAssertFalse(csv.contains("\"71001\""))
        }
    }

    func testReviewedTrackingCatalogSKUCanMatchTheExactWebsiteVariant() throws {
        let disk = Disk(), ledger = store(disk)
        let websiteCard = card(sku: "88001")
        let website = [seed(1, websiteCard, 2)]
        var nativeCard = websiteCard
        nativeCard.identity.productID = "t:710"
        nativeCard.identity.skuID = "71001"
        try ledger.addOwnedInventory(listID: UUID(), listName: "Local cards",
            rows: [.init(card: nativeCard, quantity: 3)])
        let native = try XCTUnwrap(ledger.inventory.first)
        let stock = ledger.inventory
        let before = disk.bytes

        let missing = makeExport(inventory: stock, websiteRows: website)
        XCTAssertThrowsError(try missing.csv(for: .allStock))
        XCTAssertThrowsError(try missing.csv(for: .additionsOnly))

        let overrides = [native.id: "88001"]
        let confirmed = makeExport(inventory: stock, websiteRows: website, resolvedSKUs: overrides)
        XCTAssertEqual(quantities(confirmed, .allStock), ["88001": 3])
        XCTAssertEqual(quantities(confirmed, .additionsOnly), ["88001": 1])
        XCTAssertTrue(try confirmed.csv(for: .additionsOnly).contains("\"88001\""))

        var wrongNumber = native
        wrongNumber.card.number = "2"
        var wrongCondition = native
        wrongCondition.card.identity.condition = "Lightly Played"
        for different in [wrongNumber, wrongCondition] {
            let conflict = makeExport(inventory: [different], websiteRows: website, resolvedSKUs: overrides)
            XCTAssertTrue(conflict.issues.contains { $0.kind == .conflictingSKU && $0.rowIDs.contains(native.id) })
            XCTAssertThrowsError(try conflict.csv(for: .allStock))
            XCTAssertThrowsError(try conflict.csv(for: .additionsOnly))
        }
        XCTAssertEqual(store(disk).inventory.first?.card, nativeCard)
        XCTAssertEqual(disk.bytes, before)
    }

    func testCSVIsDeterministicAcrossGamesAndEscapesMetadataWithoutPriceColumns() throws {
        var pokemon = card("420", sku: "0004200", printing: "Holofoil")
        pokemon.name = "=Fixture, \"quoted\""
        pokemon.set = "  +Fixture set"
        let magic = card("520", sku: "52001", game: "Magic: The Gathering")
        let working = [ShowInventoryItem(card: magic, quantity: 1), ShowInventoryItem(card: pokemon, quantity: 2)]
        var websitePokemon = pokemon
        websitePokemon.identity.skuID = "4200"
        let website = [seed(2, magic, 0), seed(1, websitePokemon, 1)]
        let forward = makeExport(inventory: working, websiteRows: website)
        let reverse = makeExport(inventory: Array(working.reversed()), websiteRows: Array(website.reversed()))
        let full = try forward.csv(for: .allStock)
        XCTAssertEqual(forward.rows(for: .allStock).map(\.skuID), ["4200", "52001"])
        XCTAssertEqual(quantities(forward, .additionsOnly), ["4200": 1, "52001": 1])
        XCTAssertEqual(full, try reverse.csv(for: .allStock))
        XCTAssertEqual(try forward.csv(for: .additionsOnly), try reverse.csv(for: .additionsOnly))
        let lines = full.components(separatedBy: "\r\n")
        XCTAssertEqual(lines.first, header)
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(lines.last, "")
        XCTAssertTrue(full.contains("\"4200\",\"'=Fixture, \"\"quoted\"\"\""))
        XCTAssertTrue(full.contains("\"'  +Fixture set\""))
        XCTAssertTrue(full.contains("\"Holofoil\",\"English\",\"2\",\"Card Show - Toploaders\""))
        XCTAssertFalse(full.contains("734.12"))
        XCTAssertFalse(full.lowercased().contains("market_price"))
    }
}
