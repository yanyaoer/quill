import XCTest
@testable import LauncherKit

final class MatcherTests: XCTestCase {
    private func candidate(_ title: String, subtitle: String = "App", value: String? = nil) -> Candidate {
        Candidate(kind: .app, title: title, subtitle: subtitle, value: value ?? "\(title).app", source: "app", sourceID: title)
    }

    // MARK: 分档

    func testPrefixBeatsInitialsBeatsSubstring() {
        let prefix = Matcher.score(candidate("Safari"), tokens: ["sa"])
        let initials = Matcher.score(candidate("System Advisor"), tokens: ["sa"])
        let substring = Matcher.score(candidate("Mosaic"), tokens: ["sa"])
        XCTAssertNotNil(prefix)
        XCTAssertNotNil(initials)
        XCTAssertNotNil(substring)
        XCTAssertGreaterThan(prefix!, initials!)
        XCTAssertGreaterThan(initials!, substring!)
    }

    func testInitialsAbbreviation() {
        XCTAssertNotNil(Matcher.score(candidate("Google Chrome"), tokens: ["gc"]))
        XCTAssertNotNil(Matcher.score(candidate("QuickTime Player"), tokens: ["qtp"]))
        XCTAssertNil(Matcher.score(candidate("Google Chrome"), tokens: ["gx"]))
    }

    func testInitialsHandlesSeparatorsAndCamelCase() {
        XCTAssertEqual(Matcher.initials(of: "Google Chrome"), "gc")
        XCTAssertEqual(Matcher.initials(of: "QuickTime Player"), "qtp")
        XCTAssertEqual(Matcher.initials(of: "my-tool_name.sh"), "mtns")
    }

    func testAllTokensMustMatch() {
        XCTAssertNotNil(Matcher.score(candidate("Google Chrome"), tokens: ["goo", "chr"]))
        XCTAssertNil(Matcher.score(candidate("Google Chrome"), tokens: ["goo", "zzz"]))
    }

    func testValueAndSubtitleMatchLowest() {
        let bySubtitle = Matcher.score(candidate("工具", subtitle: "Pass • work/tool"), tokens: ["work"])
        XCTAssertNotNil(bySubtitle)
        XCTAssertEqual(bySubtitle!, 30, accuracy: 0.001)
    }

    func testCaseInsensitiveAndCJKSubstring() {
        XCTAssertNotNil(Matcher.score(candidate("Google Chrome"), tokens: ["GOOGLE".lowercased()]))
        XCTAssertNotNil(Matcher.score(candidate("网易云音乐"), tokens: ["云音"]))
    }

    // MARK: 排序

    func testRankOrdersByScoreThenStable() {
        let items = [candidate("Mosaic"), candidate("System Advisor"), candidate("Safari")]
        let ranked = Matcher.rank(items, query: "sa")
        XCTAssertEqual(ranked.map(\.title), ["Safari", "System Advisor", "Mosaic"])
    }

    func testRankFiltersNonMatches() {
        let items = [candidate("Safari"), candidate("Mail")]
        XCTAssertEqual(Matcher.rank(items, query: "saf").map(\.title), ["Safari"])
    }

    func testEmptyQueryKeepsOrderButFrecencyFloats() {
        let items = [candidate("Alpha"), candidate("Beta"), candidate("Gamma")]
        let noBoost = Matcher.rank(items, query: "")
        XCTAssertEqual(noBoost.map(\.title), ["Alpha", "Beta", "Gamma"])

        let boosted = Matcher.rank(items, query: "", frecency: [candidate("Beta").usageKey: 50])
        XCTAssertEqual(boosted.first?.title, "Beta")
    }

    func testFrecencyCanLiftFrequentItemOverStrangerPrefix() {
        // 高频使用的子串命中（60 + boost）应能越过陌生项的前缀命中（100）。
        let stranger = candidate("Safari")
        let favorite = candidate("Mosaic")   // "sa" 是子串
        let boost = Frecency.boost(count: 10, lastUsed: Date(), now: Date())
        let ranked = Matcher.rank([stranger, favorite], query: "sa", frecency: [favorite.usageKey: boost])
        XCTAssertEqual(ranked.first?.title, "Mosaic")
    }
}

final class FrecencyTests: XCTestCase {
    func testMonotonicInCount() {
        let now = Date()
        let one = Frecency.boost(count: 1, lastUsed: now, now: now)
        let ten = Frecency.boost(count: 10, lastUsed: now, now: now)
        XCTAssertGreaterThan(ten, one)
        XCTAssertGreaterThan(one, 0)
    }

    func testDecaysWithAge() {
        let now = Date()
        let fresh = Frecency.boost(count: 5, lastUsed: now, now: now)
        let old = Frecency.boost(count: 5, lastUsed: now.addingTimeInterval(-28 * 86400), now: now)
        XCTAssertGreaterThan(fresh, old)
        // 28 天 = 两个半衰期 → 剩 1/4。
        XCTAssertEqual(old, fresh / 4, accuracy: 0.001)
    }

    func testZeroCountIsZero() {
        XCTAssertEqual(Frecency.boost(count: 0, lastUsed: Date(), now: Date()), 0)
    }
}
