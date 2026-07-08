import XCTest
@testable import QuillCore

final class DictationCancellationGateTests: XCTestCase {
    func testProcessingEscapeCancelsAfterDictationKeyReleased() {
        var gate = DictationCancellationGate()
        gate.setState(.processing)

        XCTAssertEqual(
            gate.handleEscape(.keyDown(isAutorepeat: false), isDictationKeyHeld: false),
            .swallow(dispatchCancel: true)
        )
        XCTAssertEqual(
            gate.handleEscape(.keyUp, isDictationKeyHeld: false),
            .swallow(dispatchCancel: false)
        )
    }

    func testSwallowedEscapeHoldContinuesAfterLifecycleDisarmsBeforeKeyUp() {
        var gate = DictationCancellationGate()
        gate.setState(.processing)

        XCTAssertEqual(
            gate.handleEscape(.keyDown(isAutorepeat: false), isDictationKeyHeld: false),
            .swallow(dispatchCancel: true)
        )

        gate.setState(.idle)

        XCTAssertEqual(
            gate.handleEscape(.keyDown(isAutorepeat: true), isDictationKeyHeld: false),
            .swallow(dispatchCancel: false)
        )
        XCTAssertEqual(
            gate.handleEscape(.keyUp, isDictationKeyHeld: false),
            .swallow(dispatchCancel: false)
        )
    }

    func testIdleEscapePassesThroughToForegroundApp() {
        var gate = DictationCancellationGate()

        XCTAssertEqual(
            gate.handleEscape(.keyDown(isAutorepeat: false), isDictationKeyHeld: false),
            .passThrough
        )
        XCTAssertEqual(gate.handleEscape(.keyUp, isDictationKeyHeld: false), .passThrough)
    }

    func testAutorepeatWhileArmedDoesNotDispatchCancelOrSwallowKeyUp() {
        var gate = DictationCancellationGate()
        gate.setState(.processing)

        XCTAssertEqual(
            gate.handleEscape(.keyDown(isAutorepeat: true), isDictationKeyHeld: false),
            .swallow(dispatchCancel: false)
        )
        XCTAssertEqual(gate.handleEscape(.keyUp, isDictationKeyHeld: false), .passThrough)
    }

    func testPhysicalHoldCanCancelBeforeLifecycleStateIsArmed() {
        var gate = DictationCancellationGate()

        XCTAssertEqual(
            gate.handleEscape(.keyDown(isAutorepeat: false), isDictationKeyHeld: true),
            .swallow(dispatchCancel: true)
        )
        XCTAssertEqual(gate.handleEscape(.keyUp, isDictationKeyHeld: false), .swallow(dispatchCancel: false))
    }

    func testResetDisarmsCancellationAndClearsSwallowedEscapePairing() {
        var gate = DictationCancellationGate()
        gate.setState(.processing)
        XCTAssertEqual(
            gate.handleEscape(.keyDown(isAutorepeat: false), isDictationKeyHeld: false),
            .swallow(dispatchCancel: true)
        )

        gate.reset()

        XCTAssertEqual(gate.handleEscape(.keyUp, isDictationKeyHeld: false), .passThrough)
        XCTAssertEqual(
            gate.handleEscape(.keyDown(isAutorepeat: false), isDictationKeyHeld: false),
            .passThrough
        )
    }
}
