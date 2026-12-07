import XCTest
@testable import CardShowScanner

@MainActor final class ShowWebsiteLocationsTests: XCTestCase {
    private func store() -> ShowBudgetStore {
        ShowBudgetStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                        read: { _ in nil }, write: { _, _ in })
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
        XCTAssertEqual(Set(registry.availableLocations), Set([.website(721), .website(722), .website(723)]))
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
        XCTAssertEqual(reopened.availableLocations.count, 3)
        for destination in [renamed, binder, vault] { try reopened.setIncluded(false, destination: destination, store: store) }
        XCTAssertEqual(ShowWebsiteLocations(defaults: defaults).availableLocations, [])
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
        XCTAssertEqual(registry.availableLocations, [.topLoaders])
        XCTAssertEqual(registry.verifiedDestination(for: .topLoaders), renamed)
        try registry.setIncluded(false, destination: renamed, store: store)
        registry.restoreBindings(store: store)
        XCTAssertTrue(registry.availableLocations.isEmpty)
        try registry.setIncluded(true, destination: renamed, store: store)
        XCTAssertEqual(registry.availableLocations, [.topLoaders])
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
