import SQLite3
import XCTest
@testable import CodexReset

final class ConversationTitleTests: XCTestCase {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private lazy var reader = SQLiteReader(codexHome: home.path)
    private let resolver = ConversationTitle(command: "Go on")

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: home)
    }

    private func execute(_ sql: String, history: Bool = false) throws {
        let file = history ? "thread_history_1.sqlite" : "state_5.sqlite"
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(home.appendingPathComponent(file).path, &db) == SQLITE_OK,
              sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func testDesktopNamesPreserveSpellingAndLength() {
        for name in ["Budget $50", "Document /health", "# Files cleanup", "A", "Go", "继续", "Continue", "Go on", "💡", "[UI] Résumé / 日本語",
                     "  δοκιμή  ", String(repeating: "🎨", count: 1000)] {
            XCTAssertEqual(resolver.name(name), name)
        }
        XCTAssertEqual(resolver.preview("Go"), "Go")
        for command in ["continue", "继续", " Go on "] {
            XCTAssertNil(resolver.preview(command))
        }
    }

    func testStructuredContent() {
        for value in ["", " ", "# Files pasted by the user: ...", "# Files mentioned by the user:",
                      "# Images attached by the user:", "/tmp/example", "$tool", "[$tool](file:///tmp/tool)",
                      "<user_instructions>", "# File attached by the user:", #"{"path":"..."#,
                      "<environment_context>", #"{"path":"example"}"#, "[Pasted text #1]"] {
            XCTAssertNil(resolver.preview(value))
        }
        XCTAssertNil(resolver.message(#"{"content":[{"type":"image"},{"type":"localImage","path":"x"}]}"#))
        XCTAssertEqual(resolver.message(#"{"content":[{"type":"skill"},{"type":"text","text":"Build tests"}]}"#),
                       "Build tests")
    }

    func testLegacyIndexAndBoundedHistoryFallback() throws {
        try execute("""
            CREATE TABLE threads(id, title, cwd, source, archived, updated_at);
            INSERT INTO threads VALUES ('a','Old','demo','cli',0,3),('b','Go on','demo','cli',0,2),
                ('c',NULL,'demo','cli',0,1),('hidden','X','demo','cli',1,4),
                ('child','X','demo','{"subagent":{}}',0,5);
            """)
        try execute("""
            CREATE TABLE thread_items(thread_id, item_type, item_json, rollout_ordinal);
            INSERT INTO thread_items VALUES
                ('b','userMessage','{"content":[{"type":"image"},{"type":"skill"}]}',1),
                ('b','userMessage','{"content":[{"type":"text","text":"Continue"}]}',2),
                ('b','userMessage','{"content":[{"type":"text","text":"Review notes"}]}',3),
                ('c','userMessage','broken',1);
            """, history: true)
        try writeIndex()
        let rows = reader.allThreads(command: "Go on")
        XCTAssertEqual(rows.map(\.threadId), ["a", "b", "c"])
        XCTAssertEqual(rows.prefix(2).map(\.title), ["Indexed", "Review notes"])
        XCTAssertTrue(rows.last?.title.hasSuffix(" · c") == true)
    }

    private func writeIndex() throws {
        try """
            {"id":"a","thread_name":"Old"}
            {"id":"a","thread_name":"Indexed"}
            {"id":
            """.write(to: home.appendingPathComponent("session_index.jsonl"), atomically: true, encoding: .utf8)
    }

    func testPausedHistoryKeepsMissingStateRowAndSkipsSubagent() throws {
        try execute("""
            CREATE TABLE threads(id, title, cwd, source, archived);
            INSERT INTO threads VALUES ('child','X','demo','{"subagent":{}}',0);
            """)
        try execute("""
            CREATE TABLE thread_turns(thread_id, turn_id, status, error_json, started_at);
            INSERT INTO thread_turns VALUES
                ('missing','t','failed','{"codexErrorInfo":"usageLimitExceeded"}',1),
                ('child','u','failed','{"codexErrorInfo":"usageLimitExceeded"}',2);
            """, history: true)
        XCTAssertEqual(reader.usageLimitedThreads().map(\.threadId), ["missing"])
    }

    func testUnavailableMetadata() throws {
        XCTAssertTrue(reader.allThreads().isEmpty)
        try execute("CREATE TABLE threads(id, name)")
        XCTAssertTrue(reader.allThreads().isEmpty)
        XCTAssertTrue(reader.usageLimitedThreads().isEmpty)
    }

    func testLockedDatabaseRecoversOnNextRefresh() throws {
        try execute("""
            CREATE TABLE threads(id, name, cwd, archived, source);
            INSERT INTO threads VALUES ('x','A','demo',0,'cli');
            """)
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_open(home.appendingPathComponent("state_5.sqlite").path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "BEGIN EXCLUSIVE", nil, nil, nil), SQLITE_OK)
        XCTAssertTrue(reader.allThreads().isEmpty)
        XCTAssertEqual(sqlite3_exec(db, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(reader.allThreads().first?.title, "A")
    }

    @MainActor
    func testRenameWithDuplicateNamesKeepsSelectionAndNavigation() async throws {
        try writeIndex()
        try execute("""
            CREATE TABLE threads(id, title, name, cwd, source, archived, updated_at, updated_at_ms);
            INSERT INTO threads VALUES ('a','# Files pasted by the user:','Review notes','demo','cli',0,1,2),
                ('b','Continue','Review notes','demo','cli',0,1,1);
            """)
        try execute("""
            CREATE TABLE thread_turns(thread_id, turn_id, rollout_ordinal, status, error_json, started_at);
            INSERT INTO thread_turns VALUES ('a','t',1,'failed','{"codexErrorInfo":"usageLimitExceeded"}',1);
            """, history: true)
        let model = AppModel(codexHome: home.path)
        model.refreshAllThreads()
        model.refreshPausedThreads()
        XCTAssertEqual(model.allThreads.map(\.title), ["Review notes", "Review notes"])
        XCTAssertEqual(model.pausedThreads.first?.title, "Review notes")
        model.selectedThreadIds = ["a"]
        try execute("UPDATE threads SET name='继续' WHERE id='a'")
        model.refreshPausedThreads()
        model.refreshAllThreads()
        XCTAssertEqual(model.allThreads.map(\.title), ["继续", "Review notes"])
        XCTAssertEqual(model.selectedThreadIds, ["a"])
        let paused = try XCTUnwrap(model.pausedThreads.first)
        XCTAssertEqual(paused.title, "继续")
        var destination: URL?
        model.openInCodex(threadId: paused.threadId) { destination = $0 }
        XCTAssertEqual(destination?.absoluteString, "codex://threads/a")
        try execute("UPDATE threads SET name=NULL WHERE id='a'")
        XCTAssertTrue(reader.allThreads().first?.title.hasSuffix(" · a") == true)
    }
}
