import Foundation
import Testing

@testable import tailscode_server

private func said(_ session: Session) -> String {
    let answer = session.messages.last { $0.role == .assistant }
    return (answer?.parts ?? []).compactMap { part -> String? in
        if case .text(let value) = part { return value }
        return nil
    }.joined()
}

@Suite("How an agent works and what it takes", .serialized)
struct AgentModeTests {
    @Test("a way of working chosen with a message is set on the agent's session and kept")
    func chosen() async throws {
        let machine = try await ScriptedAgentMachine()
        let id = await machine.begin()
        await machine.say("WHICH MODE", in: id)
        try await machine.settled(id)
        #expect(said(try await machine.session(id)) == "mode=build")

        await machine.say("WHICH MODE", in: id, mode: "plan")
        try await machine.settled(id)
        var session = try await machine.session(id)
        #expect(said(session) == "mode=plan")
        #expect(session.mode == "plan")

        await machine.say("WHICH MODE", in: id)
        try await machine.settled(id)
        #expect(said(try await machine.session(id)) == "mode=plan")

        await machine.say("WHICH MODE", in: id, mode: "build")
        try await machine.settled(id)
        session = try await machine.session(id)
        #expect(said(session) == "mode=build")
        #expect(session.mode == "build")
        await machine.cleanUp()
    }

    @Test("a way of working the agent does not offer changes nothing")
    func unknown() async throws {
        let machine = try await ScriptedAgentMachine()
        let id = await machine.begin()
        await machine.say("WHICH MODE", in: id, mode: "plan")
        try await machine.settled(id)
        await machine.say("WHICH MODE", in: id, mode: "sideways")
        try await machine.settled(id)
        let session = try await machine.session(id)
        #expect(said(session) == "mode=plan")
        #expect(session.mode == "plan")
        await machine.cleanUp()
    }

    @Test("a way of working the agent moved to itself is the conversation's")
    func movedByTheAgent() async throws {
        let machine = try await ScriptedAgentMachine()
        let id = await machine.begin()
        await machine.say("APPROVE PLAN", in: id, mode: "plan")
        try await machine.settled(id)
        var session = try await machine.session(id)
        #expect(said(session) == "building")
        #expect(session.mode == "build")

        await machine.say("WHICH MODE", in: id)
        try await machine.settled(id)
        session = try await machine.session(id)
        #expect(said(session) == "mode=build")
        await machine.cleanUp()
    }

    @Test("the commands an agent says it takes are listed under its name")
    func commands() async throws {
        let machine = try await ScriptedAgentMachine()
        #expect(await machine.agents.commands(machine.agent).isEmpty)
        let id = await machine.begin()
        await machine.say("WHICH MODE", in: id)
        try await machine.settled(id)
        var listed: [AgentCommand] = []
        let deadline = ContinuousClock.now + .seconds(5)
        while listed.isEmpty, ContinuousClock.now < deadline {
            listed = await machine.agents.commands(machine.agent)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(listed.map(\.name) == ["compact", "init"])
        #expect(listed.map(\.argumentHint) == [nil, "[focus]"])
        #expect(listed.allSatisfy { $0.source == AgentCommand.agentSource && $0.scope == "Scripted" })
        await machine.cleanUp()
    }

    @Test("proving an agent records the ways it works and the commands it takes, before any conversation")
    func proved() async throws {
        let machine = try await ScriptedAgentMachine()
        let row = try await machine.agents.check(machine.agent)
        #expect(row.modes?.map(\.id) == ["build", "plan"])
        #expect(row.modes?.map(\.name) == ["Build", "Plan"])
        #expect(row.currentMode == "build")
        #expect(await machine.agents.commands(machine.agent).map(\.name) == ["compact", "init"])
        await machine.cleanUp()
    }

    @Test("what an agent says of its window and its cost is the conversation's, said after the turn too")
    func usage() async throws {
        let machine = try await ScriptedAgentMachine()
        let id = await machine.begin()
        #expect(await machine.store.contextUsage(id) == nil)
        await machine.say("USAGE", in: id)
        try await machine.settled(id)
        var session = try await machine.session(id)
        let deadline = ContinuousClock.now + .seconds(5)
        while session.lastTokens != 1500, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            session = try await machine.session(id)
        }
        #expect(session.lastTokens == 1500)
        #expect(session.lastCostUSD == 0.5)
        let window = try #require(await machine.store.contextUsage(id))
        #expect(window.totalTokens == 1500)
        #expect(window.maxTokens == 200_000)
        #expect(window.categories.map(\.kind) == ["used", "free"])
        #expect(window.categories.map(\.tokens) == [1500, 198_500])
        await machine.cleanUp()
    }

