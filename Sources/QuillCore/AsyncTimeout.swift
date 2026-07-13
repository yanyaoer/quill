import Foundation

public struct AsyncTimeoutError: Error, Equatable, CustomStringConvertible, Sendable {
    public let description: String

    public init(_ description: String) {
        self.description = description
    }
}

/// Runs `operation` with a wall-clock deadline that is allowed to return even when
/// the operation ignores cooperative cancellation. This is intentionally backed by
/// unstructured tasks: a structured task group would wait for a stuck child before
/// leaving scope, which defeats the deadline for APIs such as SpeechAnalyzer
/// finalization.
public func withTimeout<T: Sendable>(
    seconds: TimeInterval,
    _ message: String,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let nanoseconds = UInt64(max(0, seconds) * 1_000_000_000)

    return try await withCheckedThrowingContinuation { continuation in
        let state = TimeoutContinuation(continuation)
        let operationTask = Task {
            do {
                state.resume(.success(try await operation()))
            } catch {
                state.resume(.failure(error))
            }
        }

        Task {
            try? await Task.sleep(nanoseconds: nanoseconds)
            if state.resume(.failure(AsyncTimeoutError(message))) {
                operationTask.cancel()
            }
        }
    }
}

private final class TimeoutContinuation<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    @discardableResult
    func resume(_ result: Result<T, Error>) -> Bool {
        lock.lock()
        guard let continuation else {
            lock.unlock()
            return false
        }
        self.continuation = nil
        lock.unlock()

        continuation.resume(with: result)
        return true
    }
}
