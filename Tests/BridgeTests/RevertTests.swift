import Foundation
import Testing

@testable import tailscode_server

/// An agent's own record of one conversation, scripted: what it holds of the person's messages,
/// what it does when asked to wind back, and everything it was asked.
private actor ScriptedRewinder: AgentRewinder {
    var held: [AgentPrompt] = []
    var standingAt: String?
    var files: [SessionRevert.File] = []
    var failure: AgentRewindFailure?
    var pause: Duration = .zero
    private(set) var asked: [String] = []

    func hold(_ prompts: [AgentPrompt]) { held = prompts }
    func stand(at messageID: String?) { standingAt = messageID }
    func putBack(_ files: [SessionRevert.File]) { self.files = files }
    func fail(_ words: String?) { failure = words.map(AgentRewindFailure.init(words:)) }
    func pause(for duration: Duration) { pause = duration }

    func isAvailable() async -> Bool { true }

    func prompts(in sessionID: String, since: Date) async throws -> [AgentPrompt] {
        asked.append("prompts")
        return held.filter { $0.createdAt >= since }
    }

    func rewind(_ sessionID: String, to messageID: String) async throws -> [SessionRevert.File] {
        asked.append("rewind \(messageID)")
        try await Task.sleep(for: pause)
        if let failure { throw failure }
        standingAt = messageID
        return files
    }

    func restore(_ sessionID: String) async throws {
        asked.append("restore")
        if let failure { throw failure }
        standingAt = nil
    }

    func standing(in sessionID: String) async throws -> String? {
        asked.append("standing")
        return standingAt
    }
}

private actor EventLog {
    private(set) var events: [BridgeEvent] = []
    func add(_ event: BridgeEvent) { events.append(event) }

    /// The events that are about a revert or a message of the person's, as short words.
    var story: [String] {
        events.compactMap { event in
            switch event {
            case .revert(let revert): return revert.map { "revert \($0.messageID)" } ?? "revert undone"
            case .revertCommitted(let messageID): return "final \(messageID)"
            case .messageUpserted(let message) where message.role == .user: return "said \(message.id)"
            default: return nil
            }
        }
    }
}

private func until(_ limit: Duration, _ condition: @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    Issue.record("the wait ran out")
}

private func words(_ message: Message) -> String {
    AgentPromptMatch.text(of: message)
}

/// A conversation with a scripted agent, two exchanges long, whose agent can wind it back.
private struct WoundConversation {
    let machine: ScriptedAgentMachine
    let rewinder = ScriptedRewinder()
    let id: String
    let log = EventLog()
    let reader: Task<Void, Never>

    init(agent: String = "fake", turns: [String] = ["PLAIN one", "PLAIN two"]) async throws {
        machine = try await ScriptedAgentMachine(agent: agent)
        let rewinder = rewinder
        await machine.store.windBack { _ in rewinder }
        id = await machine.begin()
        for turn in turns {
            await machine.say(turn, in: id)
            try await machine.settled(id)
        }
        let log = log
        let subscription = await machine.store.broadcaster(for: id).subscribe()
        reader = Task { for await event in subscription.stream { await log.add(event) } }
        try await holdWhatWasSaid()
    }

    /// Gives the agent a record of everything the person has said so far, under ids of its own.
    func holdWhatWasSaid() async throws {
        let prompts = try await prompts()
        await rewinder.hold(
            prompts.enumerated().map { index, message in
                AgentPrompt(
                    id: "msg_\(index + 1)", text: words(message),
                    createdAt: message.createdAt.addingTimeInterval(0.2))
            })
    }

    func prompts() async throws -> [Message] {
        try await machine.session(id).messages.filter { $0.role == .user }
    }

    func said() async throws -> [String] {
        try await machine.session(id).messages.map { "\($0.role.rawValue): \(words($0))" }
    }

    func cleanUp() async {
        reader.cancel()
        await machine.cleanUp()
    }
}

@Suite("Winding a conversation with an agent back", .serialized)
struct RevertTests {
    static let putBack = [
        SessionRevert.File(path: "b.txt", change: "deleted", additions: 0, deletions: 1, patch: "-B")
    ]

