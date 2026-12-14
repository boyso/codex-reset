import Foundation
import SQLite3

/// SQLite 的 SQLITE_TRANSIENT 是 C 宏，Swift 里需手动定义
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 从本地 sqlite 定位「因用量用光而暂停」的对话
struct PausedThread {
    let threadId: String
    let title: String
    let cwd: String
    /// 错误消息里的恢复提示原文，如 "try again at 1:17 PM"
    let recoveryHint: String?
    /// 该失败轮次时间（Unix 秒）
    let failedAt: Int
}

final class SQLiteReader {
    let codexHome: String

    init(codexHome: String) {
        self.codexHome = codexHome
    }

    private var threadHistoryPath: String { codexHome + "/thread_history_1.sqlite" }
    private var stateDbPath: String { codexHome + "/state_5.sqlite" }

    /// 找出所有因用量上限(usageLimitExceeded)失败暂停的线程（每线程取最新一次失败）。
    /// thread_turns 中 turn_id 为 ULID，按 turn_id 倒序即按时间倒序。
    func usageLimitedThreads(limit: Int = 20, command: String = "") -> [PausedThread] {
        guard let rows = queryRows(
            path: threadHistoryPath,
            sql: """
            SELECT t.thread_id, t.error_json, t.started_at
            FROM thread_turns t
            JOIN (
                SELECT thread_id, MAX(turn_id) AS max_turn
                FROM thread_turns
                WHERE status = 'failed' AND error_json LIKE '%usageLimitExceeded%'
                GROUP BY thread_id
            ) m ON t.thread_id = m.thread_id AND t.turn_id = m.max_turn
            ORDER BY t.turn_id DESC
            LIMIT ?
            """,
            args: [limit]
        ) else { return [] }

        let metadata = threadMetadata(ids: rows.compactMap { $0[0] as? String }, limit: limit, command: command)
        let byID = Dictionary(metadata.map { ($0.threadId, $0) }, uniquingKeysWith: { first, _ in first })
        return rows.compactMap { row in
            guard let id = row[0] as? String, let state = byID[id] else { return nil }
            return PausedThread(threadId: id, title: state.title, cwd: state.cwd,
                                recoveryHint: Self.extractRecoveryHint(from: row[1] as? String ?? ""),
                                failedAt: row[2] as? Int ?? 0)
        }
    }

