import Foundation
import Testing

@testable import tailscode_server

/// A sessions directory the way Oh My Pi lays one out: a folder a project, a transcript a chat.
private struct OmpShelf {
    let root: URL

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("omp-shelf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    @discardableResult
    func write(_ rows: [[String: Any]], project: String = "-work-project", name: String) throws -> URL {
        let folder = root.appendingPathComponent(project, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name + ".jsonl")
        let lines = try rows.map { row in
            String(decoding: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), as: UTF8.self)
        }
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    func append(_ row: [String: Any], to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) + Data("\n".utf8))
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

private func header(_ id: String, cwd: String = "/work/project", at stamp: String) -> [[String: Any]] {
    [
        ["type": "title", "title": ""],
        ["type": "session", "id": id, "cwd": cwd, "timestamp": stamp, "version": 3],
        ["type": "model_change", "id": "m1", "model": "local/small", "timestamp": stamp],
        ["type": "thinking_level_change", "id": "l1", "thinkingLevel": "high", "timestamp": stamp],
    ]
}

private func asked(_ id: String, _ words: String, at stamp: String) -> [String: Any] {
    [
        "type": "message", "id": id, "timestamp": stamp,
        "message": ["role": "user", "content": [["type": "text", "text": words]]],
    ]
}

private func answered(
    _ id: String, _ blocks: [[String: Any]], stop: String = "stop", at stamp: String,
    failure: String? = nil
) -> [String: Any] {
    var message: [String: Any] = [
        "role": "assistant", "content": blocks, "stopReason": stop, "provider": "local", "model": "small",
        "usage": ["input": 120, "output": 30, "cacheRead": 400, "cacheWrite": 8, "cost": ["total": 0.0125]],
    ]
    if let failure { message["errorMessage"] = failure }
    return ["type": "message", "id": id, "timestamp": stamp, "message": message]
}

private func result(_ id: String, call: String, _ output: String, failed: Bool = false, at stamp: String)
    -> [String: Any]
{
    [
        "type": "message", "id": id, "timestamp": stamp,
        "message": [
            "role": "toolResult", "toolCallId": call, "isError": failed,
            "content": [["type": "text", "text": output]],
        ],
    ]
}

private func exit(at stamp: String) -> [String: Any] {
    [
        "type": "custom", "customType": "session_exit", "id": "x-\(stamp)", "timestamp": stamp,
        "data": ["reason": "dispose", "kind": "normal", "recordedAt": stamp],
    ]
}

private func date(_ stamp: String) -> Date { BridgeTimestamps.date(stamp)! }

private var oneChat: [[String: Any]] {
    header("omp-1", at: "2026-11-20T10:00:00.000Z") + [
        asked("u1", "why is the build slow?\nlook at the linker", at: "2026-11-20T10:00:05.000Z"),
        answered(
            "a1",
            [
                ["type": "thinking", "thinking": "start with timings"],
                ["type": "text", "text": "Measuring first."],
                ["type": "toolCall", "id": "call-1", "name": "bash", "arguments": ["command": "time make", "i": "time it"]],
            ], stop: "toolUse", at: "2026-11-20T10:00:09.000Z"),
        [
            "type": "custom", "customType": "tool_execution_start", "id": "s1",
            "timestamp": "2026-11-20T10:00:09.500Z", "data": ["toolCallId": "call-1"],
        ],
        result("r1", call: "call-1", "real 41s", at: "2026-11-20T10:00:51.000Z"),
        answered("a2", [["type": "text", "text": "Linking takes 38 of the 41 seconds."]], at: "2026-11-20T10:01:00.000Z"),
        exit(at: "2026-11-20T10:30:00.000Z"),
    ]
}

@Suite("Oh My Pi's transcripts")
struct OmpLibraryTests {

