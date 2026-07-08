import Foundation

public enum DictationLifecycleState: Sendable {
    case idle
    case recording
    case processing
}

public enum EscapeKeyEvent: Equatable, Sendable {
    case keyDown(isAutorepeat: Bool)
    case keyUp
}

public enum EscapeKeyDecision: Equatable, Sendable {
    /// Let the foreground app receive the ESC event.
    case passThrough
    /// Swallow this ESC event. `dispatchCancel` is true only for the first physical keyDown
    /// that should cancel the current dictation lifecycle.
    case swallow(dispatchCancel: Bool)
}

public struct DictationCancellationGate: Sendable {
    private var state: DictationLifecycleState = .idle
    private var escDownSwallowed = false

    public init() {}

    public mutating func setState(_ state: DictationLifecycleState) {
        self.state = state
    }

    public mutating func reset() {
        state = .idle
        escDownSwallowed = false
    }

    public mutating func handleEscape(_ event: EscapeKeyEvent, isDictationKeyHeld: Bool) -> EscapeKeyDecision {
        switch event {
        case .keyDown(let isAutorepeat):
            guard isDictationKeyHeld || state.allowsEscapeCancellation || escDownSwallowed else {
                return .passThrough
            }
            if escDownSwallowed || isAutorepeat {
                return .swallow(dispatchCancel: false)
            }
            escDownSwallowed = true
            return .swallow(dispatchCancel: true)

        case .keyUp:
            guard escDownSwallowed else { return .passThrough }
            escDownSwallowed = false
            return .swallow(dispatchCancel: false)
        }
    }
}

private extension DictationLifecycleState {
    var allowsEscapeCancellation: Bool {
        switch self {
        case .idle:
            return false
        case .recording, .processing:
            return true
        }
    }
}
