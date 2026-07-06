import XCTest
@testable import LauncherKit

final class PassParsingTests: XCTestCase {
    func testPasswordOnly() {
        let parsed = PassSource.parseFields(content: "s3cret\n")
        XCTAssertEqual(parsed?.password, "s3cret")
        XCTAssertNil(parsed?.username)
        XCTAssertNil(parsed?.otpauthLine)
    }

    func testUsernameVariants() {
        for key in ["username", "user", "login", "email", "Username", "LOGIN"] {
            let parsed = PassSource.parseFields(content: "pw\n\(key): alice@example.com\n")
            XCTAssertEqual(parsed?.username, "alice@example.com", "key=\(key)")
        }
    }

    func testUsernameLineWithoutColonIsSkipped() {
        let parsed = PassSource.parseFields(content: "pw\nusername alice\nlogin: bob\n")
        XCTAssertEqual(parsed?.username, "bob")
    }

    func testOTPAuthLineExtracted() {
        let content = """
        pw
        user: alice
        otpauth://totp/x?secret=GEZDGNBV
        """
        let parsed = PassSource.parseFields(content: content)
        XCTAssertEqual(parsed?.otpauthLine, "otpauth://totp/x?secret=GEZDGNBV")
    }

    func testEmptyContentReturnsNil() {
        XCTAssertNil(PassSource.parseFields(content: ""))
        XCTAssertNil(PassSource.parseFields(content: "\n\n"))
    }
}
