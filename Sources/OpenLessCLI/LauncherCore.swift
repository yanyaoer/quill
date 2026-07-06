import AppKit
import CryptoKit
import Foundation
import SQLite3

// MARK: - Launcher 数据层（迁移自 WayLauncher）
// 候选源：Apps / Shortcuts / pass 密码库（内置 TOTP 兜底）/ Chrome (debug) 特殊项。
// 外部命令（shortcuts / fd / pass / gpg）可用时优先，缺失时全部有进程内 fallback。
// 候选持久化在 SQLite（Caches/OpenLess/candidates.sqlite），launch 先读缓存、过期后台刷新。

enum LauncherKind: String, Sendable {
    case app
    case shortcut
    case pass
    case special
    case shell
}

struct LauncherItem: Equatable, Sendable {
    let title: String
    let subtitle: String
    let kind: LauncherKind
    let value: String

    var searchText: String {
        "\(title) \(subtitle) \(value)".lowercased()
    }
}

struct PassField: Sendable {
    let title: String
    let value: String
}

enum LauncherShell {
    @discardableResult
    static func run(
        _ executable: String,
        _ arguments: [String] = [],
        environment: [String: String]? = nil,
        wait: Bool = true
    ) throws -> (stdout: String, stderr: String, status: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }

        let out = wait ? Pipe() : nil
        let err = wait ? Pipe() : nil
        process.standardOutput = out
        process.standardError = err

        try process.run()
        guard wait else {
            return ("", "", 0)
        }

        process.waitUntilExit()
        let stdout = out.flatMap { String(data: $0.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) } ?? ""
        let stderr = err.flatMap { String(data: $0.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) } ?? ""
        return (stdout, stderr, process.terminationStatus)
    }

    static func commandExists(_ path: String) -> Bool {
        FileManager.default.isExecutableFile(atPath: path)
    }

    static func firstExecutable(named name: String, extraPaths: [String] = []) -> String? {
        let envPath = ProcessInfo.processInfo.environment["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let paths = extraPaths + envPath.split(separator: ":").map(String.init)
        for dir in paths {
            let path = URL(fileURLWithPath: dir).appendingPathComponent(name).path
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }
}

enum AppCatalog {
    static let appDirectories: [String] = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            "/Applications",
            "\(home)/Applications",
            "/Applications/Utilities",
            "/System/Applications",
            "/System/Applications/Utilities",
            "/System/Library/CoreServices/Applications"
        ]
    }()

    static func listAppNames() -> [String] {
        let fileManager = FileManager.default
        var names: [String] = []
        for dir in appDirectories {
            guard let entries = try? fileManager.contentsOfDirectory(atPath: dir) else { continue }
            for entry in entries where entry.hasSuffix(".app") {
                names.append(entry)
            }
        }
        return stableUnique(names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending })
    }

    static func appURL(named appNameOrBundle: String) -> URL? {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: appNameOrBundle) {
            return URL(fileURLWithPath: appNameOrBundle)
        }

        let bundleName = appNameOrBundle.hasSuffix(".app") ? appNameOrBundle : "\(appNameOrBundle).app"
        for dir in appDirectories {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(bundleName)
            if fileManager.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    static func launchApp(named appNameOrBundle: String, completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard let url = appURL(named: appNameOrBundle) else {
            Task { @MainActor in completion(false) }
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
            Task { @MainActor in completion(error == nil) }
        }
    }

    private static func stableUnique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for value in values where seen.insert(value).inserted {
            result.append(value)
        }
        return result
    }
}

enum ShortcutsModule {
    static func listShortcutNames() -> [String] {
        if LauncherShell.commandExists("/usr/bin/shortcuts"),
           let result = try? LauncherShell.run("/usr/bin/shortcuts", ["list"]),
           result.status == 0 {
            let names = result.stdout.split(whereSeparator: \.isNewline).map(String.init)
            if !names.isEmpty {
                return names
            }
        }

        // Fallback：Shortcuts Events AppleScript（需要 NSAppleEventsUsageDescription + 自动化授权）。
        return appleScriptListShortcutNames()
    }

    static func runShortcut(named name: String, completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        if LauncherShell.commandExists("/usr/bin/shortcuts"),
           launchAndProbe("/usr/bin/shortcuts", ["run", name]) {
            Task { @MainActor in completion(true) }
            return
        }

        let script = """
        tell application "Shortcuts Events"
            run shortcut named "\(appleScriptEscaped(name))"
        end tell
        """
        DispatchQueue.global(qos: .userInitiated).async {
            let success = executeAppleScript(script) != nil
            Task { @MainActor in completion(success) }
        }
    }

    private static func launchAndProbe(_ executable: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return false
        }