    @Test("A chat is listed by its own id, named by what was first said and dated by when it last moved")
    func listsFromTranscripts() async throws {
        let shelf = try OmpShelf()
        defer { shelf.cleanUp() }
        try shelf.write(oneChat, name: "2026-11-20T10-00-00-000Z_omp-1")
        try shelf.write(
            header("omp-2", at: "2026-11-21T08:00:00.000Z") + [
                ["type": "title_change", "title": "Renamed by hand", "timestamp": "2026-11-21T08:00:01.000Z"],
                asked("u1", "hello", at: "2026-11-21T08:00:02.000Z"),
            ], name: "2026-11-21T08-00-00-000Z_omp-2")
        try shelf.write(
            header("omp-scratch", cwd: "/tmp/some-test", at: "2026-11-22T08:00:00.000Z")
                + [asked("u1", "probe", at: "2026-11-22T08:00:02.000Z")],
            project: "-tmp-some-test", name: "2026-11-22T08-00-00-000Z_omp-scratch")
        let nested = shelf.root.appendingPathComponent("-work-project/2026-11-20T10-00-00-000Z_omp-1")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: nested.appendingPathComponent("Subagent.jsonl"))

        let library = OmpLibrary(root: shelf.root.path)
        let page = try await library.page(after: nil)
        #expect(page.nextCursor == nil)
        #expect(page.rows.map(\.id) == ["omp-2", "omp-1"])
        #expect(page.rows.map(\.title) == ["Renamed by hand", "Why is the build slow?"])
        #expect(page.rows.last?.directory == "/work/project")
        #expect(page.rows.last?.updatedAt == date("2026-11-20T10:01:00.000Z"))
    }

