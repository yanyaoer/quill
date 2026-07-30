import XCTest
@testable import LauncherKit

final class LauncherCommandTests: XCTestCase {
    func testCommandParsingRequiresExactPrefix() {
        XCTAssertEqual(LauncherCommand.parse("calc 1+2"), .calculate("1+2"))
        XCTAssertEqual(
            LauncherCommand.parse("  TRANSLATE   what you want to do  "),
            .translate("what you want to do")
        )
        XCTAssertEqual(LauncherCommand.parse("calc"), .calculate(""))
        XCTAssertNil(LauncherCommand.parse("calculator 1+2"))
        XCTAssertNil(LauncherCommand.parse("recalculate 1+2"))
    }

    func testArithmeticPrecedenceAndFormatting() {
        XCTAssertEqual(Calculator.evaluate("1+2"), .value("3"))
        XCTAssertEqual(Calculator.evaluate("2 * (3 + 4)"), .value("14"))
        XCTAssertEqual(Calculator.evaluate("2^3^2"), .value("512"))
        XCTAssertEqual(Calculator.evaluate("-2^2"), .value("-4"))
        XCTAssertEqual(Calculator.evaluate("0.1 + 0.2"), .value("0.3"))
        XCTAssertEqual(Calculator.evaluate("1e3 / 4"), .value("250"))
        XCTAssertEqual(Calculator.evaluate("pi * 2"), .value("6.28318530718"))
    }

    func testArithmeticRejectsMalformedAndNonFiniteInput() {
        XCTAssertEqual(Calculator.evaluate(""), .invalid)
        XCTAssertEqual(Calculator.evaluate("1+"), .invalid)
        XCTAssertEqual(Calculator.evaluate("(1+2"), .invalid)
        XCTAssertEqual(Calculator.evaluate("1/0"), .invalid)
        XCTAssertEqual(Calculator.evaluate("sqrt(4)"), .invalid)
        XCTAssertEqual(Calculator.evaluate(String(repeating: "1", count: 257)), .invalid)
    }

    func testCurrencyConversionParsing() {
        XCTAssertEqual(
            Calculator.evaluate("100 USD to CNY"),
            .currency(CurrencyConversion(amount: 100, source: "USD", target: "CNY"))
        )
        XCTAssertEqual(
            Calculator.evaluate("eur -> jpy"),
            .currency(CurrencyConversion(amount: 1, source: "EUR", target: "JPY"))
        )
        XCTAssertEqual(
            Calculator.evaluate("(1+2) gbp in usd"),
            .currency(CurrencyConversion(amount: 3, source: "GBP", target: "USD"))
        )
    }

    func testImmediateOutputOnlyHandlesLocalArithmetic() {
        XCTAssertEqual(
            LauncherCommandService.immediateOutput(for: .calculate("1+2")),
            LauncherCommandOutput(display: "3", copyText: "3")
        )
        XCTAssertNil(
            LauncherCommandService.immediateOutput(for: .calculate("1 USD to CNY"))
        )
        XCTAssertNil(
            LauncherCommandService.immediateOutput(for: .translate("hello"))
        )
    }

    func testTranslationResponseDecoding() throws {
        let success = Data(#"{"code":200,"data":"你想做什么"}"#.utf8)
        XCTAssertEqual(
            try TranslationClient.decode(data: success, statusCode: 200),
            "你想做什么"
        )

        let failure = Data(#"{"code":500,"message":"service unavailable","data":null}"#.utf8)
        XCTAssertThrowsError(try TranslationClient.decode(data: failure, statusCode: 500)) { error in
            XCTAssertEqual(
                error as? LauncherCommandError,
                .translationFailed("service unavailable")
            )
        }
    }
}
