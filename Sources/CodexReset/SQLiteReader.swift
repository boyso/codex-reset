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
    var failedTurnId: String? = nil
    var hasRecoveryMetadata = false
}

final class SQLiteReader {
    let codexHome: String

    init(codexHome: String) {
        self.codexHome = codexHome
    }

    private var threadHistoryPath: String { codexHome + "/thread_history_1.sqlite" }
    private var stateDbPath: String { codexHome + "/state_5.sqlite" }

    // Use the same ordering rule when listing and immediately before sending.
    // A tied or unknown ordinal cannot identify the latest turn safely.
    private static let uniqueLatestTurn = """
        typeof(t.rollout_ordinal) = 'integer'
              AND t.rollout_ordinal >= 0 AND NOT EXISTS (
                SELECT 1 FROM thread_turns newer WHERE newer.thread_id = t.thread_id
                AND newer.rowid != t.rowid
                AND (typeof(newer.rollout_ordinal) != 'integer' OR newer.rollout_ordinal >= t.rollout_ordinal)
              )
        """

    /// Only the latest rollout turn may establish an unresolved interruption.
    /// Turn identifiers are opaque; rollout order, not lexical UUID order, is authoritative.
    func interruptionSnapshot() -> [PausedThread]? {
        guard let rows = queryRows(path: threadHistoryPath, sql: """
            SELECT t.thread_id, t.turn_id, t.error_json, t.started_at
            FROM thread_turns t
            WHERE t.status = 'failed' AND \(Self.uniqueLatestTurn)
            ORDER BY t.started_at DESC
            """) else { return nil }
        let failures = rows.compactMap { row -> (id: String, turn: String, error: String, time: Int)? in
            guard let id = row[0] as? String, !id.isEmpty,
                  let turn = row[1] as? String, !turn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let time = row[3] as? Int, time > 0,
                  let error = row[2] as? String,
                  let json = try? JSONSerialization.jsonObject(with: Data(error.utf8)) as? [String: Any],
                  json["codexErrorInfo"] as? String == "usageLimitExceeded" else { return nil }
            return (id, turn, error, time)
        }
        guard let metadata = interruptionMetadata(failures.map { $0.id }) else { return nil }
        let byID = Dictionary(grouping: metadata, by: \.threadId)
        return failures.compactMap { failure in
            guard let matches = byID[failure.id], matches.count == 1, let state = matches.first else { return nil }
            return PausedThread(threadId: failure.id, title: state.title, cwd: state.cwd,
                                recoveryHint: Self.extractRecoveryHint(from: failure.error),
                                failedAt: failure.time, failedTurnId: failure.turn,
                                hasRecoveryMetadata: state.hasRecoveryMetadata)
        }
    }

    /// Missing ownership/schema information is not permission to resume.
    func recoveryCandidate(threadId: String, accountId: String, userId: String, context: String, manual: Bool = false) -> RecoveryCandidate? {
        guard let state = queryRow(path: stateDbPath, sql: """
            SELECT cwd, archived, source, model_provider, creator_account_id, attached_thread_parent_id, creator_user_id
            FROM threads WHERE id = ?
            """, args: [threadId]),
              let cwd = state[0] as? String, !cwd.isEmpty, state[1] as? Int == 0,
              let source = state[2] as? String, !source.contains("subagent"),
              state[3] as? String == "openai", state[4] as? String == accountId, state[5] == nil, state[6] as? String == userId,
              let turn = queryRow(path: threadHistoryPath, sql: """
                SELECT turn_id, status, error_json FROM thread_turns t
                WHERE t.thread_id = ? AND \(Self.uniqueLatestTurn)
                """, args: [threadId]), let turnId = turn[0] as? String,
              let status = turn[1] as? String else { return nil }
        let error = (turn[2] as? String)?.data(using: .utf8)
        let json = error.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let interrupted = status == "failed" && json?["codexErrorInfo"] as? String == "usageLimitExceeded"
        guard interrupted || (manual && ["completed", "failed", "interrupted"].contains(status)) else { return nil }
        return RecoveryCandidate(episode: RecoveryEpisode(context: context, threadId: threadId, failedTurnId: turnId), cwd: cwd)
    }

