import Foundation

/// 启动器内联命令。命令前缀是显式边界，避免普通搜索文本误触发计算或网络请求。
public enum LauncherCommand: Equatable, Sendable {
    case calculate(String)
    case translate(String)

    public static func parse(_ raw: String) -> LauncherCommand? {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }

        let headEnd = query.firstIndex(where: \.isWhitespace) ?? query.endIndex
        let head = query[..<headEnd].lowercased()
        let payload = query[headEnd...].trimmingCharacters(in: .whitespacesAndNewlines)
        switch head {
        case "calc":
            return .calculate(payload)
        case "translate":
            return .translate(payload)
        default:
            return nil
        }
    }
}

public struct LauncherCommandOutput: Equatable, Sendable {
    public let display: String
    public let copyText: String

    public init(display: String, copyText: String) {
        self.display = display
        self.copyText = copyText
    }
}

public enum LauncherCommandError: LocalizedError, Equatable, Sendable {
    case invalidCalculation
    case exchangeRatesUnavailable
    case unsupportedCurrency(String)
    case translationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidCalculation:
            return "无法计算该表达式"
        case .exchangeRatesUnavailable:
            return "汇率获取失败，请检查网络"
        case .unsupportedCurrency(let code):
            return "暂无 \(code) 汇率"
        case .translationFailed(let message):
            return "翻译失败：\(message)"
        }
    }
}

/// 命令执行门面。纯算术由 UI 每次击键同步求值；只有汇率和翻译走这里的异步网络路径。
public actor LauncherCommandService {
    private var rates: CurrencyRates?

    public init() {}

    public nonisolated static func immediateOutput(for command: LauncherCommand) -> LauncherCommandOutput? {
        guard case .calculate(let expression) = command else { return nil }
        guard case .value(let value) = Calculator.evaluate(expression) else { return nil }
        return LauncherCommandOutput(display: value, copyText: value)
    }

    public func resolve(_ command: LauncherCommand) async throws -> LauncherCommandOutput {
        switch command {
        case .calculate(let expression):
            switch Calculator.evaluate(expression) {
            case .value(let value):
                return LauncherCommandOutput(display: value, copyText: value)
            case .currency(let conversion):
                let currentRates = try await exchangeRates()
                guard currentRates.rate(for: conversion.source) != nil else {
                    throw LauncherCommandError.unsupportedCurrency(conversion.source)
                }
                guard currentRates.rate(for: conversion.target) != nil,
                      let converted = currentRates.convert(
                        conversion.amount,
                        from: conversion.source,
                        to: conversion.target
                      )
                else {
                    throw LauncherCommandError.unsupportedCurrency(conversion.target)
                }
                let value = Calculator.format(converted)
                let text = "\(value) \(conversion.target)"
                return LauncherCommandOutput(display: text, copyText: text)
            case .invalid:
                throw LauncherCommandError.invalidCalculation
            }
        case .translate(let text):
            guard !text.isEmpty else {
                throw LauncherCommandError.translationFailed("请输入英文文本")
            }
            let translated = try await TranslationClient.translate(text)
            return LauncherCommandOutput(display: translated, copyText: translated)
        }
    }

    private func exchangeRates() async throws -> CurrencyRates {
        if let rates, Date().timeIntervalSince(rates.fetchedAt) < 24 * 3600 {
            return rates
        }
        do {
            let fetched = try await CurrencyRateClient.fetch()
            rates = fetched
            return fetched
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw LauncherCommandError.exchangeRatesUnavailable
        }
    }
}

// MARK: - Calculator

enum CalculatorEvaluation: Equatable {
    case value(String)
    case currency(CurrencyConversion)
    case invalid
}

struct CurrencyConversion: Equatable {
    let amount: Double
    let source: String
    let target: String
}

enum Calculator {
    static func evaluate(_ raw: String) -> CalculatorEvaluation {
        let expression = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expression.isEmpty, expression.count <= 256 else { return .invalid }

        if let conversion = parseCurrencyConversion(expression) {
            return .currency(conversion)
        }
        guard let value = ArithmeticParser.evaluate(expression) else { return .invalid }
        return .value(format(value))
    }

    static func format(_ value: Double) -> String {
        let normalized = value == 0 || abs(value) < 1e-12 ? 0 : value
        if normalized.rounded() == normalized, abs(normalized) < 1e15 {
            return String(format: "%.0f", locale: Locale(identifier: "en_US_POSIX"), normalized)
        }
        return String(format: "%.12g", locale: Locale(identifier: "en_US_POSIX"), normalized)
    }

