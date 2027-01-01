import XCTest
@testable import CardShowScanner

@MainActor final class PriceTagDesignTests: XCTestCase {
    private func temporaryRoot() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func card(_ name: String, condition: String = "Near Mint") -> CardCandidate {
        CardCandidate(identity: .init(game: "Pokémon", productID: "p:42", printing: "Normal", condition: condition),
                      name: name, set: "Base Set", number: "42", marketPrice: 10, confidence: 100, printings: ["Normal"])
    }

    func testDefaultsSurviveRelaunchByProfileAndLocationAndCanBeOverriddenForOneJob() throws {
        let root = temporaryRoot()
        let first = InventoryProfile.original.root(in: root).appendingPathComponent("price-tag-designs.plist")
        let second = InventoryProfile(id: UUID(), name: "Alex").root(in: root).appendingPathComponent("price-tag-designs.plist")
        let store = PriceTagDesignStore(url: first)
        XCTAssertNil(store.error)
        XCTAssertNil(PriceTagDesignChoice.automatic.resolve(for: .binder, in: store))
        let standard = PriceTagDesign.branded(), special = PriceTagDesign.details()
        let locations: [ShowInventoryLocation] = [.binder, .local(UUID()), .website(101)]
        try store.save(standard)
        try store.save(special)
        XCTAssertNil(store.defaultID)
        try store.setDefault(standard.id)
        for scope in locations { try store.setDefault(special.id, for: scope) }
        let loaded = PriceTagDesignStore(url: first)
        XCTAssertEqual(loaded.designs, [standard, special])
        XCTAssertEqual(loaded.preferred(for: nil), standard)
        XCTAssertEqual(loaded.preferred(for: .unassigned), standard)
        for scope in locations {
            XCTAssertEqual(PriceTagDesignChoice.automatic.resolve(for: scope, in: loaded), special)
            XCTAssertEqual(PriceTagDesignChoice.template(standard.id).resolve(for: scope, in: loaded), standard)
            XCTAssertNil(PriceTagDesignChoice.builtIn.resolve(for: scope, in: loaded))
            XCTAssertEqual(loaded.assignedID(for: scope), special.id)
        }
        XCTAssertTrue(PriceTagDesignStore(url: second).designs.isEmpty)
        try loaded.setDefault(nil, for: .binder)
        XCTAssertEqual(loaded.preferred(for: .binder), standard)
        try loaded.delete(special.id)
        let afterDeletion = PriceTagDesignStore(url: first)
        for scope in locations {
            XCTAssertNil(afterDeletion.assignedID(for: scope))
            XCTAssertEqual(afterDeletion.preferred(for: scope), standard)
        }
        try afterDeletion.delete(standard.id)
        XCTAssertNil(PriceTagDesignStore(url: first).defaultID)
    }

    func testDuplicateNamesAndUnknownAssignmentsDoNotOverwriteSavedDesigns() throws {
        let url = temporaryRoot().appendingPathComponent("templates.plist")
        let store = PriceTagDesignStore(url: url)
        var design = PriceTagDesign.branded()
        design.name = "  Table 1 "
        try store.save(design)
        XCTAssertEqual(store.designs.first?.name, "Table 1")
        var duplicate = PriceTagDesign.details()
        duplicate.name = "table 1"
        XCTAssertThrowsError(try store.save(duplicate))
        XCTAssertThrowsError(try store.setDefault(duplicate.id))
        design.name = "Table 2"
        try store.save(design)
        XCTAssertEqual(PriceTagDesignStore(url: url).designs, [design])
    }

    func testCorruptLibraryIsPreservedAndCanBeReloaded() throws {
        let url = temporaryRoot().appendingPathComponent("templates.plist")
        let initial = PriceTagDesignStore(url: url)
        let design = PriceTagDesign.deal()
        try initial.save(design)
        let original = try Data(contentsOf: url)
        let broken = Data("partial plist".utf8)
        try broken.write(to: url)
        let store = PriceTagDesignStore(url: url)
        XCTAssertNotNil(store.error)
        XCTAssertThrowsError(try store.save(.branded()))
        XCTAssertThrowsError(try store.delete(design.id))
        XCTAssertEqual(try Data(contentsOf: url), broken)
        try original.write(to: url)
        store.reload()
        XCTAssertNil(store.error)
        XCTAssertEqual(store.designs, [design])
    }

