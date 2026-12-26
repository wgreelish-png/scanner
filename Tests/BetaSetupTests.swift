import XCTest
@testable import CardShowScanner

final class BetaSetupTests: XCTestCase {
    func testSetupAdvancesToReviewWithoutAnAccountOrOptionalServices() {
        var steps = [BetaSetupStep]()
        var step: BetaSetupStep? = .account
        while let current = step {
            steps.append(current)
            step = current.next
        }
        XCTAssertEqual(steps, [.account, .locations, .scanner, .services, .review])
        XCTAssertNil(BetaSetupStep.account.previous)
        XCTAssertNil(BetaSetupStep.review.next)
        for step in steps.dropFirst() { XCTAssertEqual(step.previous?.next, step) }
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
