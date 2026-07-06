import XCTest
@testable import LauncherKit

final class IndexTests: XCTestCase {
    private var index: Index!

    override func setUp() {
        super.setUp()
        let path = NSTemporaryDirectory() + "launcherkit-test-\(UUID().uuidString).sqlite"
        index = Index(databasePath: path)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: index.databasePath)
        try? FileManager.default.removeItem(atPath: index.databasePath + "-wal")
        try? FileManager.default.removeItem(atPath: index.databasePath + "-shm")
        super.tearDown()
    }

    private func candidate(_ title: String, source: String = "app") -> Candidate {
        Candidate(kind: .app, title: title, subtitle: "App", value: "\(title).app", source: source, sourceID: title)
    }

    func testEmptyDatabaseLoadsEmptyAndIsExpired() {
        XCTAssertEqual(index.loadCandidates(), [])
        XCTAssertTrue(index.isExpired(cacheDuration: 7200))
    }

    func testReplaceAllRoundTrip() {
        let items = [candidate("Safari"), candidate("Mail")]
        index.replaceAll(with: items)
        let loaded = index.loadCandidates()
        XCTAssertEqual(Set(loaded.map(\.title)), ["Safari", "Mail"])
        XCTAssertFalse(index.isExpired(cacheDuration: 7200))
        XCTAssertTrue(index.isExpired(cacheDuration: 0))
    }

    func testGenerationRemovesStaleEntries() {
        index.replaceAll(with: [candidate("Safari"), candidate("Mail")])
        index.replaceAll(with: [candidate("Safari"), candidate("Notes")])   // Mail 已卸载
        XCTAssertEqual(Set(index.loadCandidates().map(\.title)), ["Safari", "Notes"])
    }

    func testReplaceAllUpdatesChangedFields() {
        index.replaceAll(with: [candidate("Safari")])
        let renamed = Candidate(kind: .app, title: "Safari Tech Preview", subtitle: "App", value: "Safari.app", source: "app", sourceID: "Safari")
        index.replaceAll(with: [renamed])
        XCTAssertEqual(index.loadCandidates().map(\.title), ["Safari Tech Preview"])
    }

    func testEmptyRefreshKeepsPreviousGeneration() {
        index.replaceAll(with: [candidate("Safari")])
        index.replaceAll(with: [])   // 刷新失败/空结果：上一代保留
        XCTAssertEqual(index.loadCandidates().map(\.title), ["Safari"])
    }

    func testUsageRecordingAndBoosts() {
        let safari = candidate("Safari")
        XCTAssertEqual(index.usageBoosts(), [:])

        index.recordUse(source: safari.source, sourceID: safari.sourceID)
        index.recordUse(source: safari.source, sourceID: safari.sourceID)
        let boosts = index.usageBoosts()
        XCTAssertEqual(boosts.count, 1)
        XCTAssertGreaterThan(boosts[safari.usageKey] ?? 0, 0)

        // 次数累积：再多次使用 boost 单调不减。
        index.recordUse(source: safari.source, sourceID: safari.sourceID)
        XCTAssertGreaterThanOrEqual(index.usageBoosts()[safari.usageKey] ?? 0, boosts[safari.usageKey] ?? 0)
    }
}
