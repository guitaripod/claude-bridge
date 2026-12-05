import Foundation
import Testing

@testable import tailscode_server

/// A machine with one agent that keeps conversations of its own: the fixture in
/// `Fixtures/fake-acp-library.py`, whose library is a file the test writes, so a conversation
/// "continued somewhere else" is the test writing to that file.
private struct LibraryMachine {
    let root: URL
    let library: URL
    let store: SessionStore
    let agents: AgentService
    let conversations: AgentConversations

    init(_ sessions: [String: [String: Any]]) async throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("library-tests-\(UUID().uuidString)", isDirectory: true)
        let agentsDirectory = root.appendingPathComponent("agents")
        try FileManager.default.createDirectory(at: agentsDirectory, withIntermediateDirectories: true)
        library = root.appendingPathComponent("library.json")
        try JSONSerialization.data(withJSONObject: sessions).write(to: library)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/fake-acp-library.py").path
        var ledger = AgentLedger()
        ledger.added = ["library"]
        ledger.custom["library"] = AgentLedger.CustomAgent(
            name: "Library", command: "python3", args: [fixture, library.path])
        ledger.probes["library"] = AgentLedger.Probe(
            state: "ready", checkedAt: Date(), version: "1.2.3",
            models: [.init(id: "fast", name: "Fast")], currentModel: "fast", efforts: [],
            failure: nil, authMethods: [], forksSessions: true)
        ledger.write(to: agentsDirectory.appendingPathComponent("state.json"))
        agents = AgentService(home: NSHomeDirectory(), stateDirectory: root, fetchRegistry: { nil })
        let runner = ClaudeRunner(claudePath: "/bin/false", workdir: root.path, permissionMode: "default")
        store = SessionStore(
            runner: runner,
            defaults: MachineDefaults(modelOverride: "sonnet", effortOverride: "medium", home: root.path),
            storeURL: root.appendingPathComponent("sessions.json"), projectsDir: root.path)
        await store.attach(agents: agents)
        conversations = AgentConversations(agents: agents, workdir: root.path, stateDirectory: root)
    }

    func read() throws -> [String: [String: Any]] {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: library))
        return object as? [String: [String: Any]] ?? [:]
    }

    /// Writes a turn into a conversation the way another client of the agent would have.
    func continueElsewhere(_ id: String, said: String, answer: String?, at date: String) throws {
        var all = try read()
        var session = all[id] ?? [:]
        var turns = session["turns"] as? [[String: Any]] ?? []
        var turn: [String: Any] = ["id": "t\(turns.count + 1)", "said": said]
        if let answer { turn["answer"] = answer }
        turns.append(turn)
        session["turns"] = turns
        session["updatedAt"] = date
        all[id] = session
        try JSONSerialization.data(withJSONObject: all).write(to: library)
    }

    func cleanUp() async {
        await store.shutdownProcesses()
        await conversations.shutdown()
        try? FileManager.default.removeItem(at: root)
    }
}

private func conversation(
    _ title: String, at date: String, cwd: String = "/work/project", turns: [[String: Any]]
) -> [String: Any] {
    ["title": title, "cwd": cwd, "updatedAt": date, "turns": turns]
}

private func turn(_ id: String, _ said: String, _ answer: String, command: String? = nil) -> [String: Any] {
    var turn: [String: Any] = ["id": id, "said": said, "answer": answer, "thought": "considering \(said)"]
    if let command { turn["command"] = command }
    return turn
}

private func until(_ limit: Duration, _ condition: @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(25))
    }
}

private func text(of message: Message) -> String {
    message.parts.compactMap { part -> String? in
        if case .text(let value) = part { return value }
        return nil
    }.joined()
}

private func said(_ id: String, _ role: Role, _ words: String) -> Message {
    Message(id: id, role: role, parts: [.text(words)], createdAt: Date(timeIntervalSince1970: 1_800_000_000))
}

