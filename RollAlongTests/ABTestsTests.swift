import XCTest
@testable import RollAlong

final class ABTestsTests: XCTestCase {
    private let pit = ABTestKey.pitFallSeconds

    private func test(_ variants: [ABVariant], status: String = "running", version: Int = 1,
                      min: String? = nil) -> ABTestDefinition {
        ABTestDefinition(key: pit.rawValue, status: status, version: version, variants: variants, minAppVersion: min)
    }

    private let fiftyFifty = [ABVariant(name: "control", weight: 50, value: 0.5),
                              ABVariant(name: "slow", weight: 50, value: 1.0)]

    func testTheBucketIsStableAndInRange() {
        let id = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
        let b = ABTests.bucket(installID: id, key: "pit_fall_seconds", version: 1)
        XCTAssertEqual(b, ABTests.bucket(installID: id, key: "pit_fall_seconds", version: 1))
        XCTAssertTrue((0..<ABTests.buckets).contains(b))
        // Same answer however the ID is written.
        let lower = UUID(uuidString: id.uuidString.lowercased())!
        XCTAssertEqual(b, ABTests.bucket(installID: lower, key: "pit_fall_seconds", version: 1))
    }

    func testAFiftyFiftySplitIsRoughlyEven() {
        var slow = 0
        for _ in 0..<10_000 {
            let a = ABTests.assignment(for: pit, tests: [test(fiftyFifty)], installID: UUID(), appVersion: "1.1.0")
            if a?.variant == "slow" { slow += 1 }
        }
        XCTAssertTrue((4_700...5_300).contains(slow), "\(slow) of 10,000 in the slow variant")
    }

    /// A variant listed FIRST keeps everyone it had when its weight grows.
    func testRampingUpKeepsEveryoneAlreadyInTheVariant() {
        let tenFirst = [ABVariant(name: "slow", weight: 10, value: 1.0), ABVariant(name: "control", weight: 90, value: 0.5)]
        let fiftyFirst = [ABVariant(name: "slow", weight: 50, value: 1.0), ABVariant(name: "control", weight: 50, value: 0.5)]
        var inSlowBefore = 0
        for _ in 0..<2_000 {
            let id = UUID()
            let before = ABTests.assignment(for: pit, tests: [test(tenFirst)], installID: id, appVersion: "1.1.0")
            let after = ABTests.assignment(for: pit, tests: [test(fiftyFirst)], installID: id, appVersion: "1.1.0")
            if before?.variant == "slow" { inSlowBefore += 1; XCTAssertEqual(after?.variant, "slow") }
        }
        XCTAssertGreaterThan(inSlowBefore, 100)
    }

    func testANewVersionReshuffles() {
        var moved = 0
        for _ in 0..<1_000 {
            let id = UUID()
            let v1 = ABTests.assignment(for: pit, tests: [test(fiftyFifty, version: 1)], installID: id, appVersion: "1.1.0")
            let v2 = ABTests.assignment(for: pit, tests: [test(fiftyFifty, version: 2)], installID: id, appVersion: "1.1.0")
            if v1?.variant != v2?.variant { moved += 1 }
        }
        XCTAssertTrue((350...650).contains(moved), "\(moved) of 1,000 changed variant")
    }

    func testStoppedTooNewOrUnsafeMeansTheNormalGame() {
        let id = UUID()
        XCTAssertNil(ABTests.assignment(for: pit, tests: [test(fiftyFifty, status: "stopped")], installID: id, appVersion: "1.1.0"))
        XCTAssertNil(ABTests.assignment(for: pit, tests: [test(fiftyFifty, min: "1.2.0")], installID: id, appVersion: "1.1.0"))
        XCTAssertNotNil(ABTests.assignment(for: pit, tests: [test(fiftyFifty, min: "1.1")], installID: id, appVersion: "1.1.0"))
        let unsafe = [ABVariant(name: "slow", weight: 1, value: 30)]
        XCTAssertNil(ABTests.assignment(for: pit, tests: [test(unsafe)], installID: id, appVersion: "1.1.0"))
        XCTAssertNil(ABTests.assignment(for: pit, tests: [], installID: id, appVersion: "1.1.0"))
        let noWeight = [ABVariant(name: "slow", weight: 0, value: 1.0)]
        XCTAssertNil(ABTests.assignment(for: pit, tests: [test(noWeight)], installID: id, appVersion: "1.1.0"))
    }

    func testAForcedVariantWins() {
        let id = UUID()
        let a = ABTests.assignment(for: pit, tests: [test(fiftyFifty)], installID: id, appVersion: "1.1.0", forced: "slow")
        XCTAssertEqual(a?.variant, "slow")
        XCTAssertEqual(a?.value, 1.0)
    }

    func testTableRowsDecodeAndBadRowsAreSkipped() {
        let json = """
        [{"key":"pit_fall_seconds","status":"running","version":1,"min_app_version":"1.1.0",
          "variants":[{"name":"control","weight":50,"value":0.5},{"name":"slow","weight":50,"value":1.0}],
          "note":"first test","updated_at":"2026-12-03T10:00:00Z"},
         {"key":"broken","status":"running"}]
        """
        let rows = ABTests.decode(Data(json.utf8))
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.variants.count, 2)
        XCTAssertEqual(rows.first?.minAppVersion, "1.1.0")
        XCTAssertEqual(ABTests.decode(Data("not json".utf8)), [])
    }

    func testVersionCompare() {
        XCTAssertTrue(ABTests.isVersion("1.10.0", atLeast: "1.9"))
        XCTAssertTrue(ABTests.isVersion("1.1", atLeast: "1.1.0"))
        XCTAssertFalse(ABTests.isVersion("1.0.1", atLeast: "1.1.0"))
    }
}
