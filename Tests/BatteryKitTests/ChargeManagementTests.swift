import XCTest
@testable import BatteryKit

final class ChargeRangeTests: XCTestCase {
    func testValidRangesExposeDisplayTitle() throws {
        let cases: [(lower: Int, upper: Int, displayTitle: String)] = [
            (10, 11, "10–11%"),
            (70, 80, "70–80%"),
            (99, 100, "99–100%"),
        ]

        for testCase in cases {
            let range = try ChargeRange(lower: testCase.lower, upper: testCase.upper)

            XCTAssertEqual(range.displayTitle, testCase.displayTitle)
        }
    }

    func testRejectsInvalidRanges() {
        let cases: [(lower: Int, upper: Int)] = [
            (80, 80),
            (90, 80),
            (9, 80),
            (70, 101),
        ]

        for testCase in cases {
            XCTAssertThrowsError(try ChargeRange(lower: testCase.lower, upper: testCase.upper)) { error in
                guard case BatteryChargeError.invalidRange = error else {
                    return XCTFail("Expected invalidRange for \(testCase.lower)-\(testCase.upper), got \(error)")
                }
            }
        }
    }
}

final class ChargeManagementSelectionTests: XCTestCase {
    func testModesResolveToExpectedTargetsAndStatusTitles() throws {
        let customRange = try ChargeRange(lower: 65, upper: 85)
        let cases: [(mode: ChargeManagementMode, customRange: ChargeRange?, target: ChargeTarget?, statusTitle: String)] = [
            (.off, nil, nil, "停用"),
            (.hold80, nil, .fixed(80), "维持 80%"),
            (.range70To80, nil, .range(try ChargeRange(lower: 70, upper: 80)), "维持 70–80%"),
            (.custom, customRange, .range(customRange), "维持 65–85%"),
        ]

        for testCase in cases {
            let selection = try ChargeManagementSelection(mode: testCase.mode, customRange: testCase.customRange)

            XCTAssertEqual(selection.target, testCase.target)
            XCTAssertEqual(selection.statusTitle, testCase.statusTitle)
        }
    }

    func testCustomModeRequiresRange() {
        XCTAssertThrowsError(try ChargeManagementSelection(mode: .custom)) { error in
            guard case BatteryChargeError.invalidRange = error else {
                return XCTFail("Expected invalidRange for missing custom range, got \(error)")
            }
        }
    }
}

final class ChargePolicyTests: XCTestCase {
    func testOffModeEnablesChargingOnlyWhenCurrentlyDisabled() throws {
        let selection = try ChargeManagementSelection(mode: .off)
        let cases: [(snapshot: BatterySnapshot, action: BatteryChargeAction)] = [
            (BatterySnapshot(percent: 20, isChargingEnabled: true), .noChange),
            (BatterySnapshot(percent: 20, isChargingEnabled: false), .setCharging(enabled: true)),
            (
                BatterySnapshot(percent: 20, isChargingEnabled: false, isAdapterEnabled: false),
                .setChargingAndAdapter(chargingEnabled: true, adapterEnabled: true)
            ),
        ]

        for testCase in cases {
            XCTAssertEqual(ChargePolicy.action(for: selection, snapshot: testCase.snapshot), testCase.action)
        }
    }

    func testHold80DisablesAtOrAboveLimitAndEnablesBelowLimitWhenDisabled() throws {
        let selection = try ChargeManagementSelection(mode: .hold80)
        let cases: [(snapshot: BatterySnapshot, action: BatteryChargeAction)] = [
            (BatterySnapshot(percent: 79, isChargingEnabled: false), .setCharging(enabled: true)),
            (BatterySnapshot(percent: 79, isChargingEnabled: true), .noChange),
            (BatterySnapshot(percent: 80, isChargingEnabled: true), .setCharging(enabled: false)),
            (BatterySnapshot(percent: 81, isChargingEnabled: true), .setCharging(enabled: false)),
            (BatterySnapshot(percent: 80, isChargingEnabled: false), .noChange),
            (
                BatterySnapshot(percent: 100, isChargingEnabled: true, isAdapterEnabled: true),
                .setChargingAndAdapter(chargingEnabled: false, adapterEnabled: false)
            ),
            (
                BatterySnapshot(percent: 100, isChargingEnabled: false, isAdapterEnabled: false),
                .noChange
            ),
            (
                BatterySnapshot(percent: 80, isChargingEnabled: true, isAdapterEnabled: true),
                .setChargingAndAdapter(chargingEnabled: false, adapterEnabled: true)
            ),
            (
                BatterySnapshot(percent: 80, isChargingEnabled: false, isAdapterEnabled: false),
                .setChargingAndAdapter(chargingEnabled: false, adapterEnabled: true)
            ),
            (
                BatterySnapshot(percent: 80, isChargingEnabled: false, isAdapterEnabled: true),
                .noChange
            ),
            (
                BatterySnapshot(percent: 79, isChargingEnabled: false, isAdapterEnabled: false),
                .setChargingAndAdapter(chargingEnabled: true, adapterEnabled: true)
            ),
        ]

        for testCase in cases {
            XCTAssertEqual(ChargePolicy.action(for: selection, snapshot: testCase.snapshot), testCase.action)
        }
    }

