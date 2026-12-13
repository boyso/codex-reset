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
}

final class SQLiteReader {
    let codexHome: String

    init(codexHome: String) {
        self.codexHome = codexHome
    }

    private var threadHistoryPath: String { codexHome + "/thread_history_1.sqlite" }
    private var stateDbPath: String { codexHome + "/state_5.sqlite" }

    /// Only the latest rollout turn may establish an unresolved interruption.
    /// Turn identifiers are opaque; rollout order, not lexical UUID order, is authoritative.
    func usageLimitedThreads(limit: Int = 1000) -> [PausedThread] {
        guard let rows = queryRows(path: threadHistoryPath, sql: """
            SELECT t.thread_id, t.turn_id, t.error_json, t.started_at
            FROM thread_turns t
            WHERE t.rollout_ordinal = (
                SELECT MAX(latest.rollout_ordinal) FROM thread_turns latest WHERE latest.thread_id = t.thread_id
            ) AND t.status = 'failed'
            ORDER BY t.started_at DESC LIMIT ?
            """, args: [limit]) else { return [] }
        return rows.compactMap { pausedThread(from: $0) }
    }

    private func pausedThread(from row: [Any?]) -> PausedThread? {
        guard let id = row[0] as? String, let turn = row[1] as? String,
              let error = row[2] as? String,
              let data = error.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["codexErrorInfo"] as? String == "usageLimitExceeded",
              let state = queryRow(path: stateDbPath, sql: "SELECT title, cwd, source, archived FROM threads WHERE id = ?", args: [id]),
              state[3] as? Int == 0, let source = state[2] as? String,
              !source.contains("subagent") else { return nil }
        return PausedThread(threadId: id, title: displayTitle(threadId: id, stateTitle: state[0] as? String),
                            cwd: state[1] as? String ?? "", recoveryHint: Self.extractRecoveryHint(from: error),
                            failedAt: row[3] as? Int ?? 0, failedTurnId: turn)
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
                SELECT turn_id, status, error_json FROM thread_turns WHERE thread_id = ?
                ORDER BY rollout_ordinal DESC LIMIT 1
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

    // Never use message bodies as a fallback title.
    private func displayTitle(threadId: String, stateTitle: String?) -> String {
        if let title = stateTitle, !title.isEmpty { return title }
        return L("未命名对话", "Untitled chat") + " · " + threadId.prefix(8)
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
        // Codex metadata is always opened read-only, including WAL databases.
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
