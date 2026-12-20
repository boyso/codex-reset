import XCTest
import SQLite3
@testable import CodexReset

/// Minimal projections of the locally verified state_5/thread_history_1 schemas.
/// All contents are synthetic; no installed Codex files are opened by these tests.
final class SyntheticRecoveryStore {
    let directory: URL
    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try execute("""
            CREATE TABLE thread_turns(thread_id TEXT, turn_id TEXT, rollout_ordinal INTEGER, status TEXT, error_json TEXT, started_at INTEGER);
            CREATE TABLE thread_items(thread_id TEXT, item_type TEXT, item_json TEXT, rollout_ordinal INTEGER);
            """, history: true)
        try execute("""
            CREATE TABLE threads(id TEXT, title TEXT, cwd TEXT, updated_at INTEGER, updated_at_ms INTEGER, source TEXT, archived INTEGER, model_provider TEXT, creator_account_id TEXT, creator_user_id TEXT, attached_thread_parent_id TEXT);
            """)
    }
    func execute(_ sql: String, history: Bool = false) throws {
        let path = directory.appendingPathComponent(history ? "thread_history_1.sqlite" : "state_5.sqlite").path
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK, let db else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "SyntheticSQLite", code: Int(sqlite3_errcode(db)))
        }
    }
    func add(_ id: String = "one") throws {
        try execute("INSERT INTO threads VALUES ('\(id)', 'Synthetic task', '/tmp/project-\(id)', 100, 100000, 'cli', 0, 'openai', 'synthetic-account', 'synthetic-user', NULL)")
        try execute("INSERT INTO thread_turns VALUES ('\(id)', 'failure-\(id)', 1, 'failed', '{\"codexErrorInfo\":\"usageLimitExceeded\"}', 100)", history: true)
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
}

final class SQLitePauseRegressionTests: XCTestCase {
    func testLatestCompletedTurnMustNotBePaused() throws {
        let store = try SyntheticRecoveryStore()
        try store.add()
        try store.execute("INSERT INTO thread_turns VALUES ('one','a-newer-opaque-id',2,'completed',NULL,200)", history: true)
        XCTAssertTrue(SQLiteReader(codexHome: store.directory.path).interruptionSnapshot()?.isEmpty == true)
    }
    func testArchivedLatestFailureMustNotBePaused() throws {
        let store = try SyntheticRecoveryStore()
        try store.add()
        try store.execute("UPDATE threads SET archived=1")
        XCTAssertTrue(SQLiteReader(codexHome: store.directory.path).interruptionSnapshot()?.isEmpty == true)
    }
}

extension SQLitePauseRegressionTests {
    func testOnlyLatestUnambiguousInteractiveFailuresQualify() throws {
        let store = try SyntheticRecoveryStore()
        for id in ["one", "two", "child", "agent", "other", "unknown", "malformed", "tie", "running", "cancelled"] {
            try store.add(id)
        }
        try store.execute("""
            UPDATE threads SET source='{"subagent":{}}' WHERE id='agent';
            UPDATE threads SET attached_thread_parent_id='one' WHERE id='child';
            UPDATE threads SET creator_user_id=NULL WHERE id='unknown';
            """)
        try store.execute("""
            UPDATE thread_turns SET error_json='{"message":"usageLimitExceeded"}' WHERE thread_id='other';
            UPDATE thread_turns SET error_json='{' WHERE thread_id='malformed';
            INSERT INTO thread_turns VALUES ('tie','other',1,'completed',NULL,200),
                ('running','new',2,'inProgress',NULL,200), ('cancelled','new',2,'interrupted',NULL,200);
            """, history: true)
        let rows = try XCTUnwrap(SQLiteReader(codexHome: store.directory.path).interruptionSnapshot())
        XCTAssertEqual(Set(rows.filter(\.hasRecoveryMetadata).map(\.threadId)), ["one", "two"])
        XCTAssertEqual(Set(rows.map(\.threadId)), ["one", "two", "child", "unknown"])
    }
}
