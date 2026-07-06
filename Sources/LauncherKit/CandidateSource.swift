import Foundation

/// 候选源：一次 fetch 返回全量候选（刷新由 LauncherService 编排、Index 持久化）。
/// 实现内部可以调外部命令（阻塞逻辑请包进 runBlocking 移出调用方线程）。
public protocol CandidateSource: Sendable {
    var id: String { get }
    func fetch() async -> [Candidate]
}

/// 把阻塞工作（Process.waitUntilExit、目录枚举等）丢到全局并发执行器。
func runBlocking<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await Task.detached(priority: .userInitiated) { work() }.value
}
