import XCTest
import SwiftData
import WebKit
@testable import CardShowScanner

@MainActor final class InventoryProfilesTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func freshProfile(_ name: String) -> InventoryProfile {
        let profile = InventoryProfile(id: UUID(), name: name)
        let suite = "CardShowScanner.profile." + profile.id.uuidString
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return profile
    }

    private var standaloneCard: CardCandidate {
        CardCandidate(identity: .init(game: "Pokémon", productID: "p:10", skuID: "100", printing: "Normal",
                                     language: "English", condition: "Near Mint"),
                      name: "Offline card", set: "Show set", number: "1", marketPrice: nil,
                      confidence: 100, printings: ["Normal"])
    }

    func testOriginalPathsAndCredentialsStayInPlaceAndNamesCannotChangeIdentity() throws {
        let support = try directory()
        let file = support.appendingPathComponent("profiles.json")
        var index = try ProfileDirectory.read(file)
        let existing = try index.profile(id: index.selected)
        XCTAssertEqual(existing.root(in: support), support)
        XCTAssertEqual(existing.serviceSuffix, "")
        try index.renameCurrent("Personal")
        try index.create(name: "  Shop  ")
        let shop = try index.profile(id: index.selected)
        XCTAssertEqual(shop.name, "Shop")
        XCTAssertNotEqual(shop.root(in: support), support)
        XCTAssertNotEqual(shop.serviceSuffix, existing.serviceSuffix)
        XCTAssertThrowsError(try index.create(name: "shop"))
        XCTAssertThrowsError(try index.create(name: "  "))
        XCTAssertThrowsError(try index.renameCurrent("personal"))
        try index.renameCurrent("New name")
        try index.save(file)
        let reopened = try ProfileDirectory.read(file)
        XCTAssertEqual(reopened.selected, shop.id)
        XCTAssertEqual(try reopened.profile(id: reopened.selected).root(in: support), shop.root(in: support))
        XCTAssertEqual(try reopened.profile(id: existing.id).root(in: support), support)
    }

    func testUnknownOrDamagedActiveProfileNeverFallsBackToAnotherStore() throws {
        let file = try directory().appendingPathComponent("profiles.json")
        var index = ProfileDirectory()
        index.selected = UUID()
        try index.save(file)
        XCTAssertThrowsError(try ProfileDirectory.read(file))
        let broken = Data("damaged".utf8)
        try broken.write(to: file)
        XCTAssertThrowsError(try ProfileDirectory.read(file))
        XCTAssertEqual(try Data(contentsOf: file), broken)
    }

    func testSameLocationAndTwoAccountsDoNotShareListsOrLocationChoices() throws {
        let root = try directory()
        let alice = freshProfile("Alice"), bob = freshProfile("Bob")
        let first = alice.root(in: root), second = bob.root(in: root)
        let a = try AppPersistence.open(url: first.appendingPathComponent("default.store"))
        let b = try AppPersistence.open(url: second.appendingPathComponent("default.store"))
        let session = try SessionService.start(game: "Pokémon", context: a.mainContext, defaults: alice.defaults)
        XCTAssertNotNil(try SessionService.list(for: session, context: a.mainContext))
        XCTAssertEqual(try b.mainContext.fetchCount(FetchDescriptor<CardList>()), 0)
        let locationsA = ShowWebsiteLocations(defaults: alice.defaults)
        let locationsB = ShowWebsiteLocations(defaults: bob.defaults)
        let storeA = ShowBudgetStore(url: first.appendingPathComponent("show-budgets.json"))
        let storeB = ShowBudgetStore(url: second.appendingPathComponent("show-budgets.json"))
        try locationsA.setIncluded(true, destination: .init(id: 32, name: "Box A"), store: storeA)
        XCTAssertFalse(locationsB.includes(websiteID: 32))
        try locationsB.setIncluded(true, destination: .init(id: 32, name: "Box B"), store: storeB)
        XCTAssertEqual(ShowWebsiteLocations(defaults: alice.defaults).knownDestinations.first?.name, "Box A")
        XCTAssertEqual(ShowWebsiteLocations(defaults: bob.defaults).knownDestinations.first?.name, "Box B")
        alice.defaults.set(true, forKey: InventoryProfiles.setupKey)
        XCTAssertFalse(bob.defaults.bool(forKey: InventoryProfiles.setupKey))
    }

    func testStandaloneListAddsToChosenLocalInventoryOnceAndSurvivesRelaunch() throws {
        let support = try directory()
        let profile = freshProfile("First seller")
        let root = profile.root(in: support)
        let container = try AppPersistence.open(url: root.appendingPathComponent("default.store"))
        let context = container.mainContext
        let file = root.appendingPathComponent("show-budgets.json")
        let store = ShowBudgetStore(url: file)
        let locations = ShowWebsiteLocations(defaults: profile.defaults)
        locations.restoreBindings(store: store)
        XCTAssertFalse(locations.hasConfiguredWebsiteLocations)
        XCTAssertEqual(locations.availableLocations, [.topLoaders, .binder])

        let session = try SessionService.start(game: "Pokémon", context: context, defaults: profile.defaults)
        let list = try XCTUnwrap(SessionService.list(for: session, context: context))
        try SessionService.add(standaloneCard, session: session, list: list, context: context, inventoryLocation: .binder)
        try SessionService.finish(session, context: context)
        XCTAssertTrue(store.inventory.isEmpty)
        let result = try ShowOwnedInventoryListService.add(list, context: context, store: store, location: .topLoaders)
        XCTAssertEqual(result.addedQuantitiesByLocation, [.binder: 1])

        let reopened = ShowBudgetStore(url: file)
        let retry = try ShowOwnedInventoryListService.add(list, context: context, store: reopened)
        XCTAssertEqual(retry.alreadyAddedQuantity, 1)
        XCTAssertTrue(reopened.inventory(in: .topLoaders).isEmpty)
        XCTAssertEqual(reopened.inventory(in: .binder).map(\.quantity), [1])
        let show = try reopened.create(name: "Show day", startingCents: 5_000)
        let lot = try XCTUnwrap(reopened.inventory(in: .binder).first)
        let receipt = try reopened.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: lot.id, quantity: 1)],
            saleReceivedCents: 300, location: .binder), showID: show)
        let afterSale = ShowBudgetStore(url: file)
        XCTAssertTrue(afterSale.availableInventory(forSource: nil, location: .binder).isEmpty)
        try afterSale.undoTransaction(receipt.id)
        XCTAssertEqual(afterSale.inventory(in: .binder).map(\.quantity), [1])
        let other = freshProfile("Second seller")
        let separate = ShowBudgetStore(url: other.root(in: support).appendingPathComponent("show-budgets.json"))
        XCTAssertTrue(separate.isLoaded)
        XCTAssertTrue(separate.inventory.isEmpty)
        XCTAssertTrue(separate.transactions.isEmpty)
    }

    func testKeepingStandaloneDestinationsIsProfileSpecificEvenBeforeFirstScan() throws {
        let profile = freshProfile("First seller")
        let other = freshProfile("Second seller")
        let store = ShowBudgetStore(url: try directory().appendingPathComponent("show-budgets.json"))
        let locations = ShowWebsiteLocations(defaults: profile.defaults)
        XCTAssertFalse(locations.keepsLocalInventories)
        locations.setKeepsLocalInventories(true)
        locations.rememberBrowsedInventory(.binder)
        let website = CardShowInventoryLocation(id: 32, name: "Binder")
        try locations.setIncluded(true, destination: website, store: store)

        let restored = ShowWebsiteLocations(defaults: profile.defaults)
        restored.restoreBindings(store: store)
        XCTAssertTrue(restored.keepsLocalInventories)
        XCTAssertEqual(Set(restored.availableLocations), Set([.topLoaders, .binder, .website(32)]))
        XCTAssertEqual(restored.lastBrowsedInventory, .binder)
        XCTAssertTrue(restored.matchesLocalName(website.name))
        XCTAssertTrue(restored.matchesLocalName("BINDER"))
        XCTAssertEqual(restored.displayName(for: website), "Binder (#32)")
        XCTAssertEqual(restored.verifiedDestination(for: .website(32))?.name, "Binder")
        XCTAssertFalse(restored.hasDuplicateWebsiteName(website), "Local stock must not block a website CSV export")
        XCTAssertNil(restored.destination(for: .binder))
        XCTAssertTrue(store.inventory.isEmpty)

        let independent = ShowWebsiteLocations(defaults: other.defaults)
        XCTAssertFalse(independent.keepsLocalInventories)
        XCTAssertFalse(independent.hasConfiguredWebsiteLocations)
        XCTAssertNil(independent.lastBrowsedInventory)
    }

    func testAddingWebsiteLocationPreservesLocalStockAndUnfinishedScan() throws {
        let profile = freshProfile("Local seller")
        let file = profile.root(in: try directory()).appendingPathComponent("show-budgets.json")
        let store = ShowBudgetStore(url: file)
        let locations = ShowWebsiteLocations(defaults: profile.defaults)
        let top = ShowInventoryAddDestination(.topLoaders, websiteLocations: locations)
        try ShowManualInventoryAddition().post(standaloneCard, quantity: 2, store: store,
                                               destination: top, websiteLocations: locations)
        let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: store, mode: .add, location: .binder)
        try SessionService.commitDraft(draft.batch, card: standaloneCard, context: draft.container.mainContext)
        try draft.pause()
        locations.rememberBrowsedInventory(.binder)

        let website = CardShowInventoryLocation(id: 32, name: "Binder")
        try locations.setIncluded(true, destination: website, store: store)
        let reopened = ShowBudgetStore(url: file)
        let restored = ShowWebsiteLocations(defaults: profile.defaults)
        restored.restoreBindings(store: reopened)
        XCTAssertEqual(Set(restored.availableLocations), Set([.topLoaders, .binder, .website(32)]))
        XCTAssertEqual(restored.lastBrowsedInventory, .binder)
        XCTAssertNil(restored.destination(for: .binder))
        XCTAssertEqual(restored.destination(for: .website(32)), website)
        let resumed = try XCTUnwrap(ShowInventoryScanDraft.restore(store: reopened, location: .binder))
        try resumed.finish(in: reopened)
        XCTAssertEqual(reopened.inventory(in: .topLoaders).map(\.quantity), [2])
        XCTAssertEqual(reopened.inventory(in: .binder).map(\.quantity), [1])
        XCTAssertTrue(reopened.inventory(in: .website(32)).isEmpty)
        XCTAssertFalse(ShowInventoryScanDraft.hasSavedDraft(store: reopened, location: .binder))
    }

    func testPublicPricingSessionIsScopedToInventoryProfile() async {
        let first = ProfileResources(profile: .original)
        let second = ProfileResources(profile: InventoryProfile(id: UUID(), name: "Shop"))
        first.website = .nonPersistent()
        second.website = .nonPersistent()

        let browser = first.publicMarket
        XCTAssertTrue(browser === first.publicMarket)
        XCTAssertTrue(browser.websiteDataStore === first.website)
        XCTAssertTrue(second.publicMarket.websiteDataStore === second.website)
        XCTAssertFalse(browser.websiteDataStore === second.publicMarket.websiteDataStore)
    }

    func testConfirmedNativeLoginIsLocalToOneProfileAndRejectsDifferentAccount() {
        let profile = freshProfile("Account")
        let access = WebsiteProfileAccess(profile: profile)
        XCTAssertTrue(access.confirm(owner: nil, login: "  ExampleUser "))
        XCTAssertTrue(WebsiteProfileAccess(profile: profile).acceptsLogin("exampleuser"))
        XCTAssertFalse(access.confirm(owner: nil, login: "SomeoneElse"))
        XCTAssertTrue(access.paused)
        XCTAssertTrue(WebsiteProfileAccess(profile: freshProfile("Other")).acceptsLogin("SomeoneElse"))
    }

    func testWebsiteReviewSurvivesRelaunchAndRejectsAChangedKnownAccount() {
        let profile = freshProfile("First")
        let access = WebsiteProfileAccess(profile: profile)
        let old = access.revision
        access.pause()
        XCTAssertNotEqual(access.revision, old)
        let reopened = WebsiteProfileAccess(profile: profile)
        XCTAssertTrue(reopened.paused)
        XCTAssertTrue(reopened.confirm(owner: 10))
        XCTAssertFalse(reopened.paused)
        XCTAssertFalse(reopened.confirm(owner: 20))
        XCTAssertTrue(reopened.paused)
        XCTAssertFalse(reopened.confirm(owner: nil))
        XCTAssertTrue(reopened.confirm(owner: 10))
        let other = WebsiteProfileAccess(profile: freshProfile("Other"))
        XCTAssertTrue(other.confirm(owner: nil))
        XCTAssertTrue(other.confirm(owner: 20))
    }
}
