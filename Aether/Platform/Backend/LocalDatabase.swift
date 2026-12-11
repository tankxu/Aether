import Foundation
import SQLite3

// 小应用后端的本地存储：env.DB（D1）和 env.KV 在手机上都落到 SQLite。
// 返回值按 Cloudflare D1 的格式组织，后端代码不用改就能部署到 Cloudflare。

nonisolated(unsafe) private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 一个 SQLite 文件。所有操作在自己的串行队列上执行
nonisolated final class SQLiteDatabase: @unchecked Sendable {
    private var db: OpaquePointer?
    private let queue: DispatchQueue
    let path: String

    init(path: String) throws {
        self.path = path
        queue = DispatchQueue(label: "aether.sqlite.\(URL(fileURLWithPath: path).lastPathComponent)")
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开数据库"
            sqlite3_close(db)
            throw CapabilityError(message)
        }
        sqlite3_busy_timeout(db, 3000)
        _ = try? execSync("PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;")
    }

    deinit {
        sqlite3_close_v2(db)
    }

    /// 在数据库队列上执行（不占主线程）。闭包只在队列上跑一次，结果原样带回调用方
    func run<T>(_ body: @escaping (SQLiteDatabase) throws -> T) async throws -> T {
        let work = Unchecked(body)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Unchecked<T>, Error>) in
            queue.async {
                continuation.resume(with: Result { Unchecked(try work.value(self)) })
            }
        }.value
    }

    // MARK: - 以下只在队列上调用

    struct Rows {
        var columns: [String] = []
        var rows: [[Any]] = []
        var changes = 0
        var lastRowID: Int64 = 0
    }

    private var error: CapabilityError { CapabilityError(String(cString: sqlite3_errmsg(db))) }

    /// 执行多条语句（迁移、exec）
    @discardableResult
    func execSync(_ sql: String) throws -> Int {
        var count = 0
        var rest = sql
        while !rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var stmt: OpaquePointer?
            var tail: UnsafePointer<CChar>?
            let consumed: Int = try rest.withCString { base in
                guard sqlite3_prepare_v2(db, base, -1, &stmt, &tail) == SQLITE_OK else { throw error }
                return tail.map { $0 - base } ?? strlen(base)
            }
            rest = String(rest.utf8.dropFirst(consumed)) ?? ""
            guard let stmt else { continue }   // 只有注释或空白
            defer { sqlite3_finalize(stmt) }
            var rc = sqlite3_step(stmt)
            while rc == SQLITE_ROW { rc = sqlite3_step(stmt) }
            guard rc == SQLITE_DONE else { throw error }
            count += 1
        }
        return count
    }

    /// 执行一条语句（多条时只执行第一条，和 D1 的 prepare 一样）
    func querySync(_ sql: String, _ params: [Any]) throws -> Rows {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw error }
        defer { sqlite3_finalize(stmt) }
        let expected = Int(sqlite3_bind_parameter_count(stmt))
        guard params.count <= expected else {
            throw CapabilityError("D1_ERROR: Wrong number of parameter bindings for SQL query.")
        }
        for (i, value) in params.enumerated() {
            let index = Int32(i + 1)
            switch value {
            case is NSNull: sqlite3_bind_null(stmt, index)
            case let n as NSNumber:
                if CFGetTypeID(n) == CFBooleanGetTypeID() {
                    sqlite3_bind_int64(stmt, index, n.boolValue ? 1 : 0)
                } else if CFNumberIsFloatType(n), n.doubleValue != n.doubleValue.rounded() || abs(n.doubleValue) > 9e15 {
                    sqlite3_bind_double(stmt, index, n.doubleValue)
                } else {
                    sqlite3_bind_int64(stmt, index, n.int64Value)
                }
            case let s as String: sqlite3_bind_text(stmt, index, s, -1, SQLITE_TRANSIENT)
            case let d as Data:
                _ = d.withUnsafeBytes { sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32(d.count), SQLITE_TRANSIENT) }
            default:
                throw CapabilityError("D1_TYPE_ERROR: Type '\(type(of: value))' not supported for value '\(value)'")
            }
        }
        var result = Rows()
        let columnCount = sqlite3_column_count(stmt)
        result.columns = (0..<columnCount).map { String(cString: sqlite3_column_name(stmt, $0)) }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw error }
            result.rows.append((0..<columnCount).map { column in
                switch sqlite3_column_type(stmt, column) {
                case SQLITE_INTEGER: NSNumber(value: sqlite3_column_int64(stmt, column))
                case SQLITE_FLOAT: NSNumber(value: sqlite3_column_double(stmt, column))
                case SQLITE_TEXT: String(cString: sqlite3_column_text(stmt, column))
                case SQLITE_BLOB:
                    Data(bytes: sqlite3_column_blob(stmt, column), count: Int(sqlite3_column_bytes(stmt, column)))
                default: NSNull()
                }
            })
        }
        result.changes = Int(sqlite3_changes(db))
        result.lastRowID = sqlite3_last_insert_rowid(db)
        return result
    }

    func transactionSync<T>(_ body: () throws -> T) throws -> T {
        try execSync("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execSync("COMMIT")
            return value
        } catch {
            _ = try? execSync("ROLLBACK")
            throw error
        }
    }

    var sizeSync: Int {
        (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
    }
}

