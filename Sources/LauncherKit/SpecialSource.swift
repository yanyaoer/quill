import Foundation

/// 静态特殊项：目前只有 Chrome (debug)（远程调试端口 9222 启动）。
struct SpecialSource: CandidateSource {
    let id = "special"

    static let chromeDebugValue = "Chrome (debug)"

    func fetch() async -> [Candidate] {
        [
            Candidate(
                kind: .special,
                title: Self.chromeDebugValue,
                subtitle: "Special",
                value: Self.chromeDebugValue,
                source: id,
                sourceID: "chrome-debug"
            )
        ]
    }
}