    @Test("a revert sets the message and what followed aside, keeps them, and tells every client")
    func stands() async throws {
        let chat = try await WoundConversation()
        await chat.rewinder.putBack(Self.putBack)
        let second = try await chat.prompts()[1]

        let outcome = await chat.machine.store.revert(chat.id, to: second.id)

        let standing = SessionRevert(messageID: second.id, files: Self.putBack, agentMessageID: "msg_2")
        #expect(outcome == .reverted(standing))
        let session = try await chat.machine.session(chat.id)
        #expect(session.revert == standing)
        #expect(try await chat.said() == ["user: PLAIN one", "assistant: plain: PLAIN one", "user: PLAIN two", "assistant: plain: PLAIN two"])
        #expect(await chat.rewinder.asked == ["prompts", "rewind msg_2"])
        #expect(await chat.machine.store.canRevert(session))
        try await until(.seconds(5)) { await chat.log.story == ["revert \(second.id)"] }
        await chat.cleanUp()
    }

    @Test("a restore brings everything back into effect")
    func restores() async throws {
        let chat = try await WoundConversation()
        let second = try await chat.prompts()[1]
        _ = await chat.machine.store.revert(chat.id, to: second.id)

        #expect(await chat.machine.store.restoreRevert(chat.id) == .restored)

        #expect(try await chat.machine.session(chat.id).revert == nil)
        #expect(try await chat.said().count == 4)
        #expect(await chat.rewinder.asked.last == "restore")
        #expect(await chat.rewinder.standingAt == nil)
        try await until(.seconds(5)) { await chat.log.story == ["revert \(second.id)", "revert undone"] }
        #expect(await chat.machine.store.restoreRevert(chat.id) == .restored)
        #expect(await chat.rewinder.asked.filter { $0 == "restore" }.count == 1)
        await chat.cleanUp()
    }

    @Test("the next message makes a revert final: what was set aside leaves the transcript first")
    func nextMessageMakesItFinal() async throws {
        let chat = try await WoundConversation()
        let second = try await chat.prompts()[1]
        _ = await chat.machine.store.revert(chat.id, to: second.id)

        await chat.machine.say("PLAIN three", in: chat.id)
        try await chat.machine.settled(chat.id)

        let session = try await chat.machine.session(chat.id)
        #expect(session.revert == nil)
        #expect(try await chat.said() == ["user: PLAIN one", "assistant: plain: PLAIN one", "user: PLAIN three", "assistant: plain: PLAIN three"])
        let third = try #require(session.messages.last { $0.role == .user })
        try await until(.seconds(5)) {
            await chat.log.story == ["revert \(second.id)", "final \(second.id)", "said \(third.id)"]
        }
        await chat.cleanUp()
    }

    @Test("a second revert further back replaces the first, and one to the first message empties the conversation")
    func furtherBack() async throws {
        let chat = try await WoundConversation()
        let prompts = try await chat.prompts()
        _ = await chat.machine.store.revert(chat.id, to: prompts[1].id)

        let outcome = await chat.machine.store.revert(chat.id, to: prompts[0].id)

        #expect(outcome == .reverted(SessionRevert(messageID: prompts[0].id, files: [], agentMessageID: "msg_1")))
        await chat.machine.say("PLAIN again", in: chat.id)
        try await chat.machine.settled(chat.id)
        #expect(try await chat.said() == ["user: PLAIN again", "assistant: plain: PLAIN again"])
        #expect(try await chat.machine.session(chat.id).title == "PLAIN again")
        await chat.cleanUp()
    }

    @Test("only one of the person's own messages, held by an agent that can, is wound back to")
    func refusals() async throws {
        let chat = try await WoundConversation()
        let store = chat.machine.store
        let session = try await chat.machine.session(chat.id)
        let answer = try #require(session.messages.last { $0.role == .assistant })
        let second = try await chat.prompts()[1]

        #expect(await store.revert("nowhere", to: second.id) == .unknownSession)
        #expect(await store.revert(chat.id, to: answer.id) == .refused(SessionStore.revertNotAPrompt))
        #expect(await store.revert(chat.id, to: "no such message") == .refused(SessionStore.revertNotAPrompt))

        await chat.rewinder.hold([])
        #expect(await store.revert(chat.id, to: second.id) == .refused(SessionStore.revertNotHeld))
        #expect(await chat.rewinder.asked.contains { $0.hasPrefix("rewind") } == false)

        try await chat.holdWhatWasSaid()
        await chat.rewinder.fail("opencode: Message not found: msg_2")
        #expect(await store.revert(chat.id, to: second.id) == .refused("opencode: Message not found: msg_2"))
        #expect(try await chat.machine.session(chat.id).revert == nil)

        let plain = await store.create(CreateRequest(directory: chat.machine.root.path))
        #expect(await store.revert(plain.id, to: second.id) == .refused(SessionStore.cannotRevert))
        #expect(await store.canRevert(plain) == false)
        await chat.cleanUp()
    }

