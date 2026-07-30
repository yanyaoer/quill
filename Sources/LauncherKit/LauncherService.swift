import Foundation

/// launcher 核心门面：候选缓存/刷新、执行、使用记录。actor 顺序性替代
/// 旧实现的手写 generation 防串号。UI 侧持 Snapshot，键入过滤走
/// Matcher.rank（纯函数，主线程同步，避免每击键跨 actor）。
public actor LauncherService {
    public struct Snapshot: Sendable {
        public let candidates: [Candidate]
        /// usageKey → frecency 加成，喂给 Matcher.rank。
        public let frecency: [String: Double]

        public static let empty = Snapshot(candidates: [], frecency: [:])
    }

    private let index: Index
    private let sources: [any CandidateSource]
    private let cacheDuration: TimeInterval
    private let commands = LauncherCommandService()
    private var cached: [Candidate] = []
    private var loadedFromDisk = false
    // actor 可重入：refresh 在 await source.fetch() 挂起期间可能被再次触发，
    // 合并到同一个在途任务，避免重复枚举所有源。
    private var inflightRefresh: Task<Snapshot, Never>?

    public init() {
        self.init(index: Index(), sources: Self.defaultSources(), cacheDuration: 7200)
    }

    init(index: Index, sources: [any CandidateSource], cacheDuration: TimeInterval) {
        self.index = index
        self.sources = sources
        self.cacheDuration = cacheDuration
    }

    static func defaultSources() -> [any CandidateSource] {
        [AppSource(), SpecialSource(), ShortcutsSource(), PassSource()]
    }

    /// SQLite 缓存快照（首次调用读盘，之后内存）。
    public func cachedSnapshot() -> Snapshot {
        if !loadedFromDisk {
            cached = index.loadCandidates()
            loadedFromDisk = true
        }
        return Snapshot(candidates: cached, frecency: index.usageBoosts())
    }

    /// 缓存过期（或为空）时全量刷新并持久化；未过期返回 nil。
    public func refreshIfStale() async -> Snapshot? {
        _ = cachedSnapshot()
        guard cached.isEmpty || index.isExpired(cacheDuration: cacheDuration) else { return nil }
        return await forceRefresh()
    }

    public func forceRefresh() async -> Snapshot {
        if let inflightRefresh {
            return await inflightRefresh.value
        }
        let task = Task { await performRefresh() }
        inflightRefresh = task
        let snapshot = await task.value
        inflightRefresh = nil
        return snapshot
    }

    private func performRefresh() async -> Snapshot {
        var records: [Candidate] = []
        for source in sources {
            records.append(contentsOf: await source.fetch())
        }
        let unique = stableUnique(records) { $0.usageKey }
        index.replaceAll(with: unique)
        if !unique.isEmpty {
            cached = unique
            loadedFromDisk = true
        }
        return Snapshot(candidates: cached, frecency: index.usageBoosts())
    }

    public func perform(_ candidate: Candidate) async -> ActionOutcome {
        await ActionRunner.perform(candidate)
    }

    public nonisolated func performPassField(_ field: PassField) -> ActionOutcome {
        ActionRunner.copyToClipboard(field.value, concealed: true)
        return .dismiss
    }

    public func resolve(_ command: LauncherCommand) async throws -> LauncherCommandOutput {
        try await commands.resolve(command)
    }

    public nonisolated func copyCommandOutput(_ output: LauncherCommandOutput) {
        ActionRunner.copyToClipboard(output.copyText)
    }

    public func recordUse(_ candidate: Candidate) {
        index.recordUse(source: candidate.source, sourceID: candidate.sourceID)
    }
}
