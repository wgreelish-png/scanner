import XCTest
@testable import CardShowScanner

final class BetaSetupTests: XCTestCase {
    func testStandaloneSkipsAccountAndServicesInBothDirections() {
        var flow = BetaSetupFlow()
        XCTAssertEqual(flow.step, .welcome)
        XCTAssertNil(flow.path)
        flow.advance()
        XCTAssertEqual(flow.step, .welcome)
        flow.choose(.standalone)
        XCTAssertEqual(flow.steps, [.scanner, .review])
        XCTAssertEqual(flow.step, .scanner)
        flow.advance()
        XCTAssertEqual(flow.step, .review)
        XCTAssertFalse(flow.canAdvance)
        flow.advance()
        XCTAssertEqual(flow.step, .review)
        flow.back()
        XCTAssertEqual(flow.step, .scanner)
        flow.back()
        XCTAssertNil(flow.path)
        XCTAssertEqual(flow.step, .welcome)
    }

    func testConnectAndSwitchPathsNeverRequireCredentialsOrSkipTheScanner() {
        var flow = BetaSetupFlow()
        flow.choose(.tcgTracking)
        let expected: [BetaSetupStep] = [.account, .locations, .scanner, .services, .review]
        for (index, step) in expected.enumerated() {
            XCTAssertEqual(flow.position, index)
            XCTAssertEqual(flow.step, step)
            flow.advance()
        }
        for step in expected.reversed() {
            XCTAssertEqual(flow.step, step)
            flow.back()
        }
        XCTAssertEqual(flow.step, .welcome)
        flow.choose(.standalone)
        XCTAssertEqual(flow.step, .scanner)
        XCTAssertEqual(flow.position, 0)
        flow.back()
        flow.choose(.tcgTracking)
        XCTAssertEqual(flow.step, .account)
    }

    @MainActor func testSetupIsPerProfileAndConnectingLaterDoesNotRemoveLocalDestinations() throws {
        let one = InventoryProfile(id: UUID(), name: "Seller one")
        let two = InventoryProfile(id: UUID(), name: "Seller two")
        defer {
            for profile in [one, two] {
                UserDefaults.standard.removePersistentDomain(forName: "CardShowScanner.profile." + profile.id.uuidString)
            }
        }
        let first = ProfileResources(profile: one)
        let second = ProfileResources(profile: two)
        first.locations.completeSetup(.standalone)
        let reopened = ProfileResources(profile: one)
        XCTAssertTrue(reopened.locations.usesStandaloneInventory)
        XCTAssertTrue(reopened.locations.keepsLocalInventories)
        XCTAssertEqual(reopened.locations.availableLocations, [.topLoaders, .binder, .unassigned])
        XCTAssertNil(second.locations.setupPath)
        XCTAssertFalse(second.locations.keepsLocalInventories)
        reopened.locations.completeSetup(.tcgTracking)
        XCTAssertFalse(reopened.locations.usesStandaloneInventory)
        XCTAssertFalse(reopened.locations.hasConfiguredWebsiteLocations)
        XCTAssertTrue(reopened.locations.keepsLocalInventories)
        let afterConnection = ProfileResources(profile: one)
        XCTAssertEqual(afterConnection.locations.setupPath, .tcgTracking)
        XCTAssertEqual(afterConnection.locations.availableLocations, [.topLoaders, .binder, .unassigned])
    }

    func testCredentialsDoNotGrantVerifiedAccessOnRead() {
        XCTAssertEqual(BetaSetupCredentialStatus.read { false }, .notConfigured)
        XCTAssertEqual(BetaSetupCredentialStatus.read { true }, .saved)
        XCTAssertEqual(BetaSetupCredentialStatus.read { throw CocoaError(.fileReadNoPermission) }, .unavailable)
    }

    func testNSPVerificationRequiresBothReadableKeyAndObservedServiceUsage() {
        XCTAssertEqual(BetaSetupCredentialStatus.nsp(configured: true, hasUsage: false, keyUnavailable: false), .saved)
        XCTAssertEqual(BetaSetupCredentialStatus.nsp(configured: true, hasUsage: true, keyUnavailable: false), .previouslyVerified)
        XCTAssertEqual(BetaSetupCredentialStatus.nsp(configured: false, hasUsage: true, keyUnavailable: false), .notConfigured)
        XCTAssertEqual(BetaSetupCredentialStatus.nsp(configured: false, hasUsage: false, keyUnavailable: true), .unavailable)
    }
}