    @Test("a failed restore leaves the revert standing and says why")
    func restoreRefused() async throws {
        let chat = try await WoundConversation()
        let second = try await chat.prompts()[1]
        _ = await chat.machine.store.revert(chat.id, to: second.id)
        await chat.rewinder.fail("opencode refused.")

        #expect(await chat.machine.store.restoreRevert(chat.id) == .refused("opencode refused."))

        #expect(try await chat.machine.session(chat.id).revert?.messageID == second.id)
        await chat.cleanUp()
    }

    @Test("a conversation with a turn open is busy, and one whose agent waits on an answer says so")
    func busy() async throws {
        let chat = try await WoundConversation(agent: "opencode")
        let store = chat.machine.store
        let second = try await chat.prompts()[1]

        await chat.machine.say("do something that needs leave", in: chat.id, features: ["permissions"])
        try await until(.seconds(10)) { await !store.heldPermissions(chat.id).isEmpty }
        #expect(await store.revert(chat.id, to: second.id) == .busy)
        _ = await store.abortTurn(chat.id)
        try await chat.machine.settled(chat.id)

        await chat.machine.say("ASK COLOUR", in: chat.id)
        try await chat.machine.settled(chat.id)
        #expect(await store.revert(chat.id, to: second.id) == .refused(SessionStore.revertNeedsAnswer))
        await chat.cleanUp()
    }

    @Test("a message sent while the agent is winding back waits, then starts and makes the revert final")
    func sentMeanwhile() async throws {
        let chat = try await WoundConversation()
        let store = chat.machine.store
        let second = try await chat.prompts()[1]
        await chat.rewinder.pause(for: .milliseconds(400))

        let reverting = Task { await store.revert(chat.id, to: second.id) }
        try await until(.seconds(5)) { await chat.rewinder.asked.contains("rewind msg_2") }
        let sent = await chat.machine.say("PLAIN three", in: chat.id)
        #expect(sent == .queued(position: 1))

        guard case .reverted = await reverting.value else {
            Issue.record("the revert did not go through")
            return
        }
        try await until(.seconds(10)) {
            (try? await chat.said()) == ["user: PLAIN one", "assistant: plain: PLAIN one", "user: PLAIN three", "assistant: plain: PLAIN three"]
        }
        #expect(try await chat.machine.session(chat.id).revert == nil)
        await chat.cleanUp()
    }

    @Test("a revert made final or undone in the agent's own terminal is followed here")
    func followsTheAgent() async throws {
        let chat = try await WoundConversation()
        let store = chat.machine.store
        let second = try await chat.prompts()[1]

        _ = await store.revert(chat.id, to: second.id)
        await store.followAgentRevert(chat.id)
        #expect(try await chat.machine.session(chat.id).revert?.messageID == second.id)

        await chat.rewinder.stand(at: nil)
        await store.followAgentRevert(chat.id)
        #expect(try await chat.machine.session(chat.id).revert == nil)
        #expect(try await chat.said().count == 4)

        _ = await store.revert(chat.id, to: second.id)
        await chat.rewinder.stand(at: nil)
        await chat.rewinder.hold(Array(await chat.rewinder.held.prefix(1)))
        await store.followAgentRevert(chat.id)
        #expect(try await chat.machine.session(chat.id).revert == nil)
        #expect(try await chat.said() == ["user: PLAIN one", "assistant: plain: PLAIN one"])
        try await until(.seconds(5)) {
            await chat.log.story == [
                "revert \(second.id)", "revert undone", "revert \(second.id)", "final \(second.id)",
            ]
        }
        await chat.cleanUp()
    }

    @Test("clearing a conversation drops the revert standing on it")
    func cleared() async throws {
        let chat = try await WoundConversation()
        let second = try await chat.prompts()[1]
        _ = await chat.machine.store.revert(chat.id, to: second.id)

        await chat.machine.store.clear(chat.id)

        #expect(try await chat.machine.session(chat.id).revert == nil)
        await chat.cleanUp()
    }

