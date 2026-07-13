import XCTest
@testable import ClipboardKit

final class ClipboardStoreTests: XCTestCase {
    private var store: ClipboardStore!

    override func setUp() {
        super.setUp()
        let path = NSTemporaryDirectory() + "clipboardkit-test-\(UUID().uuidString).sqlite"
        store = ClipboardStore(databasePath: path)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: store.databasePath)
        try? FileManager.default.removeItem(atPath: store.databasePath + "-wal")
        try? FileManager.default.removeItem(atPath: store.databasePath + "-shm")
        super.tearDown()
    }

    func testSaveTextAndReadBack() {
        store.save(kind: .text, text: "hello world", blob: nil, preview: "hello world")
        let items = store.recentSummaries(limit: 10)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].kind, .text)
        XCTAssertEqual(items[0].preview, "hello world")
        XCTAssertEqual(items[0].copyCount, 1)
        let payload = store.payload(id: items[0].id)
        XCTAssertEqual(payload?.text, "hello world")
        XCTAssertNil(payload?.blob)
    }

    func testDuplicateCopyBumpsInsteadOfInserting() {
        store.save(kind: .text, text: "dup", blob: nil, preview: "dup", now: Date(timeIntervalSince1970: 1000))
        store.save(kind: .text, text: "other", blob: nil, preview: "other", now: Date(timeIntervalSince1970: 2000))
        store.save(kind: .text, text: "dup", blob: nil, preview: "dup", now: Date(timeIntervalSince1970: 3000))
        let items = store.recentSummaries(limit: 10)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].preview, "dup")   // 重复复制浮顶
        XCTAssertEqual(items[0].copyCount, 2)
        XCTAssertEqual(items[1].preview, "other")
    }

    func testSameBytesDifferentKindAreDistinct() {
        store.save(kind: .text, text: "/tmp/a", blob: nil, preview: "/tmp/a")
        store.save(kind: .file, text: "/tmp/a", blob: nil, preview: "a")
        XCTAssertEqual(store.recentSummaries(limit: 10).count, 2)
    }

    func testTrimKeepsMostRecentMaxItems() {
        for i in 0..<10 {
            store.save(kind: .text, text: "item-\(i)", blob: nil, preview: "item-\(i)",
                       now: Date(timeIntervalSince1970: Double(i)))
        }
        store.trim(maxItems: 4, nonTextTTL: 365 * 86400, now: Date(timeIntervalSince1970: 100))
        let items = store.recentSummaries(limit: 100)
        XCTAssertEqual(items.map(\.preview), ["item-9", "item-8", "item-7", "item-6"])
    }

    func testNonTextExpiresAfterTTLWhileTextStays() {
        let old = Date(timeIntervalSince1970: 0)
        store.save(kind: .image, text: nil, blob: Data([1, 2, 3]), preview: "图片 1×1", now: old)
        store.save(kind: .file, text: "/tmp/a", blob: nil, preview: "a", now: old)
        store.save(kind: .text, text: "keep", blob: nil, preview: "keep", now: old)
        store.trim(maxItems: 100, nonTextTTL: 7 * 86400, now: Date(timeIntervalSince1970: 8 * 86400))
        XCTAssertEqual(store.recentSummaries(limit: 100).map(\.preview), ["keep"])
    }

    func testFreshNonTextSurvivesTrim() {
        let now = Date(timeIntervalSince1970: 1000)
        store.save(kind: .image, text: nil, blob: Data([9]), preview: "图片", now: now)
        store.trim(maxItems: 100, nonTextTTL: 7 * 86400, now: now)
        XCTAssertEqual(store.recentSummaries(limit: 10).count, 1)
    }

    func testImagePayloadRoundTrip() {
        let blob = Data((0..<256).map { UInt8($0 % 256) })
        store.save(kind: .image, text: nil, blob: blob, preview: "图片 16×16")
        guard let item = store.recentSummaries(limit: 1).first else { return XCTFail("缺少条目") }
        let payload = store.payload(id: item.id)
        XCTAssertEqual(payload?.kind, .image)
        XCTAssertEqual(payload?.blob, blob)
        XCTAssertNil(payload?.text)
    }

    func testPayloadForMissingIDReturnsNil() {
        XCTAssertNil(store.payload(id: 12345))
    }

    func testTogglePinReturnsStateAndSortsPinnedFirst() {
        store.save(kind: .text, text: "old", blob: nil, preview: "old", now: Date(timeIntervalSince1970: 1000))
        store.save(kind: .text, text: "new", blob: nil, preview: "new", now: Date(timeIntervalSince1970: 2000))
        guard let old = store.recentSummaries(limit: 10).last else { return XCTFail("缺少条目") }
        XCTAssertEqual(store.togglePin(id: old.id), true)
        XCTAssertEqual(store.recentSummaries(limit: 10).map(\.preview), ["old", "new"])   // 置顶浮到最前
        XCTAssertEqual(store.togglePin(id: old.id), false)
        XCTAssertEqual(store.recentSummaries(limit: 10).map(\.preview), ["new", "old"])   // 取消后回归时序
        XCTAssertNil(store.togglePin(id: 99999))
    }

    func testPinnedExemptFromTTLAndCountTrim() {
        let old = Date(timeIntervalSince1970: 0)
        store.save(kind: .image, text: nil, blob: Data([1]), preview: "pinned-image", now: old)
        store.save(kind: .text, text: "pinned-text", blob: nil, preview: "pinned-text", now: old)
        for item in store.recentSummaries(limit: 10) {
            XCTAssertEqual(store.togglePin(id: item.id), true)
        }
        for i in 0..<5 {
            store.save(kind: .text, text: "item-\(i)", blob: nil, preview: "item-\(i)",
                       now: Date(timeIntervalSince1970: Double(100 + i)))
        }
        // TTL 早已超期、上限 2 也容不下 4 条——但置顶的图片/文本都必须活下来，
        // 且不占未置顶条目的配额（未置顶保留最近 2 条）。
        store.trim(maxItems: 2, nonTextTTL: 7 * 86400, now: Date(timeIntervalSince1970: 30 * 86400))
        let previews = store.recentSummaries(limit: 10).map(\.preview)
        XCTAssertEqual(Set(previews), ["pinned-image", "pinned-text", "item-4", "item-3"])
    }

    func testDeleteRemovesSingleItem() {
        store.save(kind: .text, text: "keep", blob: nil, preview: "keep")
        store.save(kind: .text, text: "drop", blob: nil, preview: "drop")
        guard let drop = store.recentSummaries(limit: 10).first(where: { $0.preview == "drop" }) else {
            return XCTFail("缺少条目")
        }
        store.delete(id: drop.id)
        XCTAssertEqual(store.recentSummaries(limit: 10).map(\.preview), ["keep"])
        XCTAssertNil(store.payload(id: drop.id))
    }

    func testClearUnpinnedKeepsPinned() {
        store.save(kind: .text, text: "pinned", blob: nil, preview: "pinned")
        store.save(kind: .text, text: "plain-1", blob: nil, preview: "plain-1")
        store.save(kind: .image, text: nil, blob: Data([1]), preview: "plain-2")
        guard let pinned = store.recentSummaries(limit: 10).first(where: { $0.preview == "pinned" }) else {
            return XCTFail("缺少条目")
        }
        XCTAssertEqual(store.togglePin(id: pinned.id), true)
        store.clearUnpinned()
        XCTAssertEqual(store.recentSummaries(limit: 10).map(\.preview), ["pinned"])
    }

    func testTextWithEmbeddedNulRoundTripsAndDoesNotCollide() {
        store.save(kind: .text, text: "abc\0def", blob: nil, preview: "abc")
        guard let item = store.recentSummaries(limit: 1).first else { return XCTFail("缺少条目") }
        XCTAssertEqual(store.payload(id: item.id)?.text, "abc\0def")
        // 截断到首个 \0 后同前缀的另一条不得被吞并
        store.save(kind: .text, text: "abc\0xyz", blob: nil, preview: "abc")
        XCTAssertEqual(store.recentSummaries(limit: 10).count, 2)
    }
}

