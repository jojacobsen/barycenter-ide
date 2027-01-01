import XCTest
@testable import Barycenter

/// "Remember & close": the parked store, and reading the handoff from Claude's files.
final class ParkedSessionTests: XCTestCase {

    private var tmp: URL!

    override func setUp() {
        super.setUp()
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("parked-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tmp)
        super.tearDown()
    }

    func testStorePersistsNewestFirstAndRemoves() {
        let store = ParkedStore(dir: tmp)
        let a = ParkedSession(title: "a", cwd: "/tmp", launchCommand: "claude", profileName: "Claude Code",
                              remoteControl: false, claudeSessionID: "sid-a", summary: "Ziel: x")
        let b = ParkedSession(title: "b", cwd: "/tmp", launchCommand: nil, profileName: "Shell",
                              remoteControl: false)
        store.add(a)
        store.add(b)
        XCTAssertEqual(store.items.map(\.title), ["b", "a"])

        let reloaded = ParkedStore(dir: tmp)   // survives an app restart
        XCTAssertEqual(reloaded.items.map(\.title), ["b", "a"])
        XCTAssertEqual(reloaded.items.last?.claudeSessionID, "sid-a")
        XCTAssertEqual(reloaded.find(title: "A")?.id, a.id)

        reloaded.remove(a.id)
        XCTAssertEqual(ParkedStore(dir: tmp).items.map(\.title), ["b"])
    }

    func testSessionInfoTakesNewestHookLine() {
        let log = """
        1\t{"session_id":"old","transcript_path":"/t/old.jsonl","hook_event_name":"Stop"}
        2\t{"hook_event_name":"BarycenterBell"}
        3\t{"session_id":"new","transcript_path":"/t/new.jsonl","hook_event_name":"UserPromptSubmit","prompt":"hi"}
        """
        let info = ClaudeTranscript.sessionInfo(activityLog: log)
        XCTAssertEqual(info?.sessionID, "new")
        XCTAssertEqual(info?.transcript, "/t/new.jsonl")
        XCTAssertNil(ClaudeTranscript.sessionInfo(activityLog: "1\t{\"hook_event_name\":\"BarycenterStart\"}"))
    }

    func testLastAssistantTextSkipsToolOnlyAndThinkingEntries() throws {
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let t = tmp.appendingPathComponent("t.jsonl")
        let lines = [
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"earlier reply"}]}}"#,
            #"{"type":"user","message":{"content":"Barycenter: summarize"}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"…"}]}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"Ziel: A\nOffen: B"}]}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash","input":{}}]}}"#,
            #"{"type":"last-prompt","lastPrompt":"x"}"#,
            "not json",
        ]
        try lines.joined(separator: "\n").write(to: t, atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeTranscript.lastAssistantText(transcriptPath: t.path), "Ziel: A\nOffen: B")
        XCTAssertNil(ClaudeTranscript.lastAssistantText(transcriptPath: tmp.appendingPathComponent("missing").path))
    }
}
