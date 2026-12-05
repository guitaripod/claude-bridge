import Foundation
import Testing

@testable import tailscode_server

/// A home where omp-bridge hosted Oh My Pi: Oh My Pi's transcripts under `.omp`, and what
/// omp-bridge kept about them under `.omp-bridge`, written the way omp-bridge writes it.
private struct OmpBridgeHome {
    let root: URL

    var sessions: URL { root.appendingPathComponent(".omp/agent/sessions", isDirectory: true) }
    var ompBridge: URL { root.appendingPathComponent(".omp-bridge", isDirectory: true) }
    var kept: URL { root.appendingPathComponent("agents/omp-takeover.json") }

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("omp-takeover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ompBridge, withIntermediateDirectories: true)
    }

    /// A transcript of one thing said, and where it was written.
    @discardableResult
    func chat(
        _ id: String, said: String, at stamp: String, title: String? = nil, continues: String? = nil
    ) throws -> String {
        var session: [String: Any] = [
            "type": "session", "id": id, "cwd": "/work/project", "timestamp": stamp, "version": 3,
        ]
        if let continues { session["continuationOf"] = continues }
        var rows: [[String: Any]] = [["type": "title", "title": ""], session]
        if let title { rows.append(["type": "title_change", "title": title, "timestamp": stamp]) }
        rows.append([
            "type": "message", "id": "u1", "timestamp": stamp,
            "message": ["role": "user", "content": [["type": "text", "text": said]]],
        ])
        let folder = sessions.appendingPathComponent("-work-project", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(stamp.replacingOccurrences(of: ":", with: "-"))_\(id).jsonl")
        let lines = try rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        return file.path
    }

    func ledger(_ records: [[String: Any]], marks: [String: Any] = [:], hidden: [String] = []) throws {
        try write(records, to: "sessions.json")
        try write(marks, to: "marks.json")
        try write(hidden, to: "hidden.json")
    }

    func write(_ object: Any, to name: String) throws {
        try JSONSerialization.data(withJSONObject: object).write(to: ompBridge.appendingPathComponent(name))
    }

    func library() -> OmpLibrary {
        OmpLibrary(
            root: sessions.path,
            predecessor: OmpLibrary.Predecessor(directory: ompBridge.path, kept: kept))
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

/// One chat as omp-bridge's `sessions.json` holds it, with the fields this bridge reads among
/// the ones it does not.
private func record(
    _ id: String, session: String?, file: String?, title: String, updatedAt: String = "2026-11-20T10:00:00Z",
    custom: Bool = false, byModel: Bool = true
) -> [String: Any] {
    var record: [String: Any] = [
        "id": id, "title": title, "model": "local/small", "effort": "high", "directory": "/work/project",
        "createdAt": "2026-11-20T09:00:00Z", "updatedAt": updatedAt, "customTitle": custom,
        "titledByModel": byModel, "turns": [["id": "t1", "costUSD": 0.01]], "totalCostUSD": 0.01,
        "totalTokens": ["input": 1, "output": 2],
    ]
    if let session { record["ompSessionID"] = session }
    if let file { record["ompSessionFile"] = file }
    return record
}

private func stamp(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

@Suite("What the bridge takes over from omp-bridge")
struct OmpTakeoverTests {

    @Test("A chat omp-bridge listed under its own id keeps Oh My Pi's id, the name omp-bridge gave it, and is found by the old id")
    func keepsNamesAndKnowsTheOldIDs() async throws {
        let home = try OmpBridgeHome()
        defer { home.cleanUp() }
        let opened = try home.chat("omp-a", said: "plan the move to one server", at: "2026-11-20T10:00:00.000Z")
        try home.chat("omp-b", said: "never opened in the app", at: "2026-11-21T10:00:00.000Z")
        try home.ledger([
            record("CHAT-A", session: "omp-a", file: opened, title: "One server instead of three"),
            record("CHAT-GONE", session: "omp-gone", file: "/nowhere/gone.jsonl", title: "Its transcript is gone"),
        ])

        let library = home.library()
        let page = try await library.page(after: nil)
        #expect(page.rows.map(\.id) == ["omp-b", "omp-a"])
        #expect(page.rows.map(\.title) == ["Never opened in the app", "One server instead of three"])
        #expect(await library.inheritance().formerIDs == ["CHAT-A": "omp-a"])
        let row = AgentConversations.Row(
            id: "omp-a", agent: "omp", agentName: "Oh My Pi", directory: nil, title: nil, updatedAt: Date())
        #expect(await library.transcript(of: row)?.title == "One server instead of three")
    }

    @Test("A chat deleted in omp-bridge stays deleted, and one omp-bridge still lists is shown whatever its list of deleted ones says")
    func deletedThereStaysDeleted() async throws {
        let home = try OmpBridgeHome()
        defer { home.cleanUp() }
        let kept = try home.chat("omp-kept", said: "still in the list", at: "2026-11-20T10:00:00.000Z")
        try home.chat("omp-deleted", said: "deleted before it was opened", at: "2026-11-21T10:00:00.000Z")
        try home.chat("omp-removed", said: "opened, then deleted", at: "2026-11-22T10:00:00.000Z")
        try home.ledger(
            [record("CHAT-KEPT", session: "omp-kept", file: kept, title: "Still in the list")],
            hidden: ["omp-deleted", "CHAT-REMOVED", "omp-removed", "omp-kept", "omp-never-existed"])

        let page = try await home.library().page(after: nil)
        #expect(page.rows.map(\.id) == ["omp-kept"])
    }

    @Test("The person's marks are carried to the id each conversation has here, whichever id omp-bridge kept them under")
    func carriesMarksAcross() async throws {
        let home = try OmpBridgeHome()
        defer { home.cleanUp() }
        let opened = try home.chat("omp-a", said: "pinned in the app", at: "2026-11-20T10:00:00.000Z")
        try home.chat("omp-b", said: "read where it was found", at: "2026-11-21T10:00:00.000Z")
        try home.ledger(
            [record("CHAT-A", session: "omp-a", file: opened, title: "Pinned in the app")],
            marks: [
                "CHAT-A": [
                    "pinned": ["on": true, "at": "2026-11-20T11:00:00Z"],
                    "readAt": "2026-11-20T10:30:00Z", "readDecided": "2026-11-20T10:30:00Z",
                    "listedAt": "2026-11-20T12:00:00Z",
                ],
                "omp-a": ["archived": ["on": true, "at": "2026-11-19T08:00:00Z"]],
                "omp-b": ["readAt": "2026-11-21T10:05:00Z", "readDecided": "2026-11-21T10:05:00Z"],
                "CHAT-UNKNOWN": ["saved": ["on": true, "at": "2026-11-20T11:00:00Z"]],
                "omp-c": "not marks at all",
            ])

        let library = home.library()
        _ = try await library.page(after: nil)
        let marks = await library.inheritance().marks
        #expect(Set(marks.keys) == ["omp-a", "omp-b"])
        #expect(marks["omp-a"]?.pinned == MarkDecision(on: true, at: stamp("2026-11-20T11:00:00Z")))
        #expect(marks["omp-a"]?.archived == MarkDecision(on: true, at: stamp("2026-11-19T08:00:00Z")))
        #expect(marks["omp-a"]?.readAt == stamp("2026-11-20T10:30:00Z"))
        #expect(marks["omp-b"]?.readAt == stamp("2026-11-21T10:05:00Z"))
    }

    @Test("A name a person chose stands above the one Oh My Pi gave the session, and a name a model made stands below it")
    func ranksNames() async throws {
        let home = try OmpBridgeHome()
        defer { home.cleanUp() }
        let chosen = try home.chat(
            "omp-chosen", said: "first words", at: "2026-11-20T10:00:00.000Z", title: "Oh My Pi's name")
        let made = try home.chat(
            "omp-made", said: "first words", at: "2026-11-21T10:00:00.000Z", title: "Oh My Pi's other name")
        let unnamed = try home.chat("omp-unnamed", said: "what was first said", at: "2026-11-22T10:00:00.000Z")
        try home.ledger([
            record("CHAT-1", session: "omp-chosen", file: chosen, title: "Named by hand", custom: true, byModel: false),
            record("CHAT-2", session: "omp-made", file: made, title: "Named by a model"),
            record("CHAT-3", session: "omp-unnamed", file: unnamed, title: "New chat", byModel: false),
        ])

        let page = try await home.library().page(after: nil)
        #expect(page.rows.map(\.title) == ["What was first said", "Oh My Pi's other name", "Named by hand"])
    }

    @Test("Of two of omp-bridge's chats that are one conversation, the one that moved last names it and both ids find it")
    func twoChatsOfOneConversation() async throws {
        let home = try OmpBridgeHome()
        defer { home.cleanUp() }
        let first = try home.chat("omp-1", said: "begun here", at: "2026-11-20T10:00:00.000Z")
        let moved = try home.chat(
            "omp-1b", said: "begun here", at: "2026-11-20T12:00:00.000Z", continues: "omp-1")
        try home.ledger(
            [
                record("CHAT-OLD", session: "omp-1", file: first, title: "The older name", updatedAt: "2026-11-20T10:00:00Z"),
                record("CHAT-NEW", session: "omp-1b", file: "/moved/elsewhere.jsonl", title: "The newer name", updatedAt: "2026-11-20T12:30:00Z"),
            ],
            marks: ["CHAT-NEW": ["pinned": ["on": true, "at": "2026-11-20T12:40:00Z"]]])
        #expect(FileManager.default.fileExists(atPath: moved))

        let library = home.library()
        let page = try await library.page(after: nil)
        #expect(page.rows.map(\.id) == ["omp-1"])
        #expect(page.rows.first?.title == "The newer name")
        let inherited = await library.inheritance()
        #expect(inherited.formerIDs == ["CHAT-OLD": "omp-1", "CHAT-NEW": "omp-1"])
        #expect(inherited.marks["omp-1"]?.pinned?.on == true)
    }

    @Test("What was taken over outlives omp-bridge: with its files gone, the names, the deleted chats and the old ids are still held")
    func outlivesOmpBridge() async throws {
        let home = try OmpBridgeHome()
        defer { home.cleanUp() }
        let opened = try home.chat("omp-a", said: "plan the move", at: "2026-11-20T10:00:00.000Z")
        try home.chat("omp-deleted", said: "deleted there", at: "2026-11-21T10:00:00.000Z")
        try home.ledger(
            [record("CHAT-A", session: "omp-a", file: opened, title: "One server instead of three")],
            hidden: ["omp-deleted"])
        _ = try await home.library().page(after: nil)
        try FileManager.default.removeItem(at: home.ompBridge)

        let later = home.library()
        #expect(await later.inheritance().formerIDs == ["CHAT-A": "omp-a"])
        let page = try await later.page(after: nil)
        #expect(page.rows.map(\.id) == ["omp-a"])
        #expect(page.rows.first?.title == "One server instead of three")
        #expect(await later.inheritance() == AgentInheritance(marks: [:], formerIDs: ["CHAT-A": "omp-a"]))
    }

    @Test("The ledger is read again when omp-bridge writes it, and a ledger that cannot be read takes nothing away")
    func followsTheLedger() async throws {
        let home = try OmpBridgeHome()
        defer { home.cleanUp() }
        let opened = try home.chat("omp-a", said: "plan the move", at: "2026-11-20T10:00:00.000Z")
        try home.chat("omp-b", said: "deleted later", at: "2026-11-21T10:00:00.000Z")
        let library = home.library()
        #expect(try await library.page(after: nil).rows.map(\.title) == ["Deleted later", "Plan the move"])

        try home.ledger(
            [
                record("CHAT-A", session: "omp-a", file: opened, title: "One server instead of three"),
                ["id": 7, "title": ["not", "a", "chat"]],
            ], hidden: ["omp-b"])
        let named = try await library.page(after: nil)
        #expect(named.rows.map(\.id) == ["omp-a"])
        #expect(named.rows.first?.title == "One server instead of three")

        try Data("{ this is not a list".utf8).write(to: home.ompBridge.appendingPathComponent("sessions.json"))
        let after = try await library.page(after: nil)
        #expect(after.rows.map(\.id) == ["omp-a"])
        #expect(after.rows.first?.title == "One server instead of three")
    }

    @Test("A machine omp-bridge never ran on takes nothing over and writes nothing")
    func nothingToTakeOver() async throws {
        let home = try OmpBridgeHome()
        defer { home.cleanUp() }
        try FileManager.default.removeItem(at: home.ompBridge)
        try home.chat("omp-a", said: "plan the move", at: "2026-11-20T10:00:00.000Z")
        let library = home.library()
        #expect(try await library.page(after: nil).rows.map(\.title) == ["Plan the move"])
        #expect(await library.inheritance() == AgentInheritance())
        #expect(!FileManager.default.fileExists(atPath: home.kept.path))
    }

    @Test("A session Oh My Pi named in its own first row goes by that name")
    func readsTheNameInTheSessionRow() async throws {
        let home = try OmpBridgeHome()
        defer { home.cleanUp() }
        let file = try home.chat("omp-a", said: "first words", at: "2026-11-20T10:00:00.000Z")
        let rows = try String(contentsOfFile: file, encoding: .utf8).replacingOccurrences(
            of: "\"type\":\"session\"", with: "\"type\":\"session\",\"title\":\"Named by Oh My Pi\",\"titleSource\":\"auto\"")
        try rows.write(toFile: file, atomically: true, encoding: .utf8)
        #expect(try await home.library().page(after: nil).rows.first?.title == "Named by Oh My Pi")
    }

    @Test("omp-bridge's state is looked for in the home folder unless its own setting moved it")
    func findsOmpBridge() {
        #expect(OmpBridgeLedger.directory(home: "/home/me", environment: [:]) == "/home/me/.omp-bridge")
        #expect(
            OmpBridgeLedger.directory(home: "/home/me", environment: ["OMP_STATE_DIR": "/srv/omp-bridge"])
                == "/srv/omp-bridge")
        #expect(OmpBridgeLedger.directory(home: "/home/me", environment: ["OMP_STATE_DIR": ""]) == "/home/me/.omp-bridge")
    }
}

/// A machine that hosts Oh My Pi, with a store and the list of the agents' conversations wired
/// as the bridge wires them at start.
private struct OmpMachine {
    let home: OmpBridgeHome
    let store: SessionStore
    let conversations: AgentConversations

    init() async throws {
        home = try OmpBridgeHome()
        var ledger = AgentLedger()
        ledger.added = [AgentRecipes.ohMyPi]
        ledger.probes[AgentRecipes.ohMyPi] = AgentLedger.Probe(
            state: "ready", checkedAt: Date(), version: "18.18.6",
            models: [.init(id: "small", name: "Small")], currentModel: "small", efforts: [],
            failure: nil, authMethods: [], forksSessions: true)
        ledger.write(to: home.root.appendingPathComponent("agents/state.json"))
        let agents = AgentService(home: home.root.path, stateDirectory: home.root, fetchRegistry: { nil })
        let runner = ClaudeRunner(claudePath: "/bin/false", workdir: home.root.path, permissionMode: "default")
        store = SessionStore(
            runner: runner,
            defaults: MachineDefaults(modelOverride: "sonnet", effortOverride: "medium", home: home.root.path),
            storeURL: home.root.appendingPathComponent("sessions.json"), projectsDir: home.root.path)
        await store.attach(agents: agents)
        conversations = AgentConversations(agents: agents, workdir: home.root.path, stateDirectory: home.root)
        await conversations.observeInheritedMarks { [store] marks in await store.inheritMarks(marks) }
    }

    /// The agents' conversations as a listing shows them, marks and all.
    func listed() async -> [SessionSummary] {
        await conversations.refresh(newestOnly: false)
        let (claimed, hidden) = await store.excludedTranscriptIDs()
        let found = await conversations.summaries(excluding: claimed, hidden: hidden)
        return await store.stampingMarks(found).sorted { $0.updatedAt > $1.updatedAt }
    }

    func cleanUp() async {
        await store.shutdownProcesses()
        await conversations.shutdown()
        home.cleanUp()
    }
}

@Suite("A machine that moves from omp-bridge to this bridge")
struct OmpBridgeMoveTests {

    @Test("Every chat is listed as it was left: named, pinned, read, the deleted ones gone, and a mark made here since wins over an older one from there")
    func listsAsItWasLeft() async throws {
        let machine = try await OmpMachine()
        let home = machine.home
        let pinned = try home.chat("omp-pinned", said: "pinned in the app", at: "2026-11-20T10:00:00.000Z")
        try home.chat("omp-found", said: "read where it was found", at: "2026-11-21T10:00:00.000Z")
        try home.chat("omp-deleted", said: "deleted there", at: "2026-11-22T10:00:00.000Z")
        try home.ledger(
            [record("CHAT-PINNED", session: "omp-pinned", file: pinned, title: "Pinned in the app")],
            marks: [
                "CHAT-PINNED": [
                    "pinned": ["on": true, "at": "2026-11-20T11:00:00Z"],
                    "readAt": "2026-11-20T10:30:00Z", "readDecided": "2026-11-20T10:30:00Z",
                ],
                "omp-found": [
                    "saved": ["on": true, "at": "2026-11-21T11:00:00Z"],
                    "readAt": "2026-11-21T10:05:00Z", "readDecided": "2026-11-21T10:05:00Z",
                ],
            ], hidden: ["omp-deleted"])

        let listed = await machine.listed()
        #expect(listed.map(\.id) == ["omp-found", "omp-pinned"])
        #expect(listed.map(\.title) == ["Read where it was found", "Pinned in the app"])
        #expect(listed.map(\.pinned) == [false, true])
        #expect(listed.map(\.saved) == [true, false])
        #expect(listed.map(\.readAt) == [stamp("2026-11-21T10:05:00Z"), stamp("2026-11-20T10:30:00Z")])
        #expect(listed.allSatisfy { $0.agent == "omp" && $0.imported == true })
        #expect(await machine.conversations.formerIDs(of: "omp") == ["CHAT-PINNED": "omp-pinned"])
        #expect(await machine.conversations.formerIDs(of: "opencode") == [:])

        await machine.store.applyMarks(
            "omp-pinned", MarkChange(pinned: false, at: Date()), updatedAt: stamp("2026-11-20T10:00:00Z"))
        try home.write(
            [
                "CHAT-PINNED": [
                    "pinned": ["on": true, "at": "2026-11-20T11:00:00Z"],
                    "archived": ["on": true, "at": "2026-11-23T09:00:00Z"],
                ]
            ], to: "marks.json")
        let later = await machine.listed()
        #expect(later.first { $0.id == "omp-pinned" }?.pinned == false)
        #expect(later.first { $0.id == "omp-pinned" }?.archived == true)
        #expect(later.first { $0.id == "omp-found" }?.saved == true)
        await machine.cleanUp()
    }

    @Test("A bridge started after omp-bridge is gone still lists the chats as they were left")
    func aLaterStartKeepsIt() async throws {
        let machine = try await OmpMachine()
        let home = machine.home
        let opened = try home.chat("omp-a", said: "plan the move", at: "2026-11-20T10:00:00.000Z")
        try home.chat("omp-deleted", said: "deleted there", at: "2026-11-22T10:00:00.000Z")
        try home.ledger(
            [record("CHAT-A", session: "omp-a", file: opened, title: "One server instead of three")],
            marks: ["CHAT-A": ["pinned": ["on": true, "at": "2026-11-20T11:00:00Z"]]], hidden: ["omp-deleted"])
        #expect(await machine.listed().map(\.pinned) == [true])
        await machine.store.flush()
        try FileManager.default.removeItem(at: home.ompBridge)

        let agents = AgentService(home: home.root.path, stateDirectory: home.root, fetchRegistry: { nil })
        let restarted = AgentConversations(agents: agents, workdir: home.root.path, stateDirectory: home.root)
        await restarted.refresh(newestOnly: false)
        let found = await restarted.summaries(excluding: [], hidden: [])
        #expect(found.map(\.id) == ["omp-a"])
        #expect(found.map(\.title) == ["One server instead of three"])
        #expect(await machine.store.stampingMarks(found).map(\.pinned) == [true])
        #expect(await restarted.formerIDs(of: "omp") == ["CHAT-A": "omp-a"])
        await restarted.shutdown()
        await machine.cleanUp()
    }
}