    @Test("a revert and its ending are said on the wire in the words every client reads")
    func wire() throws {
        let revert = SessionRevert(messageID: "m2", files: Self.putBack, agentMessageID: "msg_2")
        func object(_ event: BridgeEvent) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: JSONCoding.encoder.encode(event)) as? [String: Any])
        }

        let stood = try object(.revert(revert))
        #expect(stood["type"] as? String == "revert")
        let record = try #require(stood["revert"] as? [String: Any])
        #expect(record["messageID"] as? String == "m2")
        let file = try #require((record["files"] as? [[String: Any]])?.first)
        #expect(file["path"] as? String == "b.txt")
        #expect(file["change"] as? String == "deleted")
        #expect(file["additions"] as? Int == 0)
        #expect(file["deletions"] as? Int == 1)
        #expect(file["patch"] as? String == "-B")

        let undone = try object(.revert(nil))
        #expect(undone["type"] as? String == "revert")
        #expect(undone["revert"] == nil)

        let final = try object(.revertCommitted(messageID: "m2"))
        #expect(final["type"] as? String == "revertCommitted")
        #expect(final["messageID"] as? String == "m2")

        for event in [BridgeEvent.revert(revert), .revert(nil), .revertCommitted(messageID: "m2")] {
            let back = try JSONCoding.decoder.decode(BridgeEvent.self, from: JSONCoding.encoder.encode(event))
            let read = try object(back) as NSDictionary
            let written = try object(event) as NSDictionary
            #expect(read == written)
        }
    }
}

@Suite("Chapters of a conversation cut short")
struct ChapterCutTests {
    private func message(_ id: String, _ role: Role) -> Message {
        Message(id: id, role: role, parts: [.text(id)], createdAt: Date(timeIntervalSince1970: 0))
    }

    private func chapter(_ title: String, turn: Int, gist: String?) -> Chapter {
        Chapter(
            title: title, turn: turn, messageID: "u\(turn)", startedAt: Date(timeIntervalSince1970: 0),
            gist: gist, namedBy: .model)
    }

    private func session(prompts: Int, chapters: [Chapter]?) -> Session {
        var session = Session(
            id: "s", title: "t", model: "", effort: "", createdAt: Date(), updatedAt: Date(),
            messages: (1...max(prompts, 1)).prefix(prompts).flatMap { [message("u\($0)", .user), message("a\($0)", .assistant)] })
        session.chapters = chapters
        return session
    }

    @Test("a chapter that began in what was cut goes, and the one before it is open again")
    func cut() {
        var cutShort = session(
            prompts: 2, chapters: [chapter("first", turn: 1, gist: "done"), chapter("second", turn: 3, gist: nil)])
        cutShort.titledAtTurn = 3

        #expect(ChapterBook.cut(&cutShort))

        #expect(cutShort.chapters == [chapter("first", turn: 1, gist: nil)])
        #expect(cutShort.titledAtTurn == 2)
    }

    @Test("chapters that all began before the cut stay as they are")
    func untouched() {
        let chapters = [chapter("first", turn: 1, gist: "done"), chapter("second", turn: 2, gist: nil)]
        var whole = session(prompts: 2, chapters: chapters)

        #expect(!ChapterBook.cut(&whole))

        #expect(whole.chapters == chapters)
    }

    @Test("a conversation cut to nothing has no chapters, so its next message opens the first")
    func emptied() {
        var emptied = session(prompts: 0, chapters: [chapter("first", turn: 1, gist: nil)])

        #expect(ChapterBook.cut(&emptied))

        #expect(emptied.chapters == nil)
    }
}

@Suite("Finding the person's message in an agent's own record")
struct AgentPromptMatchTests {
    private func said(
        _ id: String, _ text: String, at seconds: TimeInterval, role: Role = .user, files: [FileRef] = []
    ) -> Message {
        Message(
            id: id, role: role, parts: files.map { Part.file($0) } + (text.isEmpty ? [] : [.text(text)]),
            createdAt: Date(timeIntervalSince1970: seconds))
    }

    private func held(_ id: String, _ text: String, at seconds: TimeInterval) -> AgentPrompt {
        AgentPrompt(id: id, text: text, createdAt: Date(timeIntervalSince1970: seconds))
    }