    func testFieldValidationProtectsLegibilityAndPrintableBounds() throws {
        for starter in [PriceTagDesign.deal(), .graded(), .details(), .branded(), .seller("WG")] {
            XCTAssertNoThrow(try starter.validate())
        }
        XCTAssertThrowsError(try PriceTagDesign.seller("  ").validate())
        var design = PriceTagDesign.deal()
        design.elements[0].x = .nan
        XCTAssertThrowsError(try design.validate())
        design.elements[0].x = 5
        XCTAssertThrowsError(try design.validate())
        design.elements[0].constrain()
        XCTAssertNoThrow(try design.validate())
        design.elements.append(.init(kind: .price))
        XCTAssertThrowsError(try design.validate())
        design.elements = [.init(kind: .text)]
        XCTAssertThrowsError(try design.validate())
        design.elements.append(.init(kind: .price))
        design.elements[0].text = "\n"
        XCTAssertThrowsError(try design.validate())
        design.elements[0].text = "Show special"
        XCTAssertNoThrow(try design.validate())
        design.elements.append(.init(kind: .logo))
        XCTAssertThrowsError(try design.validate())
        design.elements[0] = .init(kind: .horizontalLine)
        XCTAssertThrowsError(try design.validate())
        design.elements.removeLast()
        design.elements[0].width = 0.48
        design.elements.append(.init(kind: .verticalLine))
        XCTAssertNoThrow(try design.validate())
        design.elements[0].width = 0.7
        XCTAssertThrowsError(try design.validate())
    }

    func testOneLotCanPrintDifferentArtworkAtTwoLocationsAndFreezeItInTheQueue() throws {
        let root = temporaryRoot()
        let store = PriceTagDesignStore(url: root.appendingPathComponent("templates.plist"))
        let ledger = ShowBudgetStore(read: { _ in nil }, write: { _, _ in })
        let approvals = TagApprovalStore(url: root.appendingPathComponent("approvals"), read: { _ in nil }, write: { _, _ in })
        let listID = UUID()
        try ledger.addOwnedInventory(listID: listID, listName: "Split", rows: [
            .init(card: card("Pikachu"), quantity: 3, inventoryLocation: .topLoaders)
        ])
        let id = try XCTUnwrap(ledger.inventory.first?.id)
        try ledger.moveInventory(itemID: id, quantity: 1, from: .topLoaders, to: .binder)
        let top = ShowInventorySelectionKey(lotID: id, location: .topLoaders)
        let binder = ShowInventorySelectionKey(lotID: id, location: .binder)
        let batch = try SelectedInventoryLabelBatch(quantities: [top: 2, binder: 1], stock: ledger,
            sourceID: .list(listID), includedLocations: [.topLoaders, .binder])
        let lot = try XCTUnwrap(batch.inventory.first)
        let draft = InventoryLabelBatch.draft(for: lot, mode: .custom, marketQuotes: [:], store: approvals)
        let tag = try XCTUnwrap(draft.tag)
        try approvals.approve([.init(id: id, approvedTag: tag, currentMarket: 10, isManualOverride: false)])
        let bases = batch.ordinaryPrintBases(stock: ledger, approvals: approvals, queueEntries: [])
        var standard = PriceTagDesign.branded()
        let special = PriceTagDesign.details()
        try store.save(standard)
        try store.save(special)
        try store.setDefault(standard.id)
        try store.setDefault(special.id, for: .binder)
        let layout = InventoryTagLayouts(choice: .automatic, location: .topLoaders, selected: batch, store: store)
        var metrics = LabelPreparationMetrics()
        let bits = try layout.prepare([draft], metrics: &metrics)
        XCTAssertNotEqual(bits[top], bits[binder])
        let entries = try batch.queueEntries(for: draft, pricingRevisionID: approvals.record(for: id)?.priceRevisionID,
                                              bases: bases) { key in
            (layout.configured(draft, at: key.location), try XCTUnwrap(bits[key]))
        }
        let saved = try JSONEncoder().encode(entries)
        standard.name = "Edited"
        standard.borderWidth = 4
        try store.save(standard)
        try store.delete(special.id)
        let restored = try JSONDecoder().decode([LabelQueueEntry].self, from: saved)
        XCTAssertEqual(restored.count, 3)
        XCTAssertEqual(restored.filter { $0.stockLocation == .topLoaders }.map(\.styleTitle), ["Logo & price", "Logo & price"])
        let binderCopy = try XCTUnwrap(restored.first { $0.stockLocation == .binder })
        XCTAssertEqual(binderCopy.styleTitle, special.name)
        XCTAssertEqual(binderCopy.raster, bits[binder])
        XCTAssertTrue(restored.allSatisfy { $0.stickerTag == tag })
        XCTAssertEqual(ledger.inventory.first?.quantity, 3)
        XCTAssertEqual(layout.configured(draft, at: .binder).design, standard)
    }

