import CryptoKit
import Foundation

/// otpauth:// 行 → TOTP 值（RFC 6238）。pass otp 不可用时的进程内兜底。纯函数，单测覆盖。
enum TOTP {
    static func generate(from otpauthLine: String, now: Date = Date()) -> String? {
        guard let range = otpauthLine.range(of: "otpauth://") else { return nil }
        let urlText = String(otpauthLine[range.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: urlText) else { return nil }

        var query: [String: String] = [:]
        for item in components.queryItems ?? [] {
            let key = item.name.lowercased()
            guard query[key] == nil, let value = item.value else { continue }
            query[key] = value
        }

        guard let secretText = query["secret"], let secret = base32Decode(secretText) else { return nil }
        let periodSeconds = Int(query["period"] ?? "30") ?? 30
        guard periodSeconds > 0 else { return nil }
        let digits = Int(query["digits"] ?? "6") ?? 6
        guard (1...9).contains(digits) else { return nil }

        let algorithm = (query["algorithm"] ?? "SHA1").uppercased()
        guard ["SHA1", "SHA256", "SHA512"].contains(algorithm) else { return nil }

        let counter = UInt64(floor(now.timeIntervalSince1970 / TimeInterval(periodSeconds)))
        let message = withUnsafeBytes(of: counter.bigEndian) { Data($0) }
        let key = SymmetricKey(data: secret)

        let hash: Data
        switch algorithm {
        case "SHA256":
            hash = Data(HMAC<SHA256>.authenticationCode(for: message, using: key))
        case "SHA512":
            hash = Data(HMAC<SHA512>.authenticationCode(for: message, using: key))
        default:
            hash = Data(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: key))
        }

        guard let last = hash.last else { return nil }
        let offset = Int(last & 0x0f)
        guard hash.count >= offset + 4 else { return nil }
        let code = (UInt32(hash[offset] & 0x7f) << 24)
            | (UInt32(hash[offset + 1]) << 16)
            | (UInt32(hash[offset + 2]) << 8)
            | UInt32(hash[offset + 3])
        let divisor = UInt32(pow(10.0, Double(digits)))
        return String(format: "%0*u", digits, code % divisor)
    }

    static func base32Decode(_ input: String) -> Data? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        let lookup = Dictionary(uniqueKeysWithValues: alphabet.enumerated().map { (String($0.element), UInt8($0.offset)) })
        let cleaned = input.uppercased().filter { $0 != "=" && !$0.isWhitespace }
        guard !cleaned.isEmpty else { return nil }

        var buffer = 0
        var bitsLeft = 0
        var bytes: [UInt8] = []
        for char in cleaned {
            guard let value = lookup[String(char)] else { return nil }
            buffer = (buffer << 5) | Int(value)
            bitsLeft += 5
            if bitsLeft >= 8 {
                bytes.append(UInt8((buffer >> (bitsLeft - 8)) & 0xff))
                bitsLeft -= 8
            }
        }
        return bytes.isEmpty ? nil : Data(bytes)
    }
}