final class ClipboardTextSanitizerTests: XCTestCase {
    func testStripsAnsiCSIAndBracketedPasteMarkers() {
        let text = "\u{1B}[31mred\u{1B}[0m \u{1B}[200~paste\u{1B}[201~"
        XCTAssertEqual(ClipboardTextSanitizer.sanitize(text), "red paste")
    }

    func testStripsRenderedEscapeCSIFromTerminalCopies() {
        let text = "set -g status-right '#{=22:pane_title} %H:%M %d-%b-%y @yányào.com'\u{241B}[27;5;106~"
        XCTAssertEqual(
            ClipboardTextSanitizer.sanitize(text),
            "set -g status-right '#{=22:pane_title} %H:%M %d-%b-%y @yányào.com'"
        )
        XCTAssertEqual(ClipboardTextSanitizer.sanitize("Press \u{241B} to cancel"), "Press \u{241B} to cancel")
    }

    func testStripsOSCHyperlinkWrappersAndShellIntegrationMarks() {
        let text = "\u{1B}]133;A\u{07}prompt \u{1B}]8;;https://example.com\u{07}label\u{1B}]8;;\u{07}"
        XCTAssertEqual(ClipboardTextSanitizer.sanitize(text), "prompt label")
    }

    func testRemovesControlsButPreservesTabsAndNewlines() {
        let text = "a\0b\u{7F}c\td\re\r\nf\n"
        XCTAssertEqual(ClipboardTextSanitizer.sanitize(text), "abc\td\ne\nf\n")
    }