    private static func parseCurrencyConversion(_ expression: String) -> CurrencyConversion? {
        let pattern = #"^(?:(.+?)\s+)?([A-Za-z]{3})\s+(?:to|in|->|→)\s+([A-Za-z]{3})$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(expression.startIndex..<expression.endIndex, in: expression)
        guard let match = regex.firstMatch(in: expression, range: range),
              match.range == range,
              let sourceRange = Range(match.range(at: 2), in: expression),
              let targetRange = Range(match.range(at: 3), in: expression)
        else {
            return nil
        }

        let amount: Double
        if match.range(at: 1).location == NSNotFound {
            amount = 1
        } else {
            guard let amountRange = Range(match.range(at: 1), in: expression),
                  let parsed = ArithmeticParser.evaluate(String(expression[amountRange]))
            else {
                return nil
            }
            amount = parsed
        }
        return CurrencyConversion(
            amount: amount,
            source: expression[sourceRange].uppercased(),
            target: expression[targetRange].uppercased()
        )
    }
}

/// 不使用 NSExpression/eval/shell 的小型递归下降解析器。
/// 支持 + - * / % ^、括号、科学计数法、pi/π/e，并拒绝非有限结果。
private struct ArithmeticParser {
    private enum Token: Equatable {
        case number(Double)
        case plus
        case minus
        case multiply
        case divide
        case modulo
        case power
        case leftParen
        case rightParen
    }

    private let tokens: [Token]
    private var index = 0

    static func evaluate(_ expression: String) -> Double? {
        guard let tokens = tokenize(expression), !tokens.isEmpty else { return nil }
        var parser = ArithmeticParser(tokens: tokens)
        guard let result = parser.parseExpression(), parser.index == tokens.count, result.isFinite else {
            return nil
        }
        return result
    }

    private static func tokenize(_ expression: String) -> [Token]? {
        let characters = Array(expression)
        var tokens: [Token] = []
        var index = 0

        while index < characters.count {
            let character = characters[index]
            if character.isWhitespace {
                index += 1
                continue
            }
            switch character {
            case "+": tokens.append(.plus)
            case "-", "−": tokens.append(.minus)
            case "*", "×": tokens.append(.multiply)
            case "/", "÷": tokens.append(.divide)
            case "%": tokens.append(.modulo)
            case "^": tokens.append(.power)
            case "(": tokens.append(.leftParen)
            case ")": tokens.append(.rightParen)
            default:
                if character.isNumber || character == "." {
                    guard let token = numberToken(in: characters, index: &index) else { return nil }
                    tokens.append(token)
                    continue
                }
                if character.isLetter || character == "π" {
                    let start = index
                    while index < characters.count,
                          characters[index].isLetter || characters[index] == "π" {
                        index += 1
                    }
                    switch String(characters[start..<index]).lowercased() {
                    case "pi", "π":
                        tokens.append(.number(.pi))
                    case "e":
                        tokens.append(.number(M_E))
                    default:
                        return nil
                    }
                    continue
                }
                return nil
            }
            index += 1
        }
        return tokens
    }

    private static func numberToken(in characters: [Character], index: inout Int) -> Token? {
        let start = index
        var hasDigit = false
        var hasDecimalPoint = false

        while index < characters.count {
            let character = characters[index]
            if character.isNumber {
                hasDigit = true
                index += 1
            } else if character == ".", !hasDecimalPoint {
                hasDecimalPoint = true
                index += 1
            } else {
                break
            }
        }
        guard hasDigit else { return nil }

        if index < characters.count, characters[index] == "e" || characters[index] == "E" {
            let exponentStart = index
            index += 1
            if index < characters.count, characters[index] == "+" || characters[index] == "-" {
                index += 1
            }
            let digitsStart = index
            while index < characters.count, characters[index].isNumber {
                index += 1
            }
            if digitsStart == index {
                index = exponentStart
            }
        }

        let text = String(characters[start..<index])
        guard let value = Double(text), value.isFinite else { return nil }
        return .number(value)
    }

    private mutating func parseExpression() -> Double? {
        guard var value = parseTerm() else { return nil }
        while index < tokens.count {
            switch tokens[index] {
            case .plus:
                index += 1
                guard let rhs = parseTerm() else { return nil }
                value += rhs
            case .minus:
                index += 1
                guard let rhs = parseTerm() else { return nil }
                value -= rhs
            default:
                return value
            }
        }
        return value
    }

