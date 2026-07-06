import Foundation
import SQLite3

/// 候选持久索引 + 使用记录（SQLite，WAL）。刷新用 generation 事务：
/// 增/改/删原子同步，刷新失败时上一代缓存仍可用。路径可注入（单测用临时库）。
/// 连接策略：每次操作短连接（简单、无跨线程句柄），schema 只在 init 建一次。
final class Index: Sendable {
    let databasePath: String

    /// 默认库：~/Library/Caches/OpenLess/candidates.sqlite
    convenience init() {
        let cachesURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let directory = cachesURL.appendingPathComponent("OpenLess", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.init(databasePath: directory.appendingPathComponent("candidates.sqlite").path)
    }

    init(databasePath: String) {
        self.databasePath = databasePath
        try? withDatabase { try setupSchema($0) }
    }

    // MARK: 候选

    func loadCandidates() -> [Candidate] {
        (try? withDatabase { db in
            let sql = """
            SELECT kind, title, subtitle, value, source, source_id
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

            var items: [Candidate] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                // 未知 kind（旧版本残留/降级场景）直接跳过，不映射到任何可执行动作。
                guard let kind = CandidateKind(rawValue: columnText(statement, 0)) else { continue }
                items.append(Candidate(
                    kind: kind,
                    title: columnText(statement, 1),
                    subtitle: columnText(statement, 2),
                    value: columnText(statement, 3),
                    source: columnText(statement, 4),
                    sourceID: columnText(statement, 5)
                ))
            }
            return items
        }) ?? []
    }

    func isExpired(cacheDuration: TimeInterval, now: Date = Date()) -> Bool {
        guard let lastRefresh = metadataValue(for: "last_full_refresh").flatMap(TimeInterval.init) else {
            return true
        }
        return now.timeIntervalSince1970 - lastRefresh >= cacheDuration
    }

    func replaceAll(with candidates: [Candidate], now: Date = Date()) {
        guard !candidates.isEmpty else { return }
        try? withDatabase { db in
            // generation 用同一连接查询，避免一次操作内嵌套开第二个连接。
            let generation = (try metadataValue(for: "generation", db: db).flatMap(Int.init) ?? 0) + 1
            let timestamp = Int(now.timeIntervalSince1970)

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

                for candidate in candidates {
                    sqlite3_reset(upsert)
                    sqlite3_clear_bindings(upsert)
                    bindText(upsert, 1, candidate.kind.rawValue)
                    bindText(upsert, 2, candidate.title)
                    bindText(upsert, 3, candidate.subtitle)
                    bindText(upsert, 4, candidate.value)
                    bindText(upsert, 5, candidate.searchText)
                    bindText(upsert, 6, candidate.source)
                    bindText(upsert, 7, candidate.sourceID)
                    sqlite3_bind_int64(upsert, 8, sqlite3_int64(generation))
                    sqlite3_bind_int64(upsert, 9, sqlite3_int64(timestamp))
                    guard sqlite3_step(upsert) == SQLITE_DONE else {
                        throw SQLiteError.step(message: errorMessage(db))
                    }
                }

                try exec("DELETE FROM candidates WHERE generation < \(generation)", db)
                try setMetadataValue(String(generation), for: "generation", db: db)
                try setMetadataValue(String(timestamp), for: "last_full_refresh", db: db)
                try exec("COMMIT", db)
            } catch {
                try? exec("ROLLBACK", db)
                throw error
            }
        }
    }

    // MARK: 使用记录（frecency）

    func recordUse(source: String, sourceID: String, now: Date = Date()) {
        try? withDatabase { db in
            let sql = """
            INSERT INTO usage (source, source_id, count, last_used) VALUES (?, ?, 1, ?)
            ON CONFLICT(source, source_id) DO UPDATE SET
                count = count + 1,
                last_used = excluded.last_used
            """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw SQLiteError.prepare(message: errorMessage(db))
            }
            defer { sqlite3_finalize(statement) }
            bindText(statement, 1, source)
            bindText(statement, 2, sourceID)
            sqlite3_bind_int64(statement, 3, sqlite3_int64(Int(now.timeIntervalSince1970)))
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw SQLiteError.step(message: errorMessage(db))
            }
        }
    }

    /// usageKey → frecency 加成，query 时查表。
    func usageBoosts(now: Date = Date()) -> [String: Double] {
        (try? withDatabase { db in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT source, source_id, count, last_used FROM usage", -1, &statement, nil) == SQLITE_OK else {
                throw SQLiteError.prepare(message: errorMessage(db))
            }
            defer { sqlite3_finalize(statement) }

            var boosts: [String: Double] = [:]
            while sqlite3_step(statement) == SQLITE_ROW {
                let key = "\(columnText(statement, 0))\u{1f}\(columnText(statement, 1))"
                let count = Int(sqlite3_column_int64(statement, 2))
                let lastUsed = Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 3)))
                boosts[key] = Frecency.boost(count: count, lastUsed: lastUsed, now: now)
            }
            return boosts
        }) ?? [:]
    }

    // MARK: SQLite plumbing

    private func metadataValue(for key: String) -> String? {
        try? withDatabase { db in
            try metadataValue(for: key, db: db)
        }
    }

    private func metadataValue(for key: String, db: OpaquePointer?) throws -> String? {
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
        try exec("""
        CREATE TABLE IF NOT EXISTS usage (
            source TEXT NOT NULL,
            source_id TEXT NOT NULL,
            count INTEGER NOT NULL,
            last_used INTEGER NOT NULL,
            PRIMARY KEY(source, source_id)
        )
        """, db)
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