    /// Resolve both lists from a fresh snapshot per refresh. Never cache by thread
    /// timestamp: a rename need not change the last conversation activity.
    private func threadMetadata(ids: [String]? = nil, limit: Int, command: String) -> [PausedThread] {
        if ids?.isEmpty == true { return [] }
        guard let schema = queryRows(path: stateDbPath, sql: "PRAGMA table_info(threads)") else { return [] }
        let columns = Set(schema.compactMap { $0[1] as? String })
        guard columns.isSuperset(of: ["id", "cwd", "source", "archived"]) else { return [] }
        let name = columns.contains("name") ? "name" : "NULL"
        let title = columns.contains("title") ? "title" : "NULL"
        let updated = columns.contains("updated_at") ? "updated_at" : "NULL"
        let order = columns.contains("updated_at_ms") ? "updated_at_ms" : updated
        // Paused chats originate in history and can outlive the corresponding state row.
        let from: String
        if let ids {
            let values = ids.map { _ in "(?)" }.joined(separator: ",")
            from = "(VALUES \(values)) AS wanted LEFT JOIN threads ON threads.id = wanted.column1"
        } else {
            from = """
                threads WHERE archived = 0 AND source NOT LIKE '{"subagent"%'
                """
        }
        let idColumn = ids == nil ? "id" : "wanted.column1"
        guard let rows = queryRows(path: stateDbPath, sql: """
            SELECT \(idColumn), \(name), \(title), cwd, \(updated), source FROM \(from)
            ORDER BY \(order) DESC LIMIT ?
            """, args: (ids ?? []).map { $0 as Any } + [limit]) else { return [] }

        let resolver = ConversationTitle(command: command)
        let legacy = columns.contains("name") ? [:] : legacyNames()
        var titles: [String: String] = [:]
        var missing: [String] = []
        for row in rows {
            guard let id = row[0] as? String, !id.isEmpty else { continue }
            titles[id] = resolver.name(row[1] as? String ?? legacy[id]) ?? resolver.preview(row[2] as? String)
            if titles[id] == nil { missing.append(id) }
        }
        fillFromHistory(&titles, missing: missing, resolver: resolver)
        return rows.compactMap { row in
            guard let id = row[0] as? String, !id.isEmpty,
                  ids == nil || !(row[5] as? String ?? "").trimmingCharacters(in: .whitespaces).hasPrefix(#"{"subagent""#) else { return nil }
            let title = titles[id] ?? (L("未命名对话", "Untitled chat") + " · " + id.suffix(8))
            return PausedThread(threadId: id, title: title, cwd: row[3] as? String ?? "",
                                recoveryHint: nil, failedAt: row[4] as? Int ?? 0)
        }
    }

    private func fillFromHistory(_ titles: inout [String: String], missing: [String], resolver: ConversationTitle) {
        // Limit history reads even for long conversations with no usable preview.
        if !missing.isEmpty, let messages = queryRows(path: threadHistoryPath, sql: """
            WITH wanted(id) AS (VALUES \(missing.map { _ in "(?)" }.joined(separator: ",")))
            SELECT wanted.id, item_json FROM wanted JOIN thread_items ON thread_items.rowid IN (
                SELECT rowid FROM thread_items WHERE thread_id = wanted.id AND item_type = 'userMessage'
                ORDER BY rollout_ordinal LIMIT 4
            ) WHERE length(CAST(item_json AS BLOB)) <= 16384 ORDER BY rollout_ordinal
            """, args: missing) {
            for message in messages {
                if let id = message[0] as? String, titles[id] == nil, let json = message[1] as? String {
                    titles[id] = resolver.message(json)
                }
            }
        }
    }

    // The append-only index can outlive a cleared name. Only consult it on
    // schemas without a name column, keeping the last complete entry per ID.
    private func legacyNames() -> [String: String] {
        let url = URL(fileURLWithPath: codexHome).appendingPathComponent("session_index.jsonl")
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return [:] }
        var names: [String: String] = [:]
        for line in data.split(separator: 10) {
            if let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
               let id = entry["id"] as? String, let name = entry["thread_name"] as? String {
                names[id] = name
            }
        }
        return names
    }

    func allThreads(limit: Int = 1000, command: String = "") -> [PausedThread] {
        threadMetadata(limit: limit, command: command)
    }

    /// 从错误 JSON 中提取 "try again at ..." 恢复提示
    static func extractRecoveryHint(from errorJson: String) -> String? {
        guard let data = errorJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = obj["message"] as? String else {
            return nil
        }
        if let range = message.range(of: "try again at ") {
            return String(message[range.upperBound...])
        }
        return nil
    }

    // MARK: - 通用查询

