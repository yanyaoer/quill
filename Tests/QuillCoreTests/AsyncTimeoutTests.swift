import XCTest
@testable import QuillCore

final class AsyncTimeoutTests: XCTestCase {
    func testSuccessfulOperationReturnsValueBeforeDeadline() async throws {
        let value = try await withTimeout(seconds: 1, "should not time out") {
            "completed"
        }

        XCTAssertEqual(value, "completed")
    }

    func testOperationErrorIsPropagatedBeforeDeadline() async {
        do {
            _ = try await withTimeout(seconds: 1, "should not time out") {
                throw OperationFailure.expected
            } as String

            XCTFail("Expected operation error to be rethrown")
        } catch let error as OperationFailure {
            XCTAssertEqual(error, .expected)
        } catch {
            XCTFail("Expected OperationFailure.expected, got \(error)")
        }
    }

    func testTimeoutWinsWhenOperationIgnoresCancellation() async {
        let clock = ContinuousClock()
        let start = clock.now

        do {
            _ = try await withTimeout(seconds: 0.02, "finish timed out") { () async throws -> String in
                await Self.neverCompletes()
            }

            XCTFail("Expected timeout error")
        } catch let error as AsyncTimeoutError {
            XCTAssertEqual(error, AsyncTimeoutError("finish timed out"))
            XCTAssertLessThan(start.duration(to: clock.now), .seconds(1))
        } catch {
            XCTFail("Expected AsyncTimeoutError, got \(error)")
        }
    }

    private static func neverCompletes<T>() async -> T {
        await withUnsafeContinuation { (_: UnsafeContinuation<T, Never>) in
            // Intentionally left suspended to model APIs that ignore task cancellation.
        }
    }

    private enum OperationFailure: Error, Equatable {
        case expected
    }
}