    @Test("A chat is listed with the model and the thinking level its transcript opens on, and with the ones it ended up on once it was read whole")
    func listsWhatAChatRunsOn() async throws {
        let shelf = try OmpShelf()
        defer { shelf.cleanUp() }
        let file = try shelf.write(oneChat, name: "2026-11-20T10-00-00-000Z_omp-1")
        let library = OmpLibrary(root: shelf.root.path)
        let listed = try #require(try await library.page(after: nil).rows.first)
        #expect(listed.setting == AgentSetting(model: "local/small", effort: "high"))
        for number in 0..<60 {
            try shelf.append(asked("fill-\(number)", "more", at: "2026-12-04T09:00:00.000Z"), to: file)
        }
        try shelf.append(
            ["type": "model_change", "id": "m2", "model": "local/large", "timestamp": "2026-12-04T09:01:00.000Z"],
            to: file)
        try shelf.append(
            [
                "type": "thinking_level_change", "id": "l2", "thinkingLevel": "xhigh",
                "timestamp": "2026-12-04T09:01:00.000Z",
            ], to: file)
        #expect(try await library.page(after: nil).rows.first?.setting?.model == "local/small")
        let row = AgentConversations.Row(
            id: listed.id, agent: "omp", agentName: "Oh My Pi", directory: listed.directory, title: nil,
            updatedAt: Date())
        let transcript = await library.transcript(of: row)
        #expect(transcript?.model == "local/large" && transcript?.effort == "xhigh")
        #expect(
            try await library.page(after: nil).rows.first?.setting
                == AgentSetting(model: "local/large", effort: "xhigh"))
    }

    @Test("The agent signing a transcript as it stops moves no chat, and a new turn does")
    func exitRecordsMoveNothing() async throws {
        let shelf = try OmpShelf()
        defer { shelf.cleanUp() }
        let file = try shelf.write(oneChat, name: "2026-11-20T10-00-00-000Z_omp-1")
        let library = OmpLibrary(root: shelf.root.path)
        let before = try await library.page(after: nil).rows.first?.updatedAt
        try shelf.append(
            [
                "type": "custom_message", "customType": "eval-state-context", "id": "e1",
                "timestamp": "2026-12-04T09:07:51.000Z", "content": "state",
            ], to: file)
        try shelf.append(exit(at: "2026-12-04T09:07:52.000Z"), to: file)
        let signed = try await library.page(after: nil).rows.first?.updatedAt
        #expect(signed == before)
        try shelf.append(asked("u2", "and now?", at: "2026-12-04T09:10:00.000Z"), to: file)
        let moved = try await library.page(after: nil).rows.first?.updatedAt
        #expect(moved == date("2026-12-04T09:10:00.000Z"))
    }

    @Test("A transcript reads as messages that keep the agent's ids, times, model and cost")
    func readsATranscript() async throws {
        let shelf = try OmpShelf()
        defer { shelf.cleanUp() }
        let file = try shelf.write(oneChat, name: "2026-11-20T10-00-00-000Z_omp-1")
        let reading = OmpTranscript.read(atPath: file.path)
        #expect(reading.opening.sessionID == "omp-1")
        #expect(reading.opening.model == "local/small")
        #expect(reading.messages.map(\.id) == ["u-u1", "a-a1", "a-a2"])
        #expect(reading.messages.map(\.role) == [.user, .assistant, .assistant])
        #expect(reading.messages[0].parts == [.text("why is the build slow?\nlook at the linker")])
        #expect(reading.messages[0].createdAt == date("2026-11-20T10:00:05.000Z"))
        let first = reading.messages[1]
        #expect(first.model == "local/small")
        #expect(first.costUSD == 0.0125)
        #expect(first.usage == TokenCounts(input: 120, output: 30, cacheRead: 400, cacheWrite5m: 8, cacheWrite1h: 0))
        guard first.parts.count == 3, case .reasoning(let thought) = first.parts[0],
            case .text(let said) = first.parts[1], case .tool(let call) = first.parts[2]
        else {
            Issue.record("unexpected parts: \(first.parts)")
            return
        }
        #expect(thought == "start with timings")
        #expect(said == "Measuring first.")
        #expect(call.id == "call-1" && call.name == "bash" && call.status == .completed)
        #expect(call.output == "real 41s")
        #expect(call.input.contains("\"command\":\"time make\""))
        #expect(reading.messages[2].parts == [.text("Linking takes 38 of the 41 seconds.")])
        #expect(reading.activity.turnOpen == false)
        #expect(reading.activity.lastSaid == date("2026-11-20T10:01:00.000Z"))
        #expect(OmpTranscript.read(atPath: file.path) == reading)
    }

    @Test("A compaction is a seam with everything said before it still above, a failed answer keeps its reason, and a call cut off is stopped")
    func keepsSeamsFailuresAndCutOffCalls() async throws {
        let shelf = try OmpShelf()
        defer { shelf.cleanUp() }
        let rows =
            header("omp-3", at: "2026-11-23T10:00:00.000Z") + [
                asked("u1", "first", at: "2026-11-23T10:00:01.000Z"),
                answered("a1", [["type": "text", "text": "one"]], at: "2026-11-23T10:00:02.000Z"),
                [
                    "type": "compaction", "id": "k1", "timestamp": "2026-11-23T11:00:00.000Z",
                    "summary": "They said first.", "tokensBefore": 90_000, "tokensAfter": 4_000,
                ],
                asked("u2", "second", at: "2026-11-23T11:00:05.000Z"),
                answered("a2", [], stop: "error", at: "2026-11-23T11:00:06.000Z", failure: "429 limit reached"),
                asked("u3", "third", at: "2026-11-23T11:01:00.000Z"),
                answered(
                    "a3", [["type": "toolCall", "id": "call-9", "name": "bash", "arguments": ["command": "sleep 900"]]],
                    stop: "toolUse", at: "2026-11-23T11:01:02.000Z"),
                exit(at: "2026-11-23T11:02:00.000Z"),
            ]
        let file = try shelf.write(rows, name: "2026-11-23T10-00-00-000Z_omp-3")
        let reading = OmpTranscript.read(atPath: file.path)
        #expect(reading.messages.map(\.id) == ["u-u1", "a-a1", "c-k1", "u-u2", "a-a2", "u-u3", "a-a3"])
        guard case .compaction(let seam) = reading.messages[2].parts.first else {
            Issue.record("no seam")
            return
        }
        #expect(seam.summary == "They said first." && seam.tokensBefore == 90_000 && seam.tokensAfter == 4_000)
        #expect(reading.messages[4].error == "429 limit reached")
        #expect(reading.activity.wasCutOff)
        guard case .tool(let cut) = reading.messages[6].parts.first else {
            Issue.record("no call")
            return
        }
        #expect(cut.status == .stopped)

        let library = OmpLibrary(root: shelf.root.path)
        _ = try await library.page(after: nil)
        let row = AgentConversations.Row(
            id: "omp-3", agent: "omp", agentName: "Oh My Pi", directory: "/work/project", title: nil,
            updatedAt: Date())
        let transcript = await library.transcript(of: row)
        #expect(transcript?.messages == reading.messages)
        #expect(transcript?.title == "First")
        #expect(transcript?.model == "local/small")
    }

    @Test("A turn somebody is still running elsewhere leaves its call running")
    func leavesALiveCallRunning() async throws {
        let shelf = try OmpShelf()
        defer { shelf.cleanUp() }
        let rows =
            header("omp-4", at: "2026-11-24T10:00:00.000Z") + [
                asked("u1", "build it", at: "2026-11-24T10:00:01.000Z"),
                answered(
                    "a1", [["type": "toolCall", "id": "call-2", "name": "bash", "arguments": ["command": "make"]]],
                    stop: "toolUse", at: "2026-11-24T10:00:02.000Z"),
            ]
        let file = try shelf.write(rows, name: "2026-11-24T10-00-00-000Z_omp-4")
        let reading = OmpTranscript.read(atPath: file.path)
        guard case .tool(let call) = reading.messages.last?.parts.first else {
            Issue.record("no call")
            return
        }
        #expect(call.status == .running)
        #expect(reading.activity.turnOpen && !reading.activity.engineExited)
    }

    @Test("A conversation Oh My Pi moved to a new file is one chat, under the id it was first known by, read from its newest copy")
    func followsAMovedConversation() async throws {
        let shelf = try OmpShelf()
        defer { shelf.cleanUp() }
        try shelf.write(oneChat, name: "2026-11-20T10-00-00-000Z_omp-1")
        var moved = oneChat
        moved[1] = [
            "type": "session", "id": "omp-1b", "cwd": "/work/project", "timestamp": "2026-11-20T12:00:00.000Z",
            "continuationOf": "omp-1", "parentSession": "omp-1", "version": 3,
        ]
        moved += [
            asked("u9", "and the fix?", at: "2026-11-20T12:00:05.000Z"),
            answered("a9", [["type": "text", "text": "Use mold."]], at: "2026-11-20T12:00:09.000Z"),
        ]
        try shelf.write(moved, name: "2026-11-20T12-00-00-000Z_omp-1b")
        var again = moved
        again[1] = [
            "type": "session", "id": "omp-1c", "cwd": "/work/project", "timestamp": "2026-11-20T13:00:00.000Z",
            "continuationOf": "omp-1b", "version": 3,
        ]
        again.append(asked("u10", "thanks", at: "2026-11-20T13:00:05.000Z"))
        try shelf.write(again, name: "2026-11-20T13-00-00-000Z_omp-1c")
        try shelf.write(
            [
                ["type": "session", "id": "omp-orphan", "cwd": "/work/project", "timestamp": "2026-11-19T09:00:00.000Z",
                 "continuationOf": "omp-gone"],
                asked("u1", "left behind", at: "2026-11-19T09:00:01.000Z"),
            ], name: "2026-11-19T09-00-00-000Z_omp-orphan")

        let library = OmpLibrary(root: shelf.root.path)
        let page = try await library.page(after: nil)
        #expect(page.rows.map(\.id) == ["omp-1", "omp-orphan"])
        #expect(page.rows.first?.updatedAt == date("2026-11-20T13:00:05.000Z"))
        let row = AgentConversations.Row(
            id: "omp-1", agent: "omp", agentName: "Oh My Pi", directory: "/work/project", title: nil,
            updatedAt: Date())
        let transcript = await library.transcript(of: row)
        #expect(transcript?.messages.map(\.id) == ["u-u1", "a-a1", "a-a2", "u-u9", "a-a9", "u-u10"])
        #expect(await library.sessionToResume("omp-1") == "omp-1c")
        #expect(await library.sessionToResume("omp-orphan") == "omp-orphan")
        #expect(await library.sessionToResume("omp-unknown") == "omp-unknown")
    }

    @Test("The sessions directory follows where Oh My Pi's own settings put it")
    func findsTheSessionsDirectory() {
        #expect(OmpLibrary.sessionsDirectory(home: "/home/a", environment: [:]) == "/home/a/.omp/agent/sessions")
        #expect(
            OmpLibrary.sessionsDirectory(home: "/home/a", environment: ["PI_CONFIG_DIR": ".pi"])
                == "/home/a/.pi/agent/sessions")
        #expect(
            OmpLibrary.sessionsDirectory(home: "/home/a", environment: ["PI_CODING_AGENT_DIR": "/data/agent"])
                == "/data/agent/sessions")
    }
}