    /// 列出所有对话（含未暂停的），按项目分组用；过滤归档与子代理线程，最新在前
    func allThreads(limit: Int = 1000) -> [PausedThread] {
        guard let rows = queryRows(path: stateDbPath, sql: """
            SELECT id, title, cwd, updated_at
            FROM threads
            WHERE archived = 0 AND source NOT LIKE '{"subagent"%'
            ORDER BY updated_at_ms DESC
            LIMIT ?
        """, args: [limit]) else { return [] }

        var result: [PausedThread] = []
        for row in rows {
            let threadId = row[0] as? String ?? ""
            let rawTitle = row[1] as? String
            let cwd = row[2] as? String ?? ""
            let updatedAt = row[3] as? Int ?? 0
            guard !threadId.isEmpty else { continue }
            let title = displayTitle(threadId: threadId, stateTitle: rawTitle)
            result.append(PausedThread(threadId: threadId, title: title, cwd: cwd,
                                       recoveryHint: nil, failedAt: updatedAt))
        }
        return result
    }

    private func interruptionMetadata(_ ids: [String]) -> [PausedThread]? {
        guard !ids.isEmpty else { return [] }
        guard let schema = queryRows(path: stateDbPath, sql: "PRAGMA table_info(threads)") else { return nil }
        let columns = Set(schema.compactMap { $0[1] as? String })
        let ownership = ["model_provider", "creator_account_id", "creator_user_id", "attached_thread_parent_id"]
        let recovery = columns.isSuperset(of: ownership) ? """
            model_provider = 'openai' AND length(trim(creator_account_id)) > 0
            AND length(trim(creator_user_id)) > 0 AND attached_thread_parent_id IS NULL
            AND source IN ('cli', 'vscode', '{"custom":"atlas"}', '{"custom":"chatgpt"}')
            """ : "0"
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        guard let rows = queryRows(path: stateDbPath, sql: """
            SELECT id, title, cwd, \(recovery) FROM threads
            WHERE archived = 0 AND lower(source) NOT LIKE '%subagent%' AND id IN (\(placeholders))
            """, args: ids) else { return nil }
        return rows.compactMap { row in
            guard let id = row[0] as? String else { return nil }
            let cwd = row[2] as? String ?? ""
            return PausedThread(threadId: id, title: displayTitle(threadId: id, stateTitle: row[1] as? String),
                                cwd: cwd, recoveryHint: nil, failedAt: 0,
                                hasRecoveryMetadata: row[3] as? Int == 1 && !cwd.isEmpty)
        }
    }

    /// 标题回退：state 库无记录时，从该线程最早一条 userMessage 提取前 40 字作为标题
    private func fallbackTitle(threadId: String) -> String? {
        guard let row = queryRow(path: threadHistoryPath, sql: """
            SELECT item_json
            FROM thread_items
            WHERE thread_id = ? AND item_type = 'userMessage'
            ORDER BY rollout_ordinal ASC
            LIMIT 1
        """, args: [threadId]),
        let json = row[0] as? String,
        let data = json.data(using: .utf8),
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let content = obj["content"] as? [[String: Any]],
        let first = content.first,
        let text = first["text"] as? String else { return nil }

        let cleaned = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(40))
    }

    /// 显示用标题：Codex 会把对话标题自动更新为最新一条 userMessage（如自动发送的「继续」），
    /// 导致列表标题变成「继续」等无意义短标题。这里做智能回退：
    /// 优先用 state 标题；若它是无意义的短标题（<=2 字，如「继续」），回退到最早 userMessage（原始任务）。
    private func displayTitle(threadId: String, stateTitle: String?) -> String {
        if let stateTitle, !stateTitle.isEmpty, stateTitle.count >= 3 {
            return stateTitle
        }
        if let fb = fallbackTitle(threadId: threadId), !fb.isEmpty {
            return fb
        }
        return stateTitle ?? "未命名对话"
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

    private func queryRow(path: String, sql: String, args: [Any] = []) -> [Any?]? {
        queryRows(path: path, sql: sql, args: args)?.first
    }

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
        sqlite3_busy_timeout(db, 5000)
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