    /// 多行查询
    private func queryRows(path: String, sql: String, args: [Any] = []) -> [[Any?]]? {
        guard let db = open(path) else {
            #if DEBUG
            FileHandle.standardError.write("[SQLITE-OPEN-FAIL] \(path)\n".data(using: .utf8)!)
            #endif
            return nil
        }
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            #if DEBUG
            let err = sqlite3_errmsg(db).flatMap { String(cString: $0) } ?? "?"
            FileHandle.standardError.write("[SQLITE-PREPARE-FAIL] \(err)\n".data(using: .utf8)!)
            #endif
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        for (i, arg) in args.enumerated() {
            let idx = Int32(i + 1)
            if let s = arg as? String {
                sqlite3_bind_text(stmt, idx, s, -1, SQLITE_TRANSIENT)
            } else if let n = arg as? Int {
                sqlite3_bind_int64(stmt, idx, Int64(n))
            }
        }

        let count = sqlite3_column_count(stmt)
        var rows: [[Any?]] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                var row: [Any?] = []
                for i in 0..<count {
                    switch sqlite3_column_type(stmt, i) {
                    case SQLITE_INTEGER:
                        row.append(Int(sqlite3_column_int64(stmt, i)))
                    case SQLITE_TEXT:
                        if let c = sqlite3_column_text(stmt, i) {
                            row.append(String(cString: c))
                        } else {
                            row.append(nil)
                        }
                    case SQLITE_NULL:
                        row.append(nil)
                    case SQLITE_FLOAT:
                        row.append(sqlite3_column_double(stmt, i))
                    default:
                        if let c = sqlite3_column_text(stmt, i) {
                            row.append(String(cString: c))
                        } else {
                            row.append(nil)
                        }
                    }
                }
                rows.append(row)
            } else if rc == SQLITE_DONE {
                break
            } else {
                #if DEBUG
                let err = sqlite3_errmsg(db).flatMap { String(cString: $0) } ?? "rc=\(rc)"
                FileHandle.standardError.write("[SQLITE-STEP-FAIL] \(err)\n".data(using: .utf8)!)
                #endif
                return nil
            }
        }
        return rows
    }

    private func open(_ path: String) -> OpaquePointer? {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK else {
            let msg = (db.flatMap { sqlite3_errmsg($0) }).flatMap { String(cString: $0) } ?? "rc=\(rc)"
            #if DEBUG
            FileHandle.standardError.write("[SQLITE-OPEN-ERR] \(path): \(msg)\n".data(using: .utf8)!)
            #endif
            if let db { sqlite3_close(db) }
            return nil
        }
        sqlite3_busy_timeout(db, 50)
        return db
    }
}

// MARK: - config.toml 读取

/// 读取 ~/.codex/config.toml 中的相关配置
struct CodexConfig {
    let remoteControlEnabled: Bool

    static func load(codexHome: String) -> CodexConfig {
        let path = codexHome + "/config.toml"
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else {
            return CodexConfig(remoteControlEnabled: false)
        }
        var remoteControl = false
        var inFeatures = false
        for rawLine in content.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") {
                inFeatures = (line == "[features]")
                continue
            }
            if inFeatures && line.hasPrefix("remote_control") {
                remoteControl = line.lowercased().contains("true")
            }
        }
        return CodexConfig(remoteControlEnabled: remoteControl)
    }

    /// 写入 [features] remote_control = true/false（保留原有内容；需重启 Codex 桌面 app 生效）
    /// 注意：必须复用已有的 [features] 段，不能重复定义，否则 TOML 报 duplicate key
    @discardableResult
    static func setRemoteControl(codexHome: String, enabled: Bool) -> Bool {
        let path = codexHome + "/config.toml"
        let content = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        var lines = content.components(separatedBy: "\n")
        let value = enabled ? "true" : "false"

        // 找到所有段标题行（以 [ 开头 ] 结尾）
        let sectionIndices = lines.indices.filter {
            let t = lines[$0].trimmingCharacters(in: .whitespaces)
            return t.hasPrefix("[") && t.hasSuffix("]")
        }
        // 定位 [features] 段
        var featuresStart: Int?
        for idx in sectionIndices where lines[idx].trimmingCharacters(in: .whitespaces) == "[features]" {
            featuresStart = idx
            break
        }

        var modified = false
        if let start = featuresStart {
            // 段范围：start ..< 下一个段标题（或文件末尾）
            let end = sectionIndices.first(where: { $0 > start }) ?? lines.count
            var inserted = false
            for i in start..<end {
                if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("remote_control") {
                    lines[i] = "remote_control = \(value)"
                    inserted = true
                    modified = true
                    break
                }
            }
            if !inserted {
                // 在段内末尾插入
                lines.insert("remote_control = \(value)", at: end)
                modified = true
            }
        } else {
            // 完全没有 [features] 段才追加新段
            while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
                lines.removeLast()
            }
            lines.append("")
            lines.append("[features]")
            lines.append("remote_control = \(value)")
            modified = true
        }

        guard modified else { return true }
        do {
            try lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }
}