/// 在队列之间传递非 Sendable 的值（只有一方在用）
nonisolated struct Unchecked<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

// MARK: - D1

/// env.<binding>：一个 D1 数据库
nonisolated enum LocalD1 {
    /// D1 的 meta 字段
    static func meta(_ rows: SQLiteDatabase.Rows, readonly: Bool, started: Date, db: SQLiteDatabase) -> [String: Any] {
        [
            "duration": Date().timeIntervalSince(started) * 1000,
            "changes": readonly ? 0 : rows.changes,
            "last_row_id": rows.lastRowID,
            "changed_db": !readonly && rows.changes > 0,
            "rows_read": rows.rows.count,
            "rows_written": readonly ? 0 : rows.changes,
            "size_after": db.sizeSync,
            "served_by": "aether-local",
        ]
    }

    /// 对象行：同名列后面的覆盖前面的（和 D1 一样）
    static func objects(_ rows: SQLiteDatabase.Rows) -> [[String: Any]] {
        rows.rows.map { row in
            var object: [String: Any] = [:]
            for (i, name) in rows.columns.enumerated() { object[name] = jsonValue(row[i]) }
            return object
        }
    }

    /// BLOB 返回字节数组（D1 的行为）
    static func jsonValue(_ value: Any) -> Any {
        if let data = value as? Data { return [UInt8](data).map { NSNumber(value: $0) } }
        return value
    }

    static func isReadonly(_ sql: String) -> Bool {
        let head = sql.trimmingCharacters(in: .whitespacesAndNewlines).prefix(10).lowercased()
        return head.hasPrefix("select") || head.hasPrefix("with") || head.hasPrefix("pragma") || head.hasPrefix("explain")
    }

    /// 一条语句：mode = all / run / raw
    static func query(_ db: SQLiteDatabase, sql: String, params: [Any], mode: String) throws -> [String: Any] {
        let started = Date()
        let rows = try db.querySync(sql, params)
        let readonly = isReadonly(sql)
        if mode == "raw" {
            return ["columns": rows.columns, "rows": rows.rows.map { $0.map(jsonValue) }]
        }
        return ["success": true, "results": objects(rows), "meta": meta(rows, readonly: readonly, started: started, db: db)]
    }

    /// batch：在一个事务里依次执行，任何一条失败全部回滚
    static func batch(_ db: SQLiteDatabase, statements: [(String, [Any])]) throws -> [[String: Any]] {
        try db.transactionSync {
            try statements.map { try query(db, sql: $0.0, params: $0.1, mode: "all") }
        }
    }

    /// wrangler 的迁移表：migrations/ 下按文件名顺序执行没执行过的 .sql
    static func migrate(_ db: SQLiteDatabase, directory: URL) throws -> [String] {
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "sql" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else { return [] }
        try db.execSync("""
            CREATE TABLE IF NOT EXISTS d1_migrations(
                id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE,
                applied_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP NOT NULL)
            """)
        let done = Set(try db.querySync("SELECT name FROM d1_migrations", []).rows.compactMap { $0.first as? String })
        var applied: [String] = []
        for file in files where !done.contains(file.lastPathComponent) {
            let sql = try String(contentsOf: file, encoding: .utf8)
            do {
                try db.transactionSync {
                    try db.execSync(sql)
                    _ = try db.querySync("INSERT INTO d1_migrations(name) VALUES (?)", [file.lastPathComponent])
                }
            } catch {
                throw CapabilityError("迁移 \(file.lastPathComponent) 失败：\(error.localizedDescription)")
            }
            applied.append(file.lastPathComponent)
        }
        return applied
    }
}