    func testStrayEscapeDropsItselfWithoutEatingFollowingText() {
        // 旧实现把 ESC+任意字符当两字符序列整对吞掉："\e orch" 粘贴出来变 "rch"。
        XCTAssertEqual(ClipboardTextSanitizer.sanitize("\u{1B}orch decision"), "orch decision")
        XCTAssertEqual(ClipboardTextSanitizer.sanitize("\u{1B}"), "")
        XCTAssertEqual(ClipboardTextSanitizer.sanitize("a\u{1B}\u{1B}b"), "ab")
    }

    func testUnterminatedSequenceOnlyDropsIntroducer() {
        // OSC 缺 BEL/ST 终止符：旧实现吞到文末，正文全丢。
        XCTAssertEqual(ClipboardTextSanitizer.sanitize("\u{1B}]8;;https://x rest"), "]8;;https://x rest")
        // CSI 中途出现非参数字节（中文）即判非序列，只丢 ESC。
        XCTAssertEqual(ClipboardTextSanitizer.sanitize("\u{1B}[31中文"), "[31中文")
        // ␛ 形态判非序列时连 ␛ 一起保留（它是可见字符）。
        XCTAssertEqual(ClipboardTextSanitizer.sanitize("\u{241B}[31"), "\u{241B}[31")
    }

    func testC1ControlsDropWithoutSwallowingText() {
        // C1 CSI/OSC 在 UTF-8 文本里是乱码残片：旧实现按活序列吞后文（0x9D 无终止符时吞到文末）。
        XCTAssertEqual(ClipboardTextSanitizer.sanitize("a\u{9B}orch b"), "aorch b")
        XCTAssertEqual(ClipboardTextSanitizer.sanitize("a\u{9D}rest of text"), "arest of text")
    }

    func testNormalizesNoBreakSpaceFromTUIPrompts() {
        // 从 tmux 里框选 claude code 等 TUI 的「❯ 」提示行，❯ 后是 nbsp（U+00A0）；
        // 粘贴回 shell 时 nbsp 不分词，命令粘连报 Unknown command。
        XCTAssertEqual(
            ClipboardTextSanitizer.sanitize("\u{276F}\u{A0}orch crocs-review https://example.com"),
            "\u{276F} orch crocs-review https://example.com"
        )
    }
}
