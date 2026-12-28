import XCTest
@testable import CardShowScanner

@MainActor final class ShowWebsiteLocationsTests: XCTestCase {
    func testDirectoryBrowsesOnlyImmediateChildrenAndPreservesSelectableFolderNameCollisions() {
        let flat = CardShowInventoryLocation(id: 20, name: "Pokémon")
        let series = CardShowInventoryLocation(id: 21, name: "Pokémon_Case")
        let two = CardShowInventoryLocation(id: 22, name: "Pokémon_Case_2")
        let ten = CardShowInventoryLocation(id: 23, name: "Pokémon_Case_10")
        let duplicate = CardShowInventoryLocation(id: 24, name: "Pokémon_Case_2")
        let directory = WebsiteLocationDirectory([ten, duplicate, series, two, flat, two])
        XCTAssertEqual(directory.contents(at: [], search: ""), [.folder(["Pokémon"]), .location(flat)])
        XCTAssertEqual(directory.contents(at: ["Pokémon"], search: ""), [.folder(["Pokémon", "Case"]), .location(series)])
        XCTAssertEqual(directory.contents(at: ["Pokémon", "Case"], search: ""),
                       [.location(two), .location(duplicate), .location(ten)])
        XCTAssertEqual(directory.contents(at: ["Pokemon"], search: ""), [])
    }

    func testDirectoryTreatsMalformedNamesAsFlatAndKeepsExactSegmentsAndIDs() {
        let names = ["_Start", "End_", "A__B", "A_   _B"]
        let flat = names.enumerated().map { CardShowInventoryLocation(id: $0.offset + 1, name: $0.element) }
        let exact = CardShowInventoryLocation(id: 91, name: "Trade Box_Case 07_004")
        let lower = CardShowInventoryLocation(id: 92, name: "trade box_Case 07_4")
        let directory = WebsiteLocationDirectory(flat + [exact, lower])
        for name in names { XCTAssertEqual(WebsiteLocationDirectory.path(for: name), [name]) }
        XCTAssertEqual(WebsiteLocationDirectory.path(for: exact.name), ["Trade Box", "Case 07", "004"])
        XCTAssertEqual(WebsiteLocationDirectory.path(for: "With spaces_ B "), ["With spaces", " B "])
        let root = Set(directory.contents(at: [], search: "  "))
        XCTAssertEqual(root, Set(flat.map(WebsiteLocationDirectory.Entry.location) + [.folder(["Trade Box"]), .folder(["trade box"])]))
        XCTAssertEqual(directory.contents(at: ["Trade Box", "Case 07"], search: ""), [.location(exact)])
        XCTAssertEqual(directory.contents(at: ["trade box", "Case 07"], search: ""), [.location(lower)])
    }

    func testDirectorySearchIsGlobalAndFolderHitsCanOpenTheirExactPath() {
        let first = CardShowInventoryLocation(id: 7, name: "Storefront_Café 2_001")
        let second = CardShowInventoryLocation(id: 9, name: "Warehouse_Café 2_011")
        let third = CardShowInventoryLocation(id: 10, name: "Warehouse_Café 2_Case_012")
        let directory = WebsiteLocationDirectory([third, second, first])
        let results = directory.contents(at: ["Other"], search: "CAFÉ 2")
        XCTAssertEqual(Set(results), [.folder(["Storefront", "Café 2"]), .folder(["Warehouse", "Café 2"]),
                                     .folder(["Warehouse", "Café 2", "Case"]), .location(first), .location(second), .location(third)])
        XCTAssertEqual(directory.contents(at: [], search: "WAREHOUSE_CAFE 2_CASE_012"), [.location(third)])
        XCTAssertEqual(directory.contents(at: [], search: "011"), [.location(second)])
        XCTAssertEqual(directory.contents(at: ["Warehouse", "Café 2"], search: ""),
                       [.folder(["Warehouse", "Café 2", "Case"]), .location(second)])
        XCTAssertTrue(directory.contents(at: [], search: "missing").isEmpty)
        XCTAssertEqual(directory.closestFolder(to: ["Warehouse", "Removed"]), ["Warehouse"])
        XCTAssertEqual(directory.closestFolder(to: ["Missing", "Folder"]), [])
    }