    @Test("a message read from the agent is found by the agent's own name for it")
    func byName() {
        let messages = [said("msg_a", "hello", at: 100), said("msg_b", "again", at: 200)]
        let prompts = [held("msg_a", "hello", at: 100), held("msg_b", "something else entirely", at: 900)]

        #expect(AgentPromptMatch.agentID(for: 1, in: messages, among: prompts) == "msg_b")
    }

    @Test("a message that ran through the bridge is found by when it was said and what it said")
    func byTimeAndWords() {
        let messages = [
            said("u1", "continue", at: 100), said("a1", "ok", at: 105, role: .assistant),
            said("u2", "continue", at: 200), said("a2", "ok", at: 205, role: .assistant),
            said("u3", "something new", at: 300),
        ]
        let prompts = [
            held("msg_1", "continue", at: 100.4), held("msg_2", "continue", at: 201),
            held("msg_3", "something new", at: 300.1),
        ]

        #expect(AgentPromptMatch.agentID(for: 0, in: messages, among: prompts) == "msg_1")
        #expect(AgentPromptMatch.agentID(for: 2, in: messages, among: prompts) == "msg_2")
        #expect(AgentPromptMatch.agentID(for: 4, in: messages, among: prompts) == "msg_3")
    }

    @Test("the bridge's own words around the person's do not hide them")
    func wrapped() {
        let messages = [said("u1", "look at this", at: 100)]
        let attached = "look at this\n\nAttached image (use the Read tool to view it): /tmp/a.png"
        let briefed = "This conversation began before you were restarted.\n\nThe new message:\n\n\(attached)"

        #expect(AgentPromptMatch.agentID(for: 0, in: messages, among: [held("msg_1", attached, at: 101)]) == "msg_1")
        #expect(AgentPromptMatch.agentID(for: 0, in: messages, among: [held("msg_1", briefed, at: 101)]) == "msg_1")
    }

    @Test("a message that was only a file is found by its time alone")
    func onlyAFile() {
        let file = FileRef(path: "/tmp/a.png", mime: "image/png")
        let messages = [said("u1", "", at: 100, files: [file])]
        let prompts = [held("msg_1", "Attached image (use the Read tool to view it): /tmp/a.png", at: 100.5)]

        #expect(AgentPromptMatch.agentID(for: 0, in: messages, among: prompts) == "msg_1")
    }

    @Test("a message that never reached the agent is not taken for a later one that says the same")
    func neverArrived() {
        let messages = [
            said("u1", "continue", at: 100), said("u2", "hello", at: 200), said("u3", "continue", at: 300),
        ]
        let prompts = [held("msg_2", "hello", at: 200.2), held("msg_3", "continue", at: 300.2)]

        #expect(AgentPromptMatch.agentID(for: 0, in: messages, among: prompts) == nil)
        #expect(AgentPromptMatch.agentID(for: 2, in: messages, among: prompts) == "msg_3")
    }

    @Test("an answer to a question card and a notice are no revert points")
    func notPrompts() {
        var answer = said("u1", "Blue", at: 100)
        answer.answers = "call-1"
        let prompts = [held("msg_1", "Blue", at: 100.2)]

        #expect(AgentPromptMatch.agentID(for: 0, in: [answer], among: prompts) == nil)
    }

    @Test("the agent's record is read from just before the message was said here")
    func readFrom() {
        let messages = [said("u1", "one", at: 100), said("u2", "two", at: 200)]

        #expect(AgentPromptMatch.readFrom(messages, at: 1) == Date(timeIntervalSince1970: 199))
    }
}

@Suite("Winding back through opencode's own API")
struct OpencodeAPITests {
    /// opencode's API, scripted: each request is answered from a table and written down.
    private final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [String: OpencodeAPI.Answer] = [:]
        private var requests: [String] = []
        private var bodies: [String] = []

        func answer(_ request: String, _ body: String, succeeded: Bool = true) {
            lock.withLock { answers[request] = .init(succeeded: succeeded, body: Data(body.utf8)) }
        }

        var asked: [String] { lock.withLock { requests } }
        var sent: [String] { lock.withLock { bodies } }