    private mutating func parseTerm() -> Double? {
        guard var value = parseUnary() else { return nil }
        while index < tokens.count {
            switch tokens[index] {
            case .multiply:
                index += 1
                guard let rhs = parseUnary() else { return nil }
                value *= rhs
            case .divide:
                index += 1
                guard let rhs = parseUnary(), rhs != 0 else { return nil }
                value /= rhs
            case .modulo:
                index += 1
                guard let rhs = parseUnary(), rhs != 0 else { return nil }
                value.formTruncatingRemainder(dividingBy: rhs)
            default:
                return value
            }
        }
        return value
    }

    private mutating func parseUnary() -> Double? {
        guard index < tokens.count else { return nil }
        switch tokens[index] {
        case .plus:
            index += 1
            return parseUnary()
        case .minus:
            index += 1
            guard let value = parseUnary() else { return nil }
            return -value
        default:
            return parsePower()
        }
    }

    private mutating func parsePower() -> Double? {
        guard let base = parsePrimary() else { return nil }
        guard index < tokens.count, tokens[index] == .power else { return base }
        index += 1
        guard let exponent = parseUnary() else { return nil }
        let value = pow(base, exponent)
        return value.isFinite ? value : nil
    }

    private mutating func parsePrimary() -> Double? {
        guard index < tokens.count else { return nil }
        switch tokens[index] {
        case .number(let value):
            index += 1
            return value
        case .leftParen:
            index += 1
            guard let value = parseExpression(),
                  index < tokens.count,
                  tokens[index] == .rightParen
            else {
                return nil
            }
            index += 1
            return value
        default:
            return nil
        }
    }
}

// MARK: - Exchange rates

private struct CurrencyRates: Sendable {
    let base: String
    let values: [String: Double]
    let fetchedAt: Date

    func rate(for code: String) -> Double? {
        if code == base { return 1 }
        guard let value = values[code], value > 0, value.isFinite else { return nil }
        return value
    }

    func convert(_ amount: Double, from source: String, to target: String) -> Double? {
        guard let sourceRate = rate(for: source), let targetRate = rate(for: target) else {
            return nil
        }
        let result = amount / sourceRate * targetRate
        return result.isFinite ? result : nil
    }
}

private enum CurrencyRateClient {
    private static let endpoint = URL(string: "https://api.frankfurter.dev/v2/rates?base=USD")!

    static func fetch() async throws -> CurrencyRates {
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await NetworkSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, data.count <= 1_000_000 else {
            throw URLError(.badServerResponse)
        }

        let rows = try JSONDecoder().decode([RateRow].self, from: data)
        guard let base = rows.first?.base else { throw URLError(.cannotParseResponse) }
        var values: [String: Double] = [:]
        for row in rows where row.base == base && row.rate > 0 && row.rate.isFinite {
            values[row.quote] = row.rate
        }
        guard !values.isEmpty else { throw URLError(.cannotParseResponse) }
        return CurrencyRates(base: base, values: values, fetchedAt: Date())
    }

    private struct RateRow: Decodable {
        let base: String
        let quote: String
        let rate: Double
    }
}

// MARK: - Translation

enum TranslationClient {
    private static let endpoint = URL(string: "https://deeplx.mingming.dev/translate")!

    static func translate(_ text: String) async throws -> String {
        guard text.count <= 5_000 else {
            throw LauncherCommandError.translationFailed("文本过长")
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            TranslationRequest(text: text, sourceLang: "en", targetLang: "zh")
        )

        do {
            let (data, response) = try await NetworkSession.shared.data(for: request)
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            return try decode(data: data, statusCode: statusCode)
        } catch let error as LauncherCommandError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw LauncherCommandError.translationFailed("请检查网络")
        }
    }

    static func decode(data: Data, statusCode: Int) throws -> String {
        guard data.count <= 1_000_000 else {
            throw LauncherCommandError.translationFailed("响应过大")
        }
        let payload = try? JSONDecoder().decode(TranslationResponse.self, from: data)
        guard (200..<300).contains(statusCode),
              let translated = payload?.data?.trimmingCharacters(in: .whitespacesAndNewlines),
              !translated.isEmpty
        else {
            let message = payload?.message?.trimmingCharacters(in: .whitespacesAndNewlines)
            throw LauncherCommandError.translationFailed(
                message.flatMap { $0.isEmpty ? nil : String($0.prefix(160)) } ?? "服务暂不可用"
            )
        }
        return translated
    }

    private struct TranslationRequest: Encodable {
        let text: String
        let sourceLang: String
        let targetLang: String

        enum CodingKeys: String, CodingKey {
            case text
            case sourceLang = "source_lang"
            case targetLang = "target_lang"
        }
    }

    private struct TranslationResponse: Decodable {
        let message: String?
        let data: String?
    }
}

private enum NetworkSession {
    static let shared: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()
}