private var threeChats: [String: [String: Any]] {
    [
        "lib-a": conversation(
            "Alpha", at: "2026-12-01T10:00:00.000Z",
            turns: [
                turn("t1", "first question", "first answer", command: "ls"),
                turn("t2", "second question", "second answer"),
            ]),
        "lib-b": conversation("Beta", at: "2026-12-02T10:00:00.000Z", turns: [turn("t1", "hello", "hi")]),
        "lib-c": conversation("Gamma", at: "2026-12-03T10:00:00.000Z", turns: [turn("t1", "one", "two")]),
    ]
}

/// An agent's record of which sessions it started for subagents, as a test writes it.
private struct ScriptedFamily: AgentFamily {
    let found: [AgentChild]

    var settings: [String: AgentSetting] = [:]

    func record() async throws -> AgentRecord { AgentRecord(children: found, settings: settings) }
}

@Suite("An agent's own conversations", .serialized)
struct AgentConversationsTests {

    @Test("A session the agent started for a subagent is no chat of the person's: it leaves the list and is read under the conversation that started it")
    func keepsSubagentsUnderTheirConversation() async throws {
        var chats = threeChats
        chats["lib-kid"] = conversation(
            "Explore the repo", at: "2026-12-03T11:00:00.000Z",
            turns: [turn("t1", "look around", "found it")])
        let machine = try await LibraryMachine(chats)
        await machine.conversations.refresh(newestOnly: false)
        #expect(
            await machine.conversations.summaries(excluding: [], hidden: []).count == 4,
            "an agent that keeps no such record lists every session as a conversation")
        let kid = AgentChild(
            id: "lib-kid", parent: "lib-a", kind: "explore",
            startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        await machine.conversations.use { _ in ScriptedFamily(found: [kid]) }
        await machine.conversations.refresh(newestOnly: false)
        let rows = await machine.conversations.summaries(excluding: [], hidden: [])
        #expect(Set(rows.map(\.id)) == ["lib-a", "lib-b", "lib-c"])
        #expect(await machine.conversations.conversation("lib-kid") == nil)

        let quiet = await machine.conversations.subagents(of: "lib-a", running: false)
        #expect(quiet.map(\.id) == ["lib-kid"] && quiet.first?.title == "Explore the repo")
        #expect(quiet.first?.agentType == "explore" && quiet.first?.startedAt == kid.startedAt)
        #expect(quiet.first?.active == false && quiet.first?.completed == true)
        let changed = try #require(quiet.first?.updatedAt)
        let working = await machine.conversations.subagents(
            of: "lib-a", running: true, now: changed.addingTimeInterval(5))
        #expect(working.first?.active == true && working.first?.completed == false)
        let stilled = await machine.conversations.subagents(
            of: "lib-a", running: true, now: changed.addingTimeInterval(120))
        #expect(stilled.first?.active == false, "a session that stopped changing is done, whatever the turn does")
        #expect(await machine.conversations.subagents(of: "lib-b", running: true).isEmpty)

        let messages = try #require(await machine.conversations.subagentMessages("lib-kid", of: "lib-a"))
        #expect(messages.map(\.role) == [.user, .assistant] && text(of: messages[1]) == "found it")
        #expect(await machine.conversations.subagentMessages("lib-kid", of: "lib-b") == nil)
        #expect(await machine.conversations.subagentMessages("lib-b", of: "lib-a") == nil)
        await machine.cleanUp()
    }