    func testRange70To80DisablesAboveBandEnablesBelowBandAndNoOpsInsideBand() throws {
        let selection = try ChargeManagementSelection(mode: .range70To80)
        let cases: [(snapshot: BatterySnapshot, action: BatteryChargeAction)] = [
            (BatterySnapshot(percent: 69, isChargingEnabled: false), .setCharging(enabled: true)),
            (BatterySnapshot(percent: 69, isChargingEnabled: true), .noChange),
            (BatterySnapshot(percent: 70, isChargingEnabled: false), .noChange),
            (BatterySnapshot(percent: 75, isChargingEnabled: true), .noChange),
            (BatterySnapshot(percent: 79, isChargingEnabled: false), .noChange),
            (BatterySnapshot(percent: 80, isChargingEnabled: true), .setCharging(enabled: false)),
            (BatterySnapshot(percent: 81, isChargingEnabled: true), .setCharging(enabled: false)),
            (BatterySnapshot(percent: 80, isChargingEnabled: false), .noChange),
            (
                BatterySnapshot(percent: 100, isChargingEnabled: false, isAdapterEnabled: true),
                .setChargingAndAdapter(chargingEnabled: false, adapterEnabled: false)
            ),
            (
                BatterySnapshot(percent: 100, isChargingEnabled: false, canControlAdapter: true),
                .setChargingAndAdapter(chargingEnabled: false, adapterEnabled: false)
            ),
            (
                BatterySnapshot(percent: 100, isChargingEnabled: false, isAdapterEnabled: false),
                .noChange
            ),
            (
                BatterySnapshot(percent: 80, isChargingEnabled: true, isAdapterEnabled: true),
                .setChargingAndAdapter(chargingEnabled: false, adapterEnabled: true)
            ),
            (
                BatterySnapshot(percent: 80, isChargingEnabled: false, isAdapterEnabled: false),
                .setChargingAndAdapter(chargingEnabled: false, adapterEnabled: true)
            ),
            (
                BatterySnapshot(percent: 80, isChargingEnabled: false, isAdapterEnabled: true),
                .noChange
            ),
            (
                BatterySnapshot(percent: 79, isChargingEnabled: false, isAdapterEnabled: false),
                .setAdapter(enabled: true)
            ),
            (
                BatterySnapshot(percent: 79, isChargingEnabled: false, canControlAdapter: true),
                .setAdapter(enabled: true)
            ),
            (
                BatterySnapshot(percent: 69, isChargingEnabled: false, isAdapterEnabled: false),
                .setChargingAndAdapter(chargingEnabled: true, adapterEnabled: true)
            ),
        ]

        for testCase in cases {
            XCTAssertEqual(ChargePolicy.action(for: selection, snapshot: testCase.snapshot), testCase.action)
        }
    }

    func testCustomRangeUsesCustomBounds() throws {
        let customRange = try ChargeRange(lower: 65, upper: 85)
        let selection = try ChargeManagementSelection(mode: .custom, customRange: customRange)
        let cases: [(snapshot: BatterySnapshot, action: BatteryChargeAction)] = [
            (BatterySnapshot(percent: 64, isChargingEnabled: false), .setCharging(enabled: true)),
            (BatterySnapshot(percent: 65, isChargingEnabled: false), .noChange),
            (BatterySnapshot(percent: 84, isChargingEnabled: true), .noChange),
            (BatterySnapshot(percent: 85, isChargingEnabled: true), .setCharging(enabled: false)),
            (BatterySnapshot(percent: 86, isChargingEnabled: true), .setCharging(enabled: false)),
            (
                BatterySnapshot(percent: 86, isChargingEnabled: true, isAdapterEnabled: true),
                .setChargingAndAdapter(chargingEnabled: false, adapterEnabled: false)
            ),
            (
                BatterySnapshot(percent: 85, isChargingEnabled: true, isAdapterEnabled: true),
                .setChargingAndAdapter(chargingEnabled: false, adapterEnabled: true)
            ),
            (
                BatterySnapshot(percent: 85, isChargingEnabled: false, isAdapterEnabled: false),
                .setChargingAndAdapter(chargingEnabled: false, adapterEnabled: true)
            ),
        ]

        for testCase in cases {
            XCTAssertEqual(ChargePolicy.action(for: selection, snapshot: testCase.snapshot), testCase.action)
        }
    }

}
