import XCTest
@testable import LauncherKit

final class TOTPTests: XCTestCase {
    // RFC 6238 Appendix B：SHA-1，secret = ASCII "12345678901234567890"
    // 的 Base32 编码 GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ。
    private let secret = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"

    func testRFC6238VectorT59() {
        let line = "otpauth://totp/x?secret=\(secret)&digits=8&period=30"
        let value = TOTP.generate(from: line, now: Date(timeIntervalSince1970: 59))
        XCTAssertEqual(value, "94287082")
    }

    func testRFC6238VectorT1111111109() {
        let line = "otpauth://totp/x?secret=\(secret)&digits=8"
        let value = TOTP.generate(from: line, now: Date(timeIntervalSince1970: 1_111_111_109))
        XCTAssertEqual(value, "07081804")
    }

    func testDefaultSixDigits() {
        let line = "otpauth://totp/x?secret=\(secret)"
        let value = TOTP.generate(from: line, now: Date(timeIntervalSince1970: 59))
        XCTAssertEqual(value, "287082")
    }

    func testLinePrefixIsTolerated() {
        // pass 条目里常见 "otpauth: otpauth://..." 之类的前缀行。
        let line = "otp: otpauth://totp/x?secret=\(secret)&digits=8&period=30"
        XCTAssertEqual(TOTP.generate(from: line, now: Date(timeIntervalSince1970: 59)), "94287082")
    }

    func testInvalidInputsReturnNil() {
        XCTAssertNil(TOTP.generate(from: "not a url"))
        XCTAssertNil(TOTP.generate(from: "otpauth://totp/x?digits=6"))                    // 无 secret
        XCTAssertNil(TOTP.generate(from: "otpauth://totp/x?secret=@@@@"))                 // 非法 base32
        XCTAssertNil(TOTP.generate(from: "otpauth://totp/x?secret=\(secret)&algorithm=MD5"))
        XCTAssertNil(TOTP.generate(from: "otpauth://totp/x?secret=\(secret)&period=0"))
        XCTAssertNil(TOTP.generate(from: "otpauth://totp/x?secret=\(secret)&digits=10"))
    }

    func testBase32Decode() {
        XCTAssertEqual(TOTP.base32Decode("GEZDGNBV"), Data("12345".utf8))
        XCTAssertEqual(TOTP.base32Decode("gezdgnbv"), Data("12345".utf8))   // 大小写不敏感
        XCTAssertEqual(TOTP.base32Decode("GEZDGNBV======"), Data("12345".utf8))  // padding
        XCTAssertNil(TOTP.base32Decode("18@!"))
        XCTAssertNil(TOTP.base32Decode(""))
    }
}
