import XCTest
@testable import ApphudSDK

/// While an ended subscription period is unfinished, StoreKit 2 answers a purchase with it and shows
/// no payment sheet. Only a transaction the device had before the purchase counts as old.
final class ApphudOldTransactionTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func isOld(_ id: UInt64, known: Set<UInt64> = [1, 2], expiresIn: TimeInterval? = -60, revoked: Bool = false) -> Bool {
        ApphudOldTransaction.isOld(id: id, knownBefore: known, expirationDate: expiresIn.map(now.addingTimeInterval),
                                   revocationDate: revoked ? now : nil, now: now)
    }

    func testAnEndedPeriodKnownBeforeThePurchaseIsOld() {
        XCTAssertTrue(isOld(1))
    }

    func testANewTransactionIsAPurchase() {
        XCTAssertFalse(isOld(3, expiresIn: 3600))
    }

    func testANewTransactionIsAPurchaseEvenWhenTheClockIsAhead() {
        XCTAssertFalse(isOld(3, expiresIn: -86_400))
    }

    func testAKnownPeriodThatHasNotEndedIsNotOld() {
        XCTAssertFalse(isOld(1, expiresIn: 3600))
    }

    func testARefundedPeriodIsOld() {
        XCTAssertTrue(isOld(1, expiresIn: 3600, revoked: true))
    }

    func testAKnownTransactionWithoutExpirationIsNotOld() {
        XCTAssertFalse(isOld(1, expiresIn: nil))
    }
}
