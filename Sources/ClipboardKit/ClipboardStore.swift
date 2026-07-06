import CryptoKit
import Foundation
import SQLite3

// MARK: - 模型

public enum ClipboardItemKind: String, Sendable {
    case text
    case image
    case file
}

/// 列表/搜索用的轻量行（不含 blob，避免每次开面板把全部图片读进内存）。
public struct ClipboardItemSummary: Equatable, Sendable {
    public let id: Int64
    public let kind: ClipboardItemKind
    public let preview: String
    public let copyCount: Int
    public let lastCopiedAt: Date
    public let pinned: Bool
}

/// 粘贴回写用的完整内容，选中时按 id 单独取。
public struct ClipboardItemPayload: Equatable, Sendable {
    public let kind: ClipboardItemKind
    public let text: String?
    public let blob: Data?
}

// MARK: - 存储

/// 剪贴板历史存储（SQLite，WAL；与 LauncherKit.Index 同款「每次操作短连接」策略）。
/// 容量增长三道闸（Maccy 只有条数上限，这里针对 SQLite 体积加码）：
/// 1. 去重 —— 内容 SHA-256 作 UNIQUE 键，重复复制只 bump 次数/时间，不加行；
/// 2. 条数上限 —— 按 last_copied_at 只保留最近 maxItems 条；
/// 3. 非文本 TTL —— image/file 行（blob 是体积大头）超期删除，文本行不受限。
/// trim 尾随 incremental_vacuum 把空页还给文件系统，库文件不会只增不减。
public final class ClipboardStore: Sendable {
    public let databasePath: String