    func testDirectoryHandlesEmptySingleAndLargeCatalogs() {
        XCTAssertEqual(WebsiteLocationDirectory([]).contents(at: [], search: ""), [])
        let single = CardShowInventoryLocation(id: 1, name: "Flat")
        XCTAssertEqual(WebsiteLocationDirectory([single]).contents(at: [], search: ""), [.location(single)])
        let nested = CardShowInventoryLocation(id: 2, name: "Box_001")
        let singleFolder = WebsiteLocationDirectory([nested])
        XCTAssertEqual(singleFolder.contents(at: [], search: ""), [.folder(["Box"])])
        XCTAssertEqual(singleFolder.contents(at: ["Box"], search: ""), [.location(nested)])
        let rows = (1...642).map { CardShowInventoryLocation(id: $0, name: "Storage_Case_\($0)") }
        let index = WebsiteLocationDirectory(Array(rows.reversed()))
        XCTAssertEqual(index.contents(at: [], search: ""), [.folder(["Storage"])])
        XCTAssertEqual(index.contents(at: ["Storage", "Case"], search: ""), rows.map(WebsiteLocationDirectory.Entry.location))
        XCTAssertEqual(index.contents(at: [], search: "642"), [.location(rows[641])])
    }

    private func store() -> ShowBudgetStore {
        ShowBudgetStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                        read: { _ in nil }, write: { _, _ in })
    }

    func testLastBrowsedInventoryPersistsByIDAcrossRenamesAndCanBeCleared() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ledger = store()
        let registry = ShowWebsiteLocations(defaults: defaults)
        let first = CardShowInventoryLocation(id: 73, name: "Display")
        let second = CardShowInventoryLocation(id: 74, name: "Display")
        try registry.setIncluded(true, destination: first, store: ledger)
        try registry.setIncluded(true, destination: second, store: ledger)
        XCTAssertNil(registry.lastBrowsedInventory)

        registry.rememberBrowsedInventory(.website(second.id))
        XCTAssertEqual(ShowWebsiteLocations(defaults: defaults).lastBrowsedInventory, .website(second.id))
        let renamed = CardShowInventoryLocation(id: second.id, name: "Weekend_Trade table")
        registry.updateNames(from: [first, renamed])
        try registry.setIncluded(false, destination: first, store: ledger)
        let reopened = ShowWebsiteLocations(defaults: defaults)
        XCTAssertEqual(reopened.lastBrowsedInventory, .website(second.id))
        reopened.rememberBrowsedInventory(nil)
        XCTAssertNil(reopened.lastBrowsedInventory)
        XCTAssertNil(ShowWebsiteLocations(defaults: defaults).lastBrowsedInventory)
    }

    func testExcludingLastBrowsedInventoryResetsChoiceAcrossRelaunchAndReinclude() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ledger = store()
        let registry = ShowWebsiteLocations(defaults: defaults)
        let inventory = CardShowInventoryLocation(id: 81, name: "Weekend")
        let scope = ShowInventoryLocation.website(inventory.id)
        registry.rememberBrowsedInventory(scope)
        XCTAssertNil(registry.lastBrowsedInventory)
        try registry.setIncluded(true, destination: inventory, store: ledger)
        registry.rememberBrowsedInventory(scope)
        XCTAssertEqual(registry.lastBrowsedInventory, scope)

        try registry.setIncluded(false, destination: inventory, store: ledger)
        XCTAssertNil(registry.lastBrowsedInventory)
        let reopened = ShowWebsiteLocations(defaults: defaults)
        XCTAssertNil(reopened.lastBrowsedInventory)
        reopened.rememberBrowsedInventory(scope)
        try reopened.setIncluded(true, destination: inventory, store: ledger)
        XCTAssertTrue(reopened.availableLocations.contains(scope))
        XCTAssertNil(reopened.lastBrowsedInventory)
        XCTAssertNil(ShowWebsiteLocations(defaults: defaults).lastBrowsedInventory)
    }

    func testLastBrowsedInventoryIgnoresAnUnavailableLegacyScope() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = ShowWebsiteLocations(defaults: defaults)

        registry.rememberBrowsedInventory(.binder)
        XCTAssertEqual(registry.lastBrowsedInventory, .binder)
        try registry.setIncluded(true, destination: .init(id: 82, name: "Trade table"), store: store())
        XCTAssertFalse(registry.availableLocations.contains(.binder))
        XCTAssertNil(registry.lastBrowsedInventory)
        XCTAssertNil(ShowWebsiteLocations(defaults: defaults).lastBrowsedInventory)
    }

    func testThreeWebsiteInventoriesKeepIdentityAcrossRenameDeselectAndRelaunch() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = ShowWebsiteLocations(defaults: defaults)
        let store = store()
        let top = CardShowInventoryLocation(id: 721, name: "Card Show - TopLoaders")
        let binder = CardShowInventoryLocation(id: 722, name: "Binder")
        let vault = CardShowInventoryLocation(id: 723, name: "Binder")
        registry.updateNames(from: [top, binder, vault])
        for destination in [top, binder, vault] { try registry.setIncluded(true, destination: destination, store: store) }
        XCTAssertEqual(Set(registry.availableLocations), Set([.website(721), .website(722), .website(723), .unassigned]))
        XCTAssertEqual(registry.verifiedDestination(for: .website(721))?.name, "Card Show - TopLoaders")
        XCTAssertTrue(registry.hasDuplicateWebsiteName(binder))
        try registry.setIncluded(false, destination: vault, store: store)
        let renamed = CardShowInventoryLocation(id: 721, name: "New Show")
        registry.updateNames(from: [renamed, binder, vault])
        let reopened = ShowWebsiteLocations(defaults: defaults)
        reopened.restoreBindings(store: store)
        XCTAssertEqual(reopened.destination(for: .website(721)), renamed)
        XCTAssertTrue(reopened.hasDuplicateWebsiteName(binder))
        XCTAssertFalse(reopened.availableLocations.contains(.website(723)))
        try reopened.setIncluded(true, destination: vault, store: store)
        XCTAssertEqual(reopened.availableLocations.count, 4)
        for destination in [renamed, binder, vault] { try reopened.setIncluded(false, destination: destination, store: store) }
        XCTAssertEqual(ShowWebsiteLocations(defaults: defaults).availableLocations, [.unassigned])
    }

    func testExistingTopLoadersStockKeepsItsInventoryWhenWebsiteCapitalizationChanges() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = ShowWebsiteLocations(defaults: defaults)
        let store = store()
        let card = CardCandidate(identity: .init(game: "Pokémon", productID: "10", skuID: "100", printing: "Normal",
                                                 language: "English", condition: "Near Mint"),
                                 name: "Existing card", set: "Show set", number: "1", marketPrice: 5,
                                 confidence: 100, printings: ["Normal"])
        try store.seedInventory([.init(sourceInventoryID: 15, card: card, quantity: 2)], sourceLocationID: 41,
                                location: .topLoaders, scope: .topLoaders)
        let lot = try XCTUnwrap(store.inventory(in: .topLoaders).first)
        registry.restoreBindings(store: store)
        XCTAssertNil(registry.verifiedDestination(for: .topLoaders))
        let renamed = CardShowInventoryLocation(id: 41, name: "Card Show - TopLoaders")
        registry.updateNames(from: [renamed])
        XCTAssertEqual(registry.availableLocations, [.topLoaders, .unassigned])
        XCTAssertEqual(registry.verifiedDestination(for: .topLoaders), renamed)
        try registry.setIncluded(false, destination: renamed, store: store)
        registry.restoreBindings(store: store)
        XCTAssertEqual(registry.availableLocations, [.unassigned])
        registry.setKeepsLocalInventories(true)
        let reopened = ShowWebsiteLocations(defaults: defaults)
        reopened.restoreBindings(store: store)
        XCTAssertEqual(reopened.availableLocations, [.binder, .unassigned])
        XCTAssertNil(reopened.destination(for: .topLoaders))
        XCTAssertFalse(reopened.includes(websiteID: renamed.id))
        registry.setKeepsLocalInventories(false)
        try registry.setIncluded(true, destination: renamed, store: store)
        XCTAssertEqual(registry.availableLocations, [.topLoaders, .unassigned])
        XCTAssertEqual(store.inventory(in: .topLoaders).first?.id, lot.id)
        XCTAssertEqual(store.inventory(in: .topLoaders).first?.quantity, 2)
    }

    func testSameSpellingNewWebsiteIDCannotReplaceMissingDestination() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = ShowWebsiteLocations(defaults: defaults)
        let store = store()
        let old = CardShowInventoryLocation(id: 10, name: "Binder")
        let replacement = CardShowInventoryLocation(id: 12, name: old.name)
        try registry.setIncluded(true, destination: old, store: store)
        registry.updateNames(from: [replacement])
        XCTAssertEqual(registry.destination(for: .website(10)), old)
        XCTAssertNil(registry.verifiedDestination(for: .website(10)))
        XCTAssertFalse(registry.includes(websiteID: replacement.id))
        try registry.setIncluded(true, destination: replacement, store: store)
        XCTAssertEqual(registry.verifiedDestination(for: .website(12)), replacement)
        registry.rememberName(.init(id: 10, name: "Wrong ID"), for: .website(12))
        XCTAssertEqual(registry.destination(for: .website(12)), replacement)
    }
}
