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
        let session = try SessionService.start(game: "Pokémon", context: a.mainContext)
        XCTAssertNotNil(SessionService.list(for: session, context: a.mainContext))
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