    @Test("a compaction an agent announces is a seam in the conversation, and one that fails leaves none")
    func compaction() async throws {
        let machine = try await ScriptedAgentMachine()
        let id = await machine.begin()
        await machine.say("COMPACT", in: id)
        try await machine.settled(id)
        var session = try await machine.session(id)
        func seams(_ session: Session) -> Int {
            session.messages.flatMap(\.parts).count { part in
                if case .compaction = part { return true }
                return false
            }
        }
        #expect(seams(session) == 1)
        #expect(said(session) == "carrying on")
        let summaries = session.messages.flatMap(\.parts).compactMap { part -> String? in
            if case .compaction(let seam) = part { return seam.summary }
            return nil
        }
        #expect(summaries == ["They talked about colours."])

        await machine.say("COMPACT FAILS", in: id)
        try await machine.settled(id)
        session = try await machine.session(id)
        #expect(seams(session) == 1)
        #expect(said(session) == "carrying on")
        await machine.cleanUp()
    }

    @Test("every agent's compaction notice reads as the one the CLI gives")
    func compactionNotices() {
        var translator = AcpTranslator()
        func status(_ update: [String: Any]) -> [String: Any]? {
            guard case .object(let said)? = translator.translate(["update": update]).first else { return nil }
            return said
        }
        func marked(_ marker: [String: Any]) -> [String: Any] {
            ["sessionUpdate": "session_info_update", "_meta": ["opencode/compaction": marker]]
        }
        #expect(status(marked(["status": "started"]))?["status"] as? String == "compacting")
        #expect(status(marked(["status": "completed"]))?["compact_result"] as? String == "success")
        let finished = translator.translate([
            "update": ["sessionUpdate": "compaction_update", "status": "completed", "tokensBefore": 9000, "reason": "threshold"]
        ])
        guard case .object(let record)? = finished.last, finished.count == 2 else {
            Issue.record("a finished compaction is its result and its record")
            return
        }
        #expect(record["subtype"] as? String == "compact_boundary")
        #expect((record["compact_metadata"] as? [String: Any])?["pre_tokens"] as? Int == 9000)
        #expect((record["compact_metadata"] as? [String: Any])?["trigger"] as? String == "threshold")
        #expect(
            status(marked(["status": "failed", "error": ["message": "no model"]]))?["compact_error"] as? String
                == "no model")
        #expect(status(["sessionUpdate": "compaction_update", "status": "in_progress"])?["status"] as? String == "compacting")
        let cancelled = status(["sessionUpdate": "compaction_update", "status": "cancelled"])
        #expect(cancelled?["subtype"] as? String == "status")
        #expect(cancelled?["status"] == nil && cancelled?["compact_result"] == nil)

        func omp(_ method: String, _ params: [String: Any]) -> String? {
            let update = AcpTranslator.compactionUpdate(method: method, params: params)?["update"] as? [String: Any]
            return update?["status"] as? String
        }
        #expect(omp("_omp/compaction/start", ["sessionId": "s"]) == "in_progress")
        #expect(omp("_omp/compaction/end", ["sessionId": "s", "tokensBefore": 9]) == "completed")
        #expect(omp("_omp/compaction/end", ["sessionId": "s", "aborted": true]) == "cancelled")
        #expect(omp("_omp/compaction/end", ["sessionId": "s", "errorMessage": "boom"]) == "failed")
        #expect(omp("_omp/something", [:]) == nil)
    }

    @Test("an update that names the mode is read, any other is not")
    func modeMoved() {
        let named: [String: Any] = ["update": ["sessionUpdate": "current_mode_update", "currentModeId": "plan"]]
        #expect(AcpConnection.modeMoved(in: named) == "plan")
        let options: [String: Any] = [
            "update": [
                "sessionUpdate": "config_option_update",
                "configOptions": [
                    ["id": "model", "category": "model", "currentValue": "fast"],
                    ["id": "mode", "category": "mode", "currentValue": "build"],
                ],
            ]
        ]
        #expect(AcpConnection.modeMoved(in: options) == "build")
        let chunk: [String: Any] = ["update": ["sessionUpdate": "agent_message_chunk"]]
        #expect(AcpConnection.modeMoved(in: chunk) == nil)
    }
}