    @Test("A subagent started while the list is watched is placed by the next look at the newest page, and never shows as a chat")
    func placesANewSubagentOnTheNewestPage() async throws {
        let machine = try await LibraryMachine(threeChats)
        let first = AgentChild(id: "lib-kid", parent: "lib-c", kind: "general", startedAt: nil)
        await machine.conversations.use { _ in ScriptedFamily(found: [first]) }
        await machine.conversations.refresh(newestOnly: false)
        var all = try machine.read()
        all["lib-kid"] = conversation(
            "Run the tests", at: "2026-12-03T12:00:00.000Z", turns: [turn("t1", "run them", "green")])
        try JSONSerialization.data(withJSONObject: all).write(to: machine.library)
        await machine.conversations.refresh(newestOnly: true)
        let rows = await machine.conversations.summaries(excluding: [], hidden: [])
        #expect(Set(rows.map(\.id)) == ["lib-a", "lib-b", "lib-c"])
        #expect(await machine.conversations.subagents(of: "lib-c", running: false).map(\.id) == ["lib-kid"])
        all["lib-kid"] = nil
        try JSONSerialization.data(withJSONObject: all).write(to: machine.library)
        await machine.conversations.refresh(newestOnly: false)
        #expect(
            await machine.conversations.subagents(of: "lib-c", running: false).isEmpty,
            "a subagent's session deleted elsewhere is gone here too")
        await machine.cleanUp()
    }

    @Test("A conversation nobody opened here is listed with the model and the thinking level its agent's own record names, and a look at the newest page keeps them")
    func listsWhatAConversationRunsOn() async throws {
        let machine = try await LibraryMachine(threeChats)
        let record = ScriptedFamily(
            found: [],
            settings: [
                "lib-a": AgentSetting(model: "door/deepseek-v4.1-flash", effort: "max"),
                "lib-b": AgentSetting(model: "door/kimi-k2", effort: nil),
            ])
        await machine.conversations.use { _ in record }
        await machine.conversations.refresh(newestOnly: false)
        func listed() async -> [String: SessionSummary] {
            let rows = await machine.conversations.summaries(excluding: [], hidden: [])
            return Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        }
        var rows = await listed()
        #expect(rows["lib-a"]?.model == "library/door/deepseek-v4.1-flash" && rows["lib-a"]?.effort == "max")
        #expect(rows["lib-b"]?.model == "library/door/kimi-k2" && rows["lib-b"]?.effort == "")
        #expect(rows["lib-c"]?.model == "library/default", "a session its agent's record says nothing of names no model")

        await machine.conversations.use { _ in ScriptedFamily(found: []) }
        try machine.continueElsewhere("lib-a", said: "again", answer: "sure", at: "2026-12-05T10:00:00.000Z")
        await machine.conversations.refresh(newestOnly: true)
        rows = await listed()
        #expect(rows["lib-a"]?.model == "library/door/deepseek-v4.1-flash" && rows["lib-a"]?.effort == "max")

        let opened = try #require(await machine.conversations.conversation("lib-a"))
        #expect(opened.model == "library/door/deepseek-v4.1-flash" && opened.effort == "max")
        await machine.cleanUp()
    }

    @Test("A conversation whose agent keeps no record of what it runs on is listed with the model it was opened on, as the opened conversation is")
    func listsTheModelAConversationWasOpenedOn() async throws {
        let machine = try await LibraryMachine(threeChats)
        await machine.conversations.refresh(newestOnly: false)
        let opened = try #require(await machine.conversations.conversation("lib-a"))
        #expect(opened.model == "library/fast")
        await machine.conversations.refresh(newestOnly: false)
        let rows = await machine.conversations.summaries(excluding: [], hidden: [])
        #expect(rows.first { $0.id == "lib-a" }?.model == "library/fast")
        #expect(rows.first { $0.id == "lib-b" }?.model == "library/default")
        await machine.cleanUp()
    }

    @Test("Every conversation the agent holds is listed under the agent's own id, across pages")
    func listsAcrossPages() async throws {
        let machine = try await LibraryMachine(threeChats)
        await machine.conversations.refresh(newestOnly: false)
        let rows = await machine.conversations.summaries(excluding: [], hidden: [])
            .sorted { $0.updatedAt > $1.updatedAt }
        #expect(rows.map(\.id) == ["lib-c", "lib-b", "lib-a"])
        #expect(rows.map(\.title) == ["Gamma", "Beta", "Alpha"])
        #expect(rows.allSatisfy { $0.imported == true && $0.agent == "library" && $0.agentName == "Library" })
        #expect(rows.first?.directory == "/work/project")
        #expect(rows.first?.model == "library/default")
        let fewer = await machine.conversations.summaries(excluding: ["lib-b"], hidden: ["lib-c"])
        #expect(fewer.map(\.id) == ["lib-a"])
        await machine.cleanUp()
    }

    @Test("A chat its agent left unnamed is named by what was first said in it once it is opened, and the name is kept")
    func namesTheUnnamed() async throws {
        var chats = threeChats
        chats["lib-d"] = conversation(
            "", at: "2026-12-04T10:00:00.000Z",
            turns: [turn("t1", "fix the flaky login test please", "done")])
        chats["lib-e"] = conversation("", at: "2026-12-04T09:00:00.000Z", turns: [])
        let machine = try await LibraryMachine(chats)
        await machine.conversations.refresh(newestOnly: false)
        func titles(_ conversations: AgentConversations) async -> [String: String] {
            let rows = await conversations.summaries(excluding: [], hidden: [])
            return Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.title) })
        }
        #expect(await titles(machine.conversations)["lib-d"] == "Untitled chat")
        let opened = await machine.conversations.conversation("lib-d")
        #expect(opened?.title == "Fix the flaky login test please")
        _ = await machine.conversations.conversation("lib-e")
        let named = await titles(machine.conversations)
        #expect(named["lib-d"] == "Fix the flaky login test please")
        #expect(named["lib-e"] == "Untitled chat")
        #expect(named["lib-a"] == "Alpha")

        let restarted = AgentConversations(
            agents: machine.agents, workdir: machine.root.path, stateDirectory: machine.root)
        await restarted.refresh(newestOnly: false)
        #expect(await titles(restarted)["lib-d"] == "Fix the flaky login test please")
        await restarted.shutdown()
        await machine.cleanUp()
    }

    @Test("A proof's own session is not somebody's chat, and a conversation deleted elsewhere leaves the list")
    func listFollowsTheAgent() async throws {
        var chats = threeChats
        let machine = try await LibraryMachine(chats)
        chats["lib-probe"] = conversation(
            "Probe", at: "2026-12-04T10:00:00.000Z", cwd: machine.agents.probePath, turns: [])
        chats["lib-b"] = nil
        try JSONSerialization.data(withJSONObject: chats).write(to: machine.library)
        await machine.conversations.refresh(newestOnly: false)
        let ids = await machine.conversations.summaries(excluding: [], hidden: []).map(\.id).sorted()
        #expect(ids == ["lib-a", "lib-c"])
        chats["lib-c"] = nil
        try JSONSerialization.data(withJSONObject: chats).write(to: machine.library)
        await machine.conversations.refresh(newestOnly: false)
        #expect(await machine.conversations.summaries(excluding: [], hidden: []).map(\.id) == ["lib-a"])
        await machine.cleanUp()
    }

    @Test("Opening a conversation reads its history as the messages a live turn would have left")
    func readsHistory() async throws {
        let machine = try await LibraryMachine(threeChats)
        await machine.conversations.refresh(newestOnly: false)
        let session = try #require(await machine.conversations.conversation("lib-a"))
        #expect(session.id == "lib-a")
        #expect(session.agentSessionID == "lib-a")
        #expect(session.imported == true)
        #expect(session.title == "Alpha")
        #expect(session.messages.map(\.role) == [.user, .assistant, .user, .assistant])
        #expect(session.messages.map(\.id) == ["t1-u", "t1-a", "t2-u", "t2-a"])
        #expect(text(of: session.messages[0]) == "first question")
        #expect(text(of: session.messages[1]) == "first answer")
        let first = session.messages[1]
        #expect(
            first.parts.contains { part in
                if case .reasoning(let value) = part { return value == "considering first question" }
                return false
            })
        let call = first.parts.compactMap { part -> ToolCall? in
            if case .tool(let call) = part { return call }
            return nil
        }.first
        #expect(call?.name == "Bash")
        #expect(call?.status == .completed)
        let again = try #require(await machine.conversations.conversation("lib-a"))
        #expect(again.messages == session.messages)
        #expect(await machine.conversations.conversation("lib-zzz") == nil)
        await machine.cleanUp()
    }

    @Test("A message sent into a found conversation carries on the agent's own session")
    func continuesTheAgentsSession() async throws {
        let machine = try await LibraryMachine(threeChats)
        await machine.conversations.refresh(newestOnly: false)
        let found = try #require(await machine.conversations.conversation("lib-a"))
        _ = await machine.store.adopt(found)
        let outcome = await machine.store.send(
            "lib-a", request: SendRequest(text: "third question", model: "library/fast"))
        #expect(outcome == .started)
        try await until(.seconds(20)) { await !machine.store.hasQueuedOrRunningTurn("lib-a") }
        let stored = try #require(await machine.store.get("lib-a"))
        #expect(stored.agentSessionID == "lib-a")
        #expect(text(of: try #require(stored.messages.last)) == "turn 3 heard: third question")
        #expect(stored.messages.count == 6)
        #expect(try machine.read().count == 3)
        let (claimed, hidden) = await machine.store.excludedTranscriptIDs()
        await machine.conversations.refresh(newestOnly: false)
        let listed = await machine.conversations.summaries(excluding: claimed, hidden: hidden).map(\.id)
        #expect(listed.sorted() == ["lib-b", "lib-c"])
        await machine.cleanUp()
    }

    @Test("A turn somebody took elsewhere is added to the conversation, and the turns taken here are kept")
    func mergesWhatWasSaidElsewhere() async throws {
        let machine = try await LibraryMachine(threeChats)
        await machine.conversations.refresh(newestOnly: false)
        _ = await machine.store.adopt(try #require(await machine.conversations.conversation("lib-b")))
        _ = await machine.store.send("lib-b", request: SendRequest(text: "from the app", model: "library/fast"))
        try await until(.seconds(20)) { await !machine.store.hasQueuedOrRunningTurn("lib-b") }
        let before = try #require(await machine.store.get("lib-b"))
        #expect(before.messages.count == 4)
        let ownTurn = before.messages[2].id

        await machine.conversations.refresh(newestOnly: false)
        let settled = try #require(await machine.conversations.row("lib-b"))
        await machine.store.noteAgentDates(["lib-b": settled.updatedAt])
        #expect(await !machine.store.agentCopyMoved("lib-b", to: settled.updatedAt))

        try machine.continueElsewhere(
            "lib-b", said: "from the terminal", answer: "terminal answer", at: "2031-01-01T00:00:00.000Z")
        await machine.conversations.noteInterest()
        await machine.conversations.refresh(newestOnly: true)
        let moved = try #require(await machine.conversations.row("lib-b"))
        #expect(await machine.store.agentCopyMoved("lib-b", to: moved.updatedAt))
        let listed = await machine.store.list(agentDates: await machine.conversations.dates())
        #expect(listed.first { $0.id == "lib-b" }?.updatedAt == moved.updatedAt)

        let history = try #require(await machine.conversations.history(of: "lib-b"))
        #expect(await machine.store.mergeAgentHistory("lib-b", history))
        let after = try #require(await machine.store.get("lib-b"))
        #expect(after.messages.count == 6)
        #expect(after.messages[2].id == ownTurn)
        #expect(text(of: after.messages[4]) == "from the terminal")
        #expect(text(of: after.messages[5]) == "terminal answer")
        #expect(after.updatedAt == moved.updatedAt)
        #expect(await !machine.store.agentCopyMoved("lib-b", to: moved.updatedAt))
        #expect(await !machine.store.mergeAgentHistory("lib-b", history))
        #expect(await machine.store.liveTurnMessage("lib-b") == nil)
        await machine.cleanUp()
    }

    @Test("A fork of an agent's conversation branches the agent's own session")
    func forkBranchesTheAgentsSession() async throws {
        let machine = try await LibraryMachine(threeChats)
        await machine.conversations.refresh(newestOnly: false)
        #expect(await machine.conversations.forks("library"))
        _ = await machine.store.adopt(try #require(await machine.conversations.conversation("lib-a")))
        let fork = try #require(await machine.store.fork("lib-a"))
        #expect(fork.agent == "library")
        #expect(fork.agentForkOf == "lib-a")
        #expect(fork.agentSessionID == nil)
        #expect(fork.messages.count == 4)
        _ = await machine.store.send(fork.id, request: SendRequest(text: "down the branch", model: "library/fast"))
        try await until(.seconds(20)) { await !machine.store.hasQueuedOrRunningTurn(fork.id) }
        let branched = try #require(await machine.store.get(fork.id))
        let branch = try #require(branched.agentSessionID)
        #expect(branch.hasPrefix("lib-fork-"))
        #expect(branched.agentForkOf == nil)
        #expect(text(of: try #require(branched.messages.last)) == "turn 3 heard: down the branch")
        let library = try machine.read()
        #expect((library["lib-a"]?["turns"] as? [[String: Any]])?.count == 2)
        #expect((library[branch]?["turns"] as? [[String: Any]])?.count == 3)
        await machine.cleanUp()
    }

    @Test("Deleting a conversation deletes the agent's own copy, so it does not come back")
    func deleteReachesTheAgent() async throws {
        let machine = try await LibraryMachine(threeChats)
        await machine.conversations.refresh(newestOnly: false)
        _ = await machine.store.adopt(try #require(await machine.conversations.conversation("lib-a")))
        #expect(await machine.store.agentCopies(of: "lib-a") == ["lib-a"])
        #expect(await machine.conversations.delete("lib-a"))
        #expect(try machine.read()["lib-a"] == nil)
        await machine.conversations.refresh(newestOnly: false)
        #expect(await machine.conversations.row("lib-a") == nil)
        #expect(await !machine.conversations.delete("lib-zzz"))
        await machine.cleanUp()
    }
}

@Suite("Replayed history")
struct AcpReplayTests {
    private func update(_ body: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["sessionId": "s", "update": body])
    }

    @Test("Each thing the person said is a message, and all the agent did before the next is one answer")
    func foldsTurns() {
        let date = Date(timeIntervalSince1970: 1_796_372_550)
        let outcome = AcpReplay.fold(
            [
                update(["sessionUpdate": "user_message_chunk", "messageId": "u1", "content": ["type": "text", "text": "do "]]),
                update(["sessionUpdate": "user_message_chunk", "messageId": "u1", "content": ["type": "text", "text": "it"]]),
                update(["sessionUpdate": "agent_thought_chunk", "messageId": "a1:reasoning:0", "content": ["type": "text", "text": "hmm"]]),
                update(["sessionUpdate": "agent_message_chunk", "messageId": "a1", "content": ["type": "text", "text": "step one"]]),
                update([
                    "sessionUpdate": "tool_call", "toolCallId": "c1", "kind": "execute", "title": "ls", "status": "pending",
                    "rawInput": ["command": "ls"],
                ]),
                update(["sessionUpdate": "agent_message_chunk", "messageId": "a2", "content": ["type": "text", "text": "done"]]),
                update(["sessionUpdate": "session_info_update", "title": " Named "]),
                update(["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "again"]]),
                update(["sessionUpdate": "available_commands_update", "availableCommands": []]),
            ], sessionID: "s", at: date)
        #expect(outcome.title == "Named")
        #expect(outcome.messages.map(\.role) == [.user, .assistant, .user])
        #expect(outcome.messages.map(\.id) == ["u1", "a1", "s#u1"])
        #expect(text(of: outcome.messages[0]) == "do it")
        #expect(text(of: outcome.messages[1]) == "step onedone")
        let call = outcome.messages[1].parts.compactMap { part -> ToolCall? in
            if case .tool(let call) = part { return call }
            return nil
        }.first
        #expect(call?.name == "Bash")
        #expect(call?.status != .running)
        #expect(outcome.messages.allSatisfy { $0.createdAt == date })
    }

    @Test("A picture the person sent is kept once, however often the history is read")
    func keepsPictures() {
        let kept = LockedCount()
        let picture = Data([1, 2, 3]).base64EncodedString()
        let updates = [
            update([
                "sessionUpdate": "user_message_chunk", "messageId": "u1",
                "content": ["type": "image", "mimeType": "image/png", "data": picture],
            ]),
            update(["sessionUpdate": "user_message_chunk", "messageId": "u1", "content": ["type": "text", "text": "what is this"]]),
        ]
        let outcome = AcpReplay.fold(updates, sessionID: "s", at: Date()) { mime, data in
            kept.add()
            return FileRef(path: "/tmp/p.png", mime: mime, filename: "p.png", url: "/attachments/s/p.png")
        }
        #expect(kept.value == 1)
        #expect(outcome.messages.count == 1)
        #expect(outcome.messages[0].parts.count == 2)
        #expect(text(of: outcome.messages[0]) == "what is this")
    }

    @Test("opencode's message ids say when the message was written")
    func opencodeDates() throws {
        let last = Date(timeIntervalSince1970: 1_796_372_550.819)
        let written = try #require(AcpReplay.opencodeDate(ofMessage: "msg_240254d85001bXhQ0uk3DVkvj4", near: last))
        #expect(abs(written.timeIntervalSince1970 - 1_796_372_516.229) < 0.001)
        #expect(AcpReplay.opencodeDate(ofMessage: "f4759707-aca1-443f-98af-b253b628917e", near: last) == nil)
        #expect(AcpReplay.opencodeDate(ofMessage: "msg_short", near: last) == nil)
        let outcome = AcpReplay.fold(
            [
                update([
                    "sessionUpdate": "user_message_chunk", "messageId": "msg_240254d85001bXhQ0uk3DVkvj4",
                    "content": ["type": "text", "text": "hi"],
                ])
            ], sessionID: "s", at: last)
        #expect(outcome.messages.first?.createdAt == written)
    }
}

@Suite("Merging an agent's copy")
struct AgentHistoryMergeTests {
    @Test("A transcript only ever read from the agent is replaced by the new reading")
    func replacesAReading() {
        let held = [said("u1", .user, "one"), said("a1", .assistant, "partial")]
        let read = [said("u1", .user, "one"), said("a1", .assistant, "partial and the rest"), said("u2", .user, "two")]
        #expect(AgentHistoryMerge.merged(held: held, read: read) == read)
        #expect(AgentHistoryMerge.merged(held: read, read: read) == nil)
        #expect(AgentHistoryMerge.merged(held: [], read: read) == read)
        #expect(AgentHistoryMerge.merged(held: held, read: []) == nil)
    }

    @Test("Turns taken here are kept as they are, and only what followed them elsewhere is added")
    func addsTheTail() {
        let held = [
            said("u1", .user, "one"), said("a1", .assistant, "answer one"),
            said("B-U", .user, "continue"), said("B-A", .assistant, "the bridge's own record"),
        ]
        let read = [
            said("u1", .user, "one"), said("a1", .assistant, "answer one"),
            said("u2", .user, "continue\n\n[attached: /tmp/a.png]"), said("a2", .assistant, "the agent's record"),
            said("u3", .user, "continue"), said("a3", .assistant, "said in the terminal"),
        ]
        let merged = AgentHistoryMerge.merged(held: held, read: read)
        #expect(merged?.map(\.id) == ["u1", "a1", "B-U", "B-A", "u3", "a3"])
    }

    @Test("The same words said twice name the right turn, and an unanswered turn takes the agent's answer")
    func repeatedWordsAndOpenTurns() {
        let held = [
            said("B1", .user, "continue"), said("B2", .assistant, "first"),
            said("B3", .user, "continue"),
        ]
        let read = [
            said("u1", .user, "continue"), said("a1", .assistant, "first"),
            said("u2", .user, "continue"), said("a2", .assistant, "second"),
            said("u3", .user, "continue"), said("a3", .assistant, "third"),
        ]
        let merged = AgentHistoryMerge.merged(held: held, read: read)
        #expect(merged?.map(\.id) == ["B1", "B2", "B3", "a2", "u3", "a3"])
        let nothingNew = [
            said("u1", .user, "continue"), said("a1", .assistant, "first"), said("u2", .user, "continue"),
        ]
        #expect(AgentHistoryMerge.merged(held: held, read: nothingNew) == nil)
        let unrelated = [said("x", .user, "a brief of what came before"), said("y", .assistant, "ok")]
        #expect(AgentHistoryMerge.merged(held: held, read: unrelated) == nil)
    }
}

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