        Thread.sleep(forTimeInterval: 0.15)
        if process.isRunning {
            return true
        }
        return process.terminationStatus == 0
    }

    private static func appleScriptListShortcutNames() -> [String] {
        let script = """
        tell application "Shortcuts Events"
            get name of every shortcut
        end tell
        """
        guard let descriptor = executeAppleScript(script) else { return [] }
        if descriptor.numberOfItems > 0 {
            return (1...descriptor.numberOfItems).compactMap { descriptor.atIndex($0)?.stringValue }
        }
        return descriptor.stringValue?
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty } ?? []
    }

    private static func executeAppleScript(_ source: String) -> NSAppleEventDescriptor? {
        var error: NSDictionary?
        let script = NSAppleScript(source: source)
        let descriptor = script?.executeAndReturnError(&error)
        return error == nil ? descriptor : nil
    }

    private static func appleScriptEscaped(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}

enum PasswordStoreModule {
    static func listEntryNames() -> [String] {
        let store = passwordStorePath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: store, isDirectory: &isDir), isDir.boolValue else { return [] }

        if let fd = LauncherShell.firstExecutable(named: "fd", extraPaths: ["/opt/homebrew/bin", "/usr/local/bin"]),
           let result = try? LauncherShell.run(fd, [".", store, "-e", "gpg", "--format", "{}"], wait: true),
           result.status == 0 {
            let names = result.stdout
                .split(whereSeparator: \.isNewline)
                .compactMap { entryName(fromGPGPath: String($0), storePath: store) }
            if !names.isEmpty {
                return stableUnique(names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending })
            }
        }

        // Fallback：FileManager 枚举 .gpg 文件。
        guard let enumerator = FileManager.default.enumerator(atPath: store) else { return [] }
        var result: [String] = []
        for case let path as String in enumerator where path.hasSuffix(".gpg") {
            if let entry = entryName(fromRelativePath: path) {
                result.append(entry)
            }
        }
        return stableUnique(result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending })
    }

    static func fields(for entryName: String) -> [PassField]? {
        guard let content = show(entryName: entryName) else { return nil }
        let lines = content.split(whereSeparator: \.isNewline).map(String.init)
        guard let password = lines.first, !password.isEmpty else { return nil }

        var fields: [PassField] = []
        if let username = parseUsername(from: lines) {
            fields.append(PassField(title: "Username", value: username))
        }
        fields.append(PassField(title: "Password", value: password))

        if let otp = otp(entryName: entryName, content: content) {
            fields.append(PassField(title: "OTP", value: otp))
        }
        return fields
    }

    private static func show(entryName: String) -> String? {
        let normalized = normalizedEntryName(entryName)
        if let pass = LauncherShell.firstExecutable(named: "pass", extraPaths: ["/opt/homebrew/bin", "/usr/local/bin"]),
           let result = try? LauncherShell.run(pass, ["show", normalized]),
           result.status == 0,
           !result.stdout.isEmpty {
            return result.stdout
        }

        // Fallback：直接定位 .gpg 文件用 gpg 解密（免依赖 pass，仍需可用的 gpg）。
        guard let file = resolveGPGFile(for: normalized),
              let gpg = LauncherShell.firstExecutable(named: "gpg", extraPaths: ["/opt/homebrew/bin", "/usr/local/bin"]) else {
            return nil
        }
        let result = try? LauncherShell.run(gpg, ["--quiet", "--decrypt", file.path])
        guard result?.status == 0, let stdout = result?.stdout, !stdout.isEmpty else { return nil }
        return stdout
    }

    private static func otp(entryName: String, content: String) -> String? {
        let normalized = normalizedEntryName(entryName)
        if let pass = LauncherShell.firstExecutable(named: "pass", extraPaths: ["/opt/homebrew/bin", "/usr/local/bin"]),
           let result = try? LauncherShell.run(pass, ["otp", normalized]),
           result.status == 0 {
            let value = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                return value
            }
        }

        // Fallback：解析 otpauth:// 行进程内生成 TOTP。
        guard let otpauth = content.split(whereSeparator: \.isNewline).map(String.init).first(where: { $0.contains("otpauth://") }) else {
            return nil
        }
        return TOTP.generate(from: otpauth)
    }

    private static func passwordStorePath() -> String {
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

    private static func stableUnique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for value in values where seen.insert(value).inserted {
            result.append(value)
        }
        return result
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
}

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

    private static func base32Decode(_ input: String) -> Data? {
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

struct CandidateRecord: Sendable {
    let kind: LauncherKind
    let title: String
    let subtitle: String
    let value: String
    let source: String
    let sourceID: String

    var searchText: String {
        "\(title) \(subtitle) \(value)".lowercased()
    }

    var item: LauncherItem {
        LauncherItem(title: title, subtitle: subtitle, kind: kind, value: value)
    }
}

enum CandidateRefresher {
    static func buildRecords() -> [CandidateRecord] {
        var records: [CandidateRecord] = []
        records.append(contentsOf: appRecords())
        records.append(specialChromeDebugRecord())
        records.append(contentsOf: shortcutRecords())
        records.append(contentsOf: passRecords())
        return stableUnique(records)
    }

    private static func appRecords() -> [CandidateRecord] {
        AppCatalog.listAppNames().map { appName in
            CandidateRecord(
                kind: .app,
                title: String(appName.dropLast(4)),
                subtitle: "App",
                value: appName,
                source: "app",
                sourceID: appName
            )
        }
    }

    private static func specialChromeDebugRecord() -> CandidateRecord {
        CandidateRecord(
            kind: .special,
            title: "Chrome (debug)",
            subtitle: "Special",
            value: "Chrome (debug)",
            source: "special",
            sourceID: "chrome-debug"
        )
    }

    private static func shortcutRecords() -> [CandidateRecord] {
        ShortcutsModule.listShortcutNames().map { name in
            CandidateRecord(
                kind: .shortcut,
                title: name,
                subtitle: "Shortcut",
                value: name,
                source: "shortcut",
                sourceID: name
            )
        }
    }

    private static func passRecords() -> [CandidateRecord] {
        PasswordStoreModule.listEntryNames().map { name in
            let title = URL(fileURLWithPath: name).lastPathComponent
            let subtitle = name.contains("/") ? "Pass • \(name)" : "Pass"
            return CandidateRecord(
                kind: .pass,
                title: title,
                subtitle: subtitle,
                value: name,
                source: "pass",
                sourceID: name
            )
        }
    }

    private static func stableUnique(_ records: [CandidateRecord]) -> [CandidateRecord] {
        var seen = Set<String>()
        var result: [CandidateRecord] = []
        for record in records {
            let key = "\(record.source)\u{1f}\(record.sourceID)"
            if seen.insert(key).inserted {
                result.append(record)
            }
        }
        return result
    }
}

/// 候选持久索引（SQLite）。刷新用 generation 事务：增/改/删原子同步，
/// 刷新失败时上一代缓存仍可用。
struct CandidateStore: Sendable {
    let databasePath: String

    init() {
        let cachesURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let directory = cachesURL.appendingPathComponent("OpenLess", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databasePath = directory.appendingPathComponent("candidates.sqlite").path
    }

    func loadCandidates() -> [LauncherItem] {
        do {
            return try withDatabase { db in
                try setupSchema(db)
                let sql = """
                SELECT kind, title, subtitle, value
                FROM candidates
                ORDER BY CASE source
                    WHEN 'app' THEN 0
                    WHEN 'special' THEN 1
                    WHEN 'shortcut' THEN 2
                    WHEN 'pass' THEN 3
                    ELSE 9
                END, lower(title), lower(value)
                """
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                    throw SQLiteError.prepare(message: errorMessage(db))
                }
                defer { sqlite3_finalize(statement) }

                var items: [LauncherItem] = []
                while sqlite3_step(statement) == SQLITE_ROW {
                    let kind = LauncherKind(rawValue: columnText(statement, 0)) ?? .shell
                    items.append(LauncherItem(
                        title: columnText(statement, 1),
                        subtitle: columnText(statement, 2),
                        kind: kind,
                        value: columnText(statement, 3)
                    ))
                }
                return items
            }
        } catch {
            return []
        }
    }

    func isExpired(cacheDuration: TimeInterval) -> Bool {
        guard let lastRefresh = metadataValue(for: "last_full_refresh").flatMap(TimeInterval.init) else {
            return true
        }
        return Date().timeIntervalSince1970 - lastRefresh >= cacheDuration
    }

    func replaceAll(with records: [CandidateRecord]) {
        guard !records.isEmpty else { return }
        try? withDatabase { db in
            try setupSchema(db)
            let generation = (metadataValue(for: "generation").flatMap(Int.init) ?? 0) + 1
            let now = Int(Date().timeIntervalSince1970)

            try exec("BEGIN IMMEDIATE", db)
            do {
                let upsertSQL = """
                INSERT INTO candidates (
                    kind, title, subtitle, value, search_text, source, source_id, generation, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(source, source_id) DO UPDATE SET
                    kind = excluded.kind,
                    title = excluded.title,
                    subtitle = excluded.subtitle,
                    value = excluded.value,
                    search_text = excluded.search_text,
                    generation = excluded.generation,
                    updated_at = excluded.updated_at
                """
                var upsert: OpaquePointer?
                guard sqlite3_prepare_v2(db, upsertSQL, -1, &upsert, nil) == SQLITE_OK else {
                    throw SQLiteError.prepare(message: errorMessage(db))
                }
                defer { sqlite3_finalize(upsert) }

                for record in records {
                    sqlite3_reset(upsert)
                    sqlite3_clear_bindings(upsert)
                    bindText(upsert, 1, record.kind.rawValue)
                    bindText(upsert, 2, record.title)
                    bindText(upsert, 3, record.subtitle)
                    bindText(upsert, 4, record.value)
                    bindText(upsert, 5, record.searchText)
                    bindText(upsert, 6, record.source)
                    bindText(upsert, 7, record.sourceID)
                    sqlite3_bind_int64(upsert, 8, sqlite3_int64(generation))
                    sqlite3_bind_int64(upsert, 9, sqlite3_int64(now))
                    guard sqlite3_step(upsert) == SQLITE_DONE else {
                        throw SQLiteError.step(message: errorMessage(db))
                    }
                }

                try exec("DELETE FROM candidates WHERE generation < \(generation)", db)
                try setMetadataValue(String(generation), for: "generation", db: db)
                try setMetadataValue(String(now), for: "last_full_refresh", db: db)
                try exec("COMMIT", db)
            } catch {
                try? exec("ROLLBACK", db)
                throw error
            }
        }
    }

    private func metadataValue(for key: String) -> String? {
        try? withDatabase { db in
            try setupSchema(db)
            let sql = "SELECT value FROM metadata WHERE key = ? LIMIT 1"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw SQLiteError.prepare(message: errorMessage(db))
            }
            defer { sqlite3_finalize(statement) }
            bindText(statement, 1, key)
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return columnText(statement, 0)
        }
    }

    private func setMetadataValue(_ value: String, for key: String, db: OpaquePointer?) throws {
        let sql = """
        INSERT INTO metadata (key, value) VALUES (?, ?)
        ON CONFLICT(key) DO UPDATE SET value = excluded.value
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteError.prepare(message: errorMessage(db))
        }
        defer { sqlite3_finalize(statement) }
        bindText(statement, 1, key)
        bindText(statement, 2, value)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SQLiteError.step(message: errorMessage(db))
        }
    }

    private func setupSchema(_ db: OpaquePointer?) throws {
        try exec("PRAGMA journal_mode = WAL", db)
        try exec("PRAGMA synchronous = NORMAL", db)
        try exec("PRAGMA busy_timeout = 1000", db)
        try exec("""
        CREATE TABLE IF NOT EXISTS metadata (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        )
        """, db)
        try exec("""
        CREATE TABLE IF NOT EXISTS candidates (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            kind TEXT NOT NULL,
            title TEXT NOT NULL,
            subtitle TEXT NOT NULL,
            value TEXT NOT NULL,
            search_text TEXT NOT NULL,
            source TEXT NOT NULL,
            source_id TEXT NOT NULL,
            generation INTEGER NOT NULL,
            updated_at INTEGER NOT NULL,
            UNIQUE(source, source_id)
        )
        """, db)
        try exec("CREATE INDEX IF NOT EXISTS idx_candidates_source_generation ON candidates(source, generation)", db)
        try exec("CREATE INDEX IF NOT EXISTS idx_candidates_sort ON candidates(source, title, value)", db)
    }

    private func withDatabase<T>(_ body: (OpaquePointer?) throws -> T) throws -> T {
        var db: OpaquePointer?
        guard sqlite3_open(databasePath, &db) == SQLITE_OK else {
            let message = db.map(errorMessage) ?? "Unable to open SQLite database"
            sqlite3_close(db)
            throw SQLiteError.open(message: message)
        }
        defer { sqlite3_close(db) }
        return try body(db)
    }

    private func exec(_ sql: String, _ db: OpaquePointer?) throws {
        var error: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &error) != SQLITE_OK {
            let message = error.map { String(cString: $0) } ?? errorMessage(db)
            sqlite3_free(error)
            throw SQLiteError.exec(message: message)
        }
    }

    private func bindText(_ statement: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(statement, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }

    private func columnText(_ statement: OpaquePointer?, _ index: Int32) -> String {
        guard let raw = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: UnsafeRawPointer(raw).assumingMemoryBound(to: CChar.self))
    }

    private func errorMessage(_ db: OpaquePointer?) -> String {
        guard let message = sqlite3_errmsg(db) else { return "Unknown SQLite error" }
        return String(cString: message)
    }

    private enum SQLiteError: Error {
        case open(message: String)
        case prepare(message: String)
        case step(message: String)
        case exec(message: String)
    }
}

struct CandidateProvider: Sendable {
    private let store = CandidateStore()
    private let cacheDuration: TimeInterval = 7200

    func loadCachedCandidates() -> [LauncherItem] {
        store.loadCandidates()
    }

    func shouldRefresh(cachedItems: [LauncherItem]) -> Bool {
        cachedItems.isEmpty || store.isExpired(cacheDuration: cacheDuration)
    }

    func refreshCandidates() -> [LauncherItem] {
        let records = CandidateRefresher.buildRecords()
        store.replaceAll(with: records)
        return records.map(\.item)
    }
}
