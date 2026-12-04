import Foundation
import Testing

@testable import claude_bridge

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