    /// 默认库：~/Library/Application Support/OpenLess/clipboard.sqlite（用户数据，不放 Caches）。
    public convenience init() {
        let supportURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let directory = supportURL.appendingPathComponent("OpenLess", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.init(databasePath: directory.appendingPathComponent("clipboard.sqlite").path)
    }

    public init(databasePath: String) {
        self.databasePath = databasePath
        try? withDatabase { try setupSchema($0) }
    }

    /// 新内容插入；内容重复（同 kind + 同字节）时 bump copy_count/last_copied_at 浮顶。
    public func save(kind: ClipboardItemKind, text: String?, blob: Data?, preview: String, now: Date = Date()) {
        try? withDatabase { db in
            let sql = """
            INSERT INTO history (kind, preview, text, blob, hash, copy_count, last_copied_at)
            VALUES (?, ?, ?, ?, ?, 1, ?)
            ON CONFLICT(hash) DO UPDATE SET
                copy_count = copy_count + 1,
                last_copied_at = excluded.last_copied_at
            """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw SQLiteError.prepare(message: errorMessage(db))
            }
            defer { sqlite3_finalize(statement) }
            bindText(statement, 1, kind.rawValue)
            bindText(statement, 2, preview)
            if let text {
                bindText(statement, 3, text)
            } else {
                sqlite3_bind_null(statement, 3)
            }
            if let blob, !blob.isEmpty {
                bindBlob(statement, 4, blob)
            } else {
                sqlite3_bind_null(statement, 4)
            }
            bindText(statement, 5, Self.contentHash(kind: kind, text: text, blob: blob))
            sqlite3_bind_double(statement, 6, now.timeIntervalSince1970)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw SQLiteError.step(message: errorMessage(db))
            }
        }
    }

    /// 最近条目（置顶在前，其余新→旧），供面板列表与内存过滤。
    public func recentSummaries(limit: Int) -> [ClipboardItemSummary] {
        (try? withDatabase { db in
            let sql = """
            SELECT id, kind, preview, copy_count, last_copied_at, pinned
            FROM history
            ORDER BY pinned DESC, last_copied_at DESC, id DESC
            LIMIT ?
            """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw SQLiteError.prepare(message: errorMessage(db))
            }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, sqlite3_int64(max(0, limit)))

            var items: [ClipboardItemSummary] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                // 未知 kind（版本降级残留）跳过，不映射到任何可粘贴动作。
                guard let kind = ClipboardItemKind(rawValue: columnText(statement, 1)) else { continue }
                items.append(ClipboardItemSummary(
                    id: sqlite3_column_int64(statement, 0),
                    kind: kind,
                    preview: columnText(statement, 2),
                    copyCount: Int(sqlite3_column_int64(statement, 3)),
                    lastCopiedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4)),
                    pinned: sqlite3_column_int64(statement, 5) != 0
                ))
            }
            return items
        }) ?? []
    }

    /// 置顶开关；置顶条目豁免条数上限与非文本 TTL（Maccy 的 pin 同款语义）。
    /// 返回切换后的状态；id 不存在返回 nil。
    public func togglePin(id: Int64) -> Bool? {
        (try? withDatabase { db -> Bool? in
            let updateSQL = "UPDATE history SET pinned = 1 - pinned WHERE id = ?"
            var update: OpaquePointer?
            guard sqlite3_prepare_v2(db, updateSQL, -1, &update, nil) == SQLITE_OK else {
                throw SQLiteError.prepare(message: errorMessage(db))
            }
            defer { sqlite3_finalize(update) }
            sqlite3_bind_int64(update, 1, id)
            guard sqlite3_step(update) == SQLITE_DONE else {
                throw SQLiteError.step(message: errorMessage(db))
            }
            guard sqlite3_changes(db) > 0 else { return nil }

            let querySQL = "SELECT pinned FROM history WHERE id = ?"
            var query: OpaquePointer?
            guard sqlite3_prepare_v2(db, querySQL, -1, &query, nil) == SQLITE_OK else {
                throw SQLiteError.prepare(message: errorMessage(db))
            }
            defer { sqlite3_finalize(query) }
            sqlite3_bind_int64(query, 1, id)
            guard sqlite3_step(query) == SQLITE_ROW else { return nil }
            return sqlite3_column_int64(query, 0) != 0
        }) ?? nil
    }

    /// 选中粘贴时取完整内容（含 blob）。
    public func payload(id: Int64) -> ClipboardItemPayload? {
        (try? withDatabase { db -> ClipboardItemPayload? in
            let sql = "SELECT kind, text, blob FROM history WHERE id = ? LIMIT 1"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw SQLiteError.prepare(message: errorMessage(db))
            }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, id)
            guard sqlite3_step(statement) == SQLITE_ROW,
                  let kind = ClipboardItemKind(rawValue: columnText(statement, 0)) else { return nil }
            let text = sqlite3_column_type(statement, 1) == SQLITE_NULL ? nil : columnText(statement, 1)
            var blob: Data?
            if sqlite3_column_type(statement, 2) != SQLITE_NULL, let bytes = sqlite3_column_blob(statement, 2) {
                blob = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 2)))
            }
            return ClipboardItemPayload(kind: kind, text: text, blob: blob)
        }) ?? nil
    }

    /// 删除单条（隐私操作，即时生效并归还空页——图片条目可达数 MB）。
    public func delete(id: Int64) {
        try? withDatabase { db in
            let sql = "DELETE FROM history WHERE id = ?"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw SQLiteError.prepare(message: errorMessage(db))
            }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, id)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw SQLiteError.step(message: errorMessage(db))
            }
            try exec("PRAGMA incremental_vacuum", db)
        }
    }

    /// 清空未置顶条目（Maccy「Clear」语义：置顶保留，视作用户刻意收藏）。
    public func clearUnpinned() {
        try? withDatabase { db in
            try exec("DELETE FROM history WHERE pinned = 0", db)
            try exec("PRAGMA incremental_vacuum", db)
        }
    }

    /// 容量闸门：非文本超期删除 + 条数截断 + 空页归还。每次捕获后调用（都是索引命中的小操作）。
    /// 置顶条目豁免两道闸（也不占条数配额）。
    public func trim(maxItems: Int, nonTextTTL: TimeInterval, now: Date = Date()) {
        try? withDatabase { db in
            let expireSQL = "DELETE FROM history WHERE kind != 'text' AND pinned = 0 AND last_copied_at < ?"
            var expire: OpaquePointer?
            guard sqlite3_prepare_v2(db, expireSQL, -1, &expire, nil) == SQLITE_OK else {
                throw SQLiteError.prepare(message: errorMessage(db))
            }
            defer { sqlite3_finalize(expire) }
            sqlite3_bind_double(expire, 1, now.timeIntervalSince1970 - nonTextTTL)
            guard sqlite3_step(expire) == SQLITE_DONE else {
                throw SQLiteError.step(message: errorMessage(db))
            }

            let overflowSQL = """
            DELETE FROM history WHERE pinned = 0 AND id NOT IN (
                SELECT id FROM history WHERE pinned = 0 ORDER BY last_copied_at DESC, id DESC LIMIT ?
            )
            """
            var overflow: OpaquePointer?
            guard sqlite3_prepare_v2(db, overflowSQL, -1, &overflow, nil) == SQLITE_OK else {
                throw SQLiteError.prepare(message: errorMessage(db))
            }
            defer { sqlite3_finalize(overflow) }
            sqlite3_bind_int64(overflow, 1, sqlite3_int64(max(0, maxItems)))
            guard sqlite3_step(overflow) == SQLITE_DONE else {
                throw SQLiteError.step(message: errorMessage(db))
            }

            // auto_vacuum=INCREMENTAL 下把 freelist 页真正还给文件系统（无空页时是 no-op）。
            try exec("PRAGMA incremental_vacuum", db)
        }
    }

    // MARK: SQLite plumbing

    /// kind 参与哈希：同字节不同类型（如路径文本 vs 文件条目）不互相吞并。
    private static func contentHash(kind: ClipboardItemKind, text: String?, blob: Data?) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(kind.rawValue.utf8))
        hasher.update(data: Data([0x1F]))
        if let text { hasher.update(data: Data(text.utf8)) }
        if let blob { hasher.update(data: blob) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func setupSchema(_ db: OpaquePointer?) throws {
        // auto_vacuum/journal_mode 写进 db header/文件，建表前设置一次即可；
        // synchronous 是连接级属性，放 withDatabase 对每个短连接生效。
        try exec("PRAGMA auto_vacuum = INCREMENTAL", db)
        try exec("PRAGMA journal_mode = WAL", db)
        try exec("""
        CREATE TABLE IF NOT EXISTS history (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            kind TEXT NOT NULL,
            preview TEXT NOT NULL,
            text TEXT,
            blob BLOB,
            hash TEXT NOT NULL UNIQUE,
            copy_count INTEGER NOT NULL DEFAULT 1,
            last_copied_at REAL NOT NULL,
            pinned INTEGER NOT NULL DEFAULT 0
        )
        """, db)
        // 无 pinned 列的旧库升级；列已存在时报 duplicate column，忽略即可。
        try? exec("ALTER TABLE history ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0", db)
        try exec("CREATE INDEX IF NOT EXISTS idx_history_recent ON history(last_copied_at DESC)", db)
    }

    private func withDatabase<T>(_ body: (OpaquePointer?) throws -> T) throws -> T {
        var db: OpaquePointer?
        guard sqlite3_open(databasePath, &db) == SQLITE_OK else {
            let message = db.map(errorMessage) ?? "Unable to open SQLite database"
            sqlite3_close(db)
            throw SQLiteError.open(message: message)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)
        // WAL 下 NORMAL 足够安全（掉电不损坏，最多丢最后一笔）；FULL 每次提交双 fsync。
        try? exec("PRAGMA synchronous = NORMAL", db)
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
        // 显式字节长度：-1 按 C 字符串在首个内嵌 \0 处截断，而 contentHash 是对全文算的，
        // 截断会造成「同显示不去重 / 粘贴丢内容」（终端复制的文本可能含 \0）。
        sqlite3_bind_text(statement, index, value, Int32(value.utf8.count),
                          unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }

    private func bindBlob(_ statement: OpaquePointer?, _ index: Int32, _ value: Data) {
        value.withUnsafeBytes { buffer in
            _ = sqlite3_bind_blob(statement, index, buffer.baseAddress, Int32(buffer.count),
                                  unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
    }

    private func columnText(_ statement: OpaquePointer?, _ index: Int32) -> String {
        // 按 column_bytes 读全长（须在 column_text 之后调用），保留内嵌 \0。
        guard let raw = sqlite3_column_text(statement, index) else { return "" }
        let count = Int(sqlite3_column_bytes(statement, index))
        let buffer = UnsafeBufferPointer(start: UnsafeRawPointer(raw).assumingMemoryBound(to: UInt8.self), count: count)
        return String(decoding: buffer, as: UTF8.self)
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