        var rewinder: OpencodeAPI {
            OpencodeAPI { [self] method, path, body in
                lock.withLock {
                    requests.append("\(method) \(path)")
                    if let body { bodies.append(String(decoding: body, as: UTF8.self)) }
                    return answers["\(method) \(path)"]
                }
            }
        }
    }

    private func record(_ id: String, _ type: String, _ created: Int, text: String? = nil) -> String {
        let said = text.map { ",\"text\":\"\($0)\",\"files\":[]" } ?? ""
        return "{\"id\":\"\(id)\",\"time\":{\"created\":\(created)},\"type\":\"\(type)\"\(said)}"
    }

    @Test("the person's messages are read newest page first, as far back as asked, and answered oldest first")
    func prompts() async throws {
        let script = Script()
        script.answer(
            "GET /api/session/ses_1/message?limit=50",
            "{\"data\":[\(record("m6", "idle", 6000)),\(record("m5", "assistant", 5000)),\(record("m4", "user", 4000, text: "third"))],\"cursor\":{\"next\":\"c 1\"}}")
        script.answer(
            "GET /api/session/ses_1/message?limit=50&cursor=c%201",
            "{\"data\":[\(record("m3", "assistant", 3000)),\(record("m2", "user", 2000, text: "second")),\(record("m1", "user", 1000, text: "first"))],\"cursor\":{\"next\":\"c2\"}}")

        let found = try await script.rewinder.prompts(in: "ses_1", since: Date(timeIntervalSince1970: 2))

        #expect(found == [
            AgentPrompt(id: "m2", text: "second", createdAt: Date(timeIntervalSince1970: 2)),
            AgentPrompt(id: "m4", text: "third", createdAt: Date(timeIntervalSince1970: 4)),
        ])
        #expect(script.asked == ["GET /api/session/ses_1/message?limit=50", "GET /api/session/ses_1/message?limit=50&cursor=c%201"])
    }

    @Test("a page that already reaches back far enough is the last one read")
    func stopsEarly() async throws {
        let script = Script()
        script.answer(
            "GET /api/session/ses_1/message?limit=50",
            "{\"data\":[\(record("m4", "user", 4000, text: "third")),\(record("m3", "assistant", 3000))],\"cursor\":{\"next\":\"c1\"}}")

        let found = try await script.rewinder.prompts(in: "ses_1", since: Date(timeIntervalSince1970: 3.5))

        #expect(found.map(\.id) == ["m4"])
        #expect(script.asked.count == 1)
    }

    @Test("a revert is staged at the message and answers the files opencode put back")
    func rewinds() async throws {
        let script = Script()
        script.answer(
            "POST /api/session/ses_1/revert/stage",
            """
            {"data":{"messageID":"m4","snapshot":"abc","files":[
            {"file":"b.txt","patch":"-B","additions":0,"deletions":1,"status":"deleted"},
            {"file":"c.txt","additions":2,"deletions":3,"status":"renamed"},
            {"file":"d.txt","status":"added"}]}}
            """)

        let files = try await script.rewinder.rewind("ses_1", to: "m4")

        #expect(files == [
            SessionRevert.File(path: "b.txt", change: "deleted", additions: 0, deletions: 1, patch: "-B"),
            SessionRevert.File(path: "c.txt", change: "modified", additions: 2, deletions: 3, patch: nil),
            SessionRevert.File(path: "d.txt", change: "added", additions: 0, deletions: 0, patch: nil),
        ])
        #expect(script.sent == ["{\"messageID\":\"m4\"}"])
    }

    @Test("a restore clears the staged revert, and the session says whether one stands")
    func restoresAndStands() async throws {
        let script = Script()
        script.answer("DELETE /api/session/ses_1/revert", "")
        script.answer("GET /api/session/ses_1", "{\"data\":{\"id\":\"ses_1\",\"revert\":{\"messageID\":\"m4\",\"snapshot\":\"abc\",\"files\":[]}}}")
        script.answer("GET /api/session/ses_2", "{\"data\":{\"id\":\"ses_2\"}}")

        try await script.rewinder.restore("ses_1")

        #expect(script.asked == ["DELETE /api/session/ses_1/revert"])
        #expect(try await script.rewinder.standing(in: "ses_1") == "m4")
        #expect(try await script.rewinder.standing(in: "ses_2") == nil)
    }

    @Test("a name is written on opencode's own session, and a refusal to take it is said")
    func retitle() async throws {
        let script = Script()
        script.answer("PATCH /api/session/ses_1", "{\"data\":{\"id\":\"ses_1\"}}")
        script.answer(
            "PATCH /api/session/ses_9",
            "{\"_tag\":\"SessionNotFoundError\",\"message\":\"Session not found: ses_9\"}", succeeded: false)
        try await script.rewinder.retitle("ses_1", to: "Fix the \"queue\"")
        #expect(script.asked == ["PATCH /api/session/ses_1"])
        #expect(script.sent == ["{\"title\":\"Fix the \\\"queue\\\"\"}"])
        await #expect(throws: AgentRewindFailure(words: "opencode: Session not found: ses_9")) {
            try await script.rewinder.retitle("ses_9", to: "Gone")
        }
    }

    @Test("the sessions opencode started for subagents are read from its list to the end, each with the session that started it")
    func children() async throws {
        let script = Script()
        script.answer(
            "GET /api/session?limit=1000",
            """
            {"data":[{"id":"ses_root","time":{"created":1796396222911},
            "model":{"id":"deepseek-v4.1-flash","providerID":"opencode-go","variant":"max"}},
            {"id":"ses_kid","parentID":"ses_root","agent":"general","time":{"created":1796396441593}},
            {"id":"ses_bare","parentID":""}],"cursor":{"next":"abc"}}
            """)
        script.answer(
            "GET /api/session?limit=1000&cursor=abc",
            """
            {"data":[{"id":"ses_late","parentID":"ses_kid","model":{"id":"kimi-k2","providerID":""}},
            {"id":"ses_new","model":{"id":""}}],"cursor":{"next":"def"}}
            """)
        script.answer("GET /api/session?limit=1000&cursor=def", "{\"data\":[],\"cursor\":{\"next\":\"def\"}}")
        let found = try await script.rewinder.children()
        #expect(
            found == [
                AgentChild(
                    id: "ses_kid", parent: "ses_root", kind: "general",
                    startedAt: Date(timeIntervalSince1970: 1_796_396_441.593)),
                AgentChild(id: "ses_late", parent: "ses_kid", kind: nil, startedAt: nil),
            ])
        #expect(script.asked.count == 3)
        let record = try await script.rewinder.record()
        #expect(
            record.settings == [
                "ses_root": AgentSetting(model: "opencode-go/deepseek-v4.1-flash", effort: "max"),
                "ses_late": AgentSetting(model: "kimi-k2", effort: nil),
            ],
            "a session is named with the model opencode names over ACP, provider first, and one that ran on nothing yet with none")
    }

    @Test("what opencode refuses with is said in its own words")
    func refusal() async {
        let script = Script()
        script.answer(
            "POST /api/session/ses_1/revert/stage",
            "{\"_tag\":\"MessageNotFoundError\",\"sessionID\":\"ses_1\",\"messageID\":\"m9\",\"message\":\"Message not found: m9\"}",
            succeeded: false)
        script.answer("DELETE /api/session/ses_1/revert", "not json", succeeded: false)
        script.answer("GET /api/session/ses_1", "<html>", succeeded: true)

        await #expect(throws: AgentRewindFailure(words: "opencode: Message not found: m9")) {
            _ = try await script.rewinder.rewind("ses_1", to: "m9")
        }
        await #expect(throws: AgentRewindFailure(words: "opencode refused.")) {
            try await script.rewinder.restore("ses_1")
        }
        await #expect(throws: AgentRewindFailure(words: "opencode answered in a way this bridge does not read.")) {
            _ = try await script.rewinder.standing(in: "ses_1")
        }
        await #expect(throws: AgentRewindFailure(words: "opencode did not answer.")) {
            _ = try await script.rewinder.standing(in: "ses_9")
        }
    }

    @Test("a copy of opencode that does not answer the API cannot wind back")
    func availability() async {
        let answers = Script()
        answers.answer("GET /api/session?limit=1", "{\"data\":[{\"id\":\"ses_1\"}]}")
        let old = Script()
        old.answer("GET /api/session?limit=1", "unknown command: api", succeeded: false)

        #expect(await answers.rewinder.isAvailable())
        #expect(await old.rewinder.isAvailable() == false)
        #expect(await Script().rewinder.isAvailable() == false)
    }

    @Test("only opencode's recipe says it winds back")
    func recipe() {
        #expect(AgentRecipes.recipe("opencode")?.rewinds == .opencodeAPI)
        #expect(AgentRecipes.all.filter { $0.rewinds != nil }.map(\.id) == ["opencode"])
    }
}
