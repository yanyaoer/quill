import XCTest
@testable import QuillCore

final class BiliURLTests: XCTestCase {
    func testAcceptsBilibiliAndShortLinks() {
        XCTAssertNotNil(BiliURL.validated("https://www.bilibili.com/video/BV1M33G6CE7y?spm_id_from=333"))
        XCTAssertNotNil(BiliURL.validated("https://b23.tv/abc123"))
        XCTAssertNotNil(BiliURL.validated("https://space.bilibili.com/1"))
    }

    func testRejectsLookalikeAndUnsafeURLs() {
        XCTAssertNil(BiliURL.validated("https://bilibili.com.evil.example/video/BV1"))
        XCTAssertNil(BiliURL.validated("https://evilbilibili.com/video/BV1"))
        XCTAssertNil(BiliURL.validated("http://www.bilibili.com/video/BV1"))
        XCTAssertNil(BiliURL.validated("javascript:alert(1)"))
        XCTAssertNil(BiliURL.validated("https://user@www.bilibili.com/video/BV1"))
        XCTAssertNil(BiliURL.validated("https://www.bilibili.com:443/video/BV1"))
    }

    func testBridgeRoundTrip() throws {
        let raw = "https://www.bilibili.com/video/BV1M33G6CE7y?spm_id_from=333.1007"
        let bridge = try XCTUnwrap(BiliURL.bridgeURL(for: raw))
        XCTAssertEqual(bridge.scheme, "quill-bili")
        XCTAssertEqual(BiliURL.target(fromBridgeURL: bridge)?.absoluteString, raw)
    }

    func testRejectsForgedBridgeURLs() {
        XCTAssertNil(BiliURL.target(fromBridgeURL: URL(string: "quill-bili://play?url=https://evil.example")!))
        XCTAssertNil(BiliURL.target(fromBridgeURL: URL(string: "quill-bili://other?url=https://www.bilibili.com/video/BV1")!))
        XCTAssertNil(BiliURL.target(fromBridgeURL: URL(string: "quill-bili://play/path?url=https://www.bilibili.com/video/BV1")!))
        XCTAssertNil(BiliURL.target(fromBridgeURL: URL(string: "quill-bili://play?url=https://www.bilibili.com/video/BV1&extra=1")!))
    }
}