    func testRepeatedPriceAndLogoAreRenderedOnceWithinTheSameBatch() throws {
        let store = PriceTagDesignStore(url: temporaryRoot().appendingPathComponent("templates.plist"))
        let template = PriceTagDesign.branded()
        try store.save(template)
        let first = InventoryLabelDraft(savedRowID: UUID(), card: card("Pikachu"))
        let second = InventoryLabelDraft(savedRowID: UUID(), card: card("Raichu"))
        let layout = InventoryTagLayouts(choice: .template(template.id), location: .binder, selected: nil, store: store)
        var metrics = LabelPreparationMetrics()
        let bits = try layout.prepare([first, second], metrics: &metrics)
        XCTAssertEqual(bits.count, 2)
        XCTAssertEqual(metrics.renderCount, 1)
        XCTAssertEqual(metrics.rasterReuseCount, 1)
        var other = first
        other.design = .deal()
        XCTAssertNotEqual(LabelPriceRasterKey(other), LabelPriceRasterKey(layout.configured(first)))
        XCTAssertNotEqual(LabelPriceRasterKey(first), LabelPriceRasterKey(layout.configured(first)))
    }

    func testSellerTemplatePrintsEachConditionForIdenticalCardsAtTheSamePrice() throws {
        let url = temporaryRoot().appendingPathComponent("templates.plist")
        let store = PriceTagDesignStore(url: url)
        let design = PriceTagDesign.seller("WG")
        try store.save(design)
        try store.setDefault(design.id, for: .binder)
        let ledger = ShowBudgetStore(read: { _ in nil }, write: { _, _ in })
        let listID = UUID()
        try ledger.addOwnedInventory(listID: listID, listName: "Same card", rows: [
            .init(card: card("Pikachu", condition: "Near Mint"), quantity: 1, inventoryLocation: .binder),
            .init(card: card("Pikachu", condition: "Lightly Played"), quantity: 1, inventoryLocation: .binder)
        ])
        let quantities = Dictionary(uniqueKeysWithValues: ledger.inventory.map {
            (ShowInventorySelectionKey(lotID: $0.id, location: .binder), 1)
        })
        let batch = try SelectedInventoryLabelBatch(quantities: quantities, stock: ledger,
            sourceID: .list(listID), includedLocations: [.binder])
        let drafts = batch.inventory.map { InventoryLabelDraft(item: $0) }
        let nm = try XCTUnwrap(drafts.first { $0.condition == "NM" })
        let lp = try XCTUnwrap(drafts.first { $0.condition == "LP" })
        XCTAssertEqual(nm.tag, lp.tag)
        let price = try XCTUnwrap(nm.priceText)
        XCTAssertFalse(price.isEmpty)
        let layout = InventoryTagLayouts(choice: .automatic, location: .binder, selected: batch,
                                         store: PriceTagDesignStore(url: url))
        var metrics = LabelPreparationMetrics()
        let bits = try layout.prepare(drafts, metrics: &metrics)
        XCTAssertEqual(bits.count, 2)
        XCTAssertEqual(metrics.rasterReuseCount, 0)
        let first = try XCTUnwrap(bits[.init(lotID: nm.id, location: .binder)])
        let second = try XCTUnwrap(bits[.init(lotID: lp.id, location: .binder)])
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first, try InventoryLabelRenderer.renderRaster(design: design,
            content: .init(price: price, condition: "NM"), paper: nm.paperSize))
        XCTAssertEqual(second, try InventoryLabelRenderer.renderRaster(design: design,
            content: .init(price: price, condition: "LP"), paper: lp.paperSize))
    }

    func testEqualPricesCannotReuseDifferentCardDetails() throws {
        let store = PriceTagDesignStore(url: temporaryRoot().appendingPathComponent("templates.plist"))
        let template = PriceTagDesign.details()
        try store.save(template)
        let first = InventoryLabelDraft(savedRowID: UUID(), card: card("Pikachu"))
        let second = InventoryLabelDraft(savedRowID: UUID(), card: card("Raichu"))
        XCTAssertEqual(first.tag, second.tag)
        let layout = InventoryTagLayouts(choice: .template(template.id), location: .binder, selected: nil, store: store)
        var metrics = LabelPreparationMetrics()
        let bits = try layout.prepare([first, second], metrics: &metrics)
        let a = try XCTUnwrap(bits[.init(lotID: first.id, location: .binder)])
        let b = try XCTUnwrap(bits[.init(lotID: second.id, location: .binder)])
        XCTAssertNotEqual(a, b)
    }
}