// MARK: - KV

/// env.<binding>：KV 命名空间。一个小应用的所有命名空间放在同一个 SQLite 文件里
nonisolated enum LocalKV {
    static func setUp(_ db: SQLiteDatabase) throws {
        try db.execSync("""
            CREATE TABLE IF NOT EXISTS kv(
                ns TEXT NOT NULL, key TEXT NOT NULL, value BLOB, expiration INTEGER, metadata TEXT,
                PRIMARY KEY(ns, key))
            """)
    }

    private static var now: Int64 { Int64(Date().timeIntervalSince1970) }

    static func get(_ db: SQLiteDatabase, ns: String, key: String) throws -> [String: Any]? {
        let rows = try db.querySync("SELECT value, metadata FROM kv WHERE ns = ? AND key = ? AND (expiration IS NULL OR expiration > ?)",
                                    [ns, key, NSNumber(value: now)])
        guard let row = rows.rows.first else { return nil }
        let value = row[0] as? Data ?? Data((row[0] as? String ?? "").utf8)
        return ["value": value.base64EncodedString(), "metadata": row[1]]
    }

    static func put(_ db: SQLiteDatabase, ns: String, key: String, value: Data, expiration: Int64?, metadata: String?) throws {
        guard !key.isEmpty, key.utf8.count <= 512 else { throw CapabilityError("KV 的键不能为空，最长 512 字节") }
        _ = try db.querySync("INSERT OR REPLACE INTO kv(ns, key, value, expiration, metadata) VALUES (?, ?, ?, ?, ?)",
                             [ns, key, value, expiration.map { NSNumber(value: $0) } ?? NSNull(), metadata ?? NSNull()])
    }

    static func delete(_ db: SQLiteDatabase, ns: String, key: String) throws {
        _ = try db.querySync("DELETE FROM kv WHERE ns = ? AND key = ?", [ns, key])
    }

    /// 按键排序；cursor 是上一页最后一个键
    static func list(_ db: SQLiteDatabase, ns: String, prefix: String, limit: Int, cursor: String?) throws -> [String: Any] {
        _ = try db.querySync("DELETE FROM kv WHERE expiration IS NOT NULL AND expiration <= ?", [NSNumber(value: now)])
        let after = cursor.flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
        let limit = max(1, min(limit, 1000))
        let rows = try db.querySync("""
            SELECT key, expiration, metadata FROM kv
            WHERE ns = ? AND substr(key, 1, length(?)) = ? AND key > ? ORDER BY key LIMIT ?
            """, [ns, prefix, prefix, after, NSNumber(value: limit + 1)])
        let page = rows.rows.prefix(limit)
        let keys: [[String: Any]] = page.map { row in
            var item: [String: Any] = ["name": row[0]]
            if let e = row[1] as? NSNumber { item["expiration"] = e }
            if let m = row[2] as? String, let data = m.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) {
                item["metadata"] = json
            }
            return item
        }
        var result: [String: Any] = ["keys": keys, "list_complete": rows.rows.count <= limit]
        if rows.rows.count > limit, let last = page.last?[0] as? String {
            result["cursor"] = Data(last.utf8).base64EncodedString()
        }
        return result
    }
}
