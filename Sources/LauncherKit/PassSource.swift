import Foundation

/// pass 密码库：条目列举（fd 优先，FileManager 兜底）与字段解密
/// （pass/gpg 优先，进程内 gpg + TOTP 兜底）。解析逻辑是纯函数，单测覆盖。
struct PassSource: CandidateSource {
    let id = "pass"

    func fetch() async -> [Candidate] {
        await runBlocking {
            Self.listEntryNames().map { name in
                let title = URL(fileURLWithPath: name).lastPathComponent
                let subtitle = name.contains("/") ? "Pass • \(name)" : "Pass"
                return Candidate(
                    kind: .pass,
                    title: title,
                    subtitle: subtitle,
                    value: name,
                    source: id,
                    sourceID: name
                )
            }
        }
    }

    // MARK: 列举

    static func listEntryNames() -> [String] {
        let store = passwordStorePath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: store, isDirectory: &isDir), isDir.boolValue else { return [] }

        if let fd = ProcessRunner.firstExecutable(named: "fd", extraPaths: ["/opt/homebrew/bin", "/usr/local/bin"]),
           let result = try? ProcessRunner.run(fd, [".", store, "-e", "gpg", "--format", "{}"], wait: true),
           result.status == 0 {
            let names = result.stdout
                .split(whereSeparator: \.isNewline)
                .compactMap { entryName(fromGPGPath: String($0), storePath: store) }
            if !names.isEmpty {
                return stableUnique(names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }) { $0 }
            }
        }

        guard let enumerator = FileManager.default.enumerator(atPath: store) else { return [] }
        var result: [String] = []
        for case let path as String in enumerator where path.hasSuffix(".gpg") {
            if let entry = entryName(fromRelativePath: path) {
                result.append(entry)
            }
        }
        return stableUnique(result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }) { $0 }
    }

    // MARK: 字段（阻塞式解密；调用方经 runBlocking 包装）

    static func fields(for entryName: String) -> [PassField]? {
        guard let content = show(entryName: entryName) else { return nil }
        guard let parsed = parseFields(content: content) else { return nil }

        var fields: [PassField] = []
        if let username = parsed.username {
            fields.append(PassField(title: "Username", value: username))
        }
        fields.append(PassField(title: "Password", value: parsed.password))
        if let otp = otp(entryName: entryName, otpauthLine: parsed.otpauthLine) {
            fields.append(PassField(title: "OTP", value: otp))
        }
        return fields
    }

    /// pass 条目内容 → (密码, 用户名?, otpauth 行?)。纯函数，单测覆盖。
    static func parseFields(content: String) -> (password: String, username: String?, otpauthLine: String?)? {
        let lines = content.split(whereSeparator: \.isNewline).map(String.init)
        guard let password = lines.first, !password.isEmpty else { return nil }
        return (
            password: password,
            username: parseUsername(from: lines),
            otpauthLine: lines.first(where: { $0.contains("otpauth://") })
        )
    }

    private static func parseUsername(from lines: [String]) -> String? {
        for line in lines {
            let lower = line.lowercased()
            if lower.hasPrefix("user") || lower.hasPrefix("login") || lower.hasPrefix("email") {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if !value.isEmpty {
                    return value
                }
            }
        }
        return nil
    }

    private static func show(entryName: String) -> String? {
        let normalized = normalizedEntryName(entryName)
        if let pass = ProcessRunner.firstExecutable(named: "pass", extraPaths: ["/opt/homebrew/bin", "/usr/local/bin"]),
           let result = try? ProcessRunner.run(pass, ["show", normalized]),
           result.status == 0,
           !result.stdout.isEmpty {
            return result.stdout
        }

        // 兜底：直接定位 .gpg 文件用 gpg 解密（免依赖 pass，仍需可用的 gpg）。
        guard let file = resolveGPGFile(for: normalized),
              let gpg = ProcessRunner.firstExecutable(named: "gpg", extraPaths: ["/opt/homebrew/bin", "/usr/local/bin"]) else {
            return nil
        }
        let result = try? ProcessRunner.run(gpg, ["--quiet", "--decrypt", file.path])
        guard result?.status == 0, let stdout = result?.stdout, !stdout.isEmpty else { return nil }
        return stdout
    }

    private static func otp(entryName: String, otpauthLine: String?) -> String? {
        let normalized = normalizedEntryName(entryName)
        if let pass = ProcessRunner.firstExecutable(named: "pass", extraPaths: ["/opt/homebrew/bin", "/usr/local/bin"]),
           let result = try? ProcessRunner.run(pass, ["otp", normalized]),
           result.status == 0 {
            let value = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                return value
            }
        }
        guard let otpauthLine else { return nil }
        return TOTP.generate(from: otpauthLine)
    }

    // MARK: 路径

    static func passwordStorePath() -> String {
        ProcessInfo.processInfo.environment["PASSWORD_STORE_DIR"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".password-store").path
    }

    private static func normalizedEntryName(_ name: String) -> String {
        name.hasSuffix(".gpg") ? String(name.dropLast(4)) : name
    }

    private static func resolveGPGFile(for entryName: String) -> URL? {
        let store = URL(fileURLWithPath: passwordStorePath()).standardizedFileURL
        let direct = store.appendingPathComponent("\(entryName).gpg")
        if FileManager.default.fileExists(atPath: direct.path) {
            return direct
        }

        guard let enumerator = FileManager.default.enumerator(at: store, includingPropertiesForKeys: nil) else { return nil }
        let wanted = "\(entryName).gpg"
        for case let url as URL in enumerator {
            guard let relative = relativePath(for: url.standardizedFileURL.path, storePath: store.path),
                  relative.hasSuffix(".gpg") else { continue }
            if relative == wanted || String(relative.dropLast(4)) == entryName {
                return url
            }
        }
        return nil
    }

    private static func entryName(fromGPGPath path: String, storePath: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(".gpg") else { return nil }

        let absolutePath: String
        if trimmed.hasPrefix("/") {
            absolutePath = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        } else {
            absolutePath = URL(fileURLWithPath: storePath).appendingPathComponent(trimmed).standardizedFileURL.path
        }

        guard let relative = relativePath(for: absolutePath, storePath: storePath) else {
            return entryName(fromRelativePath: trimmed)
        }
        return entryName(fromRelativePath: relative)
    }

    private static func entryName(fromRelativePath path: String) -> String? {
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        guard normalized.hasSuffix(".gpg") else { return nil }
        return String(normalized.dropLast(4))
    }

    private static func relativePath(for path: String, storePath: String) -> String? {
        let store = URL(fileURLWithPath: storePath).standardizedFileURL.path
        let prefix = store.hasSuffix("/") ? store : "\(store)/"
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }
}
