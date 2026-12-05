import Foundation
import Testing

@testable import tailscode_server

/// A machine as the bridge finds it at start: with or without Claude Code, and with whichever
/// agents somebody added, each as its last proof left it.
private struct StartedMachine {
    let root: URL
    let store: SessionStore
    let agents: AgentService

    init(claude: Bool, agents added: [(id: String, state: String, model: String?)]) async throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("no-claude-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("agents"), withIntermediateDirectories: true)
        var ledger = AgentLedger()
        ledger.added = added.map(\.id)
        for agent in added {
            ledger.probes[agent.id] = AgentLedger.Probe(
                state: agent.state, checkedAt: Date(), version: "1.0.0",
                models: agent.model.map { [.init(id: $0, name: $0)] } ?? [], currentModel: agent.model,
                efforts: [], failure: nil, authMethods: [], forksSessions: false)
        }
        ledger.write(to: root.appendingPathComponent("agents/state.json"))
        agents = AgentService(home: root.path, stateDirectory: root, fetchRegistry: { nil })
        let runner = ClaudeRunner(
            claudePath: claude ? "/bin/sh" : root.appendingPathComponent("bin/claude").path,
            workdir: root.path, permissionMode: "default")
        store = SessionStore(
            runner: runner,
            defaults: MachineDefaults(modelOverride: "sonnet", effortOverride: "medium", home: root.path),
            storeURL: root.appendingPathComponent("sessions.json"), projectsDir: root.path)
        await store.attach(agents: agents)
        await store.noteStandIn(await agents.standInModel())
    }

    func cleanUp() async {
        await store.shutdownProcesses()
        try? FileManager.default.removeItem(at: root)
    }
}

@Suite("A machine without Claude Code")
struct NoClaudeMachineTests {

    @Test("A chat that names no model starts on the first agent that is ready, on the model that agent is set to")
    func startsOnTheFirstReadyAgent() async throws {
        let machine = try await StartedMachine(
            claude: false,
            agents: [("opencode", "needsSignIn", "big"), ("omp", "ready", "local/small"), ("gemini", "ready", nil)])
        #expect(await machine.store.hasClaude == false)
        #expect(await machine.store.modelForNewChats() == "omp/local/small")
        let started = await machine.store.create(CreateRequest(directory: machine.root.path))
        #expect(started.model == "omp/local/small")
        #expect(started.effort == "")
        let named = await machine.store.create(CreateRequest(model: "opus", effort: nil))
        #expect(named.model == "opus")
        #expect(named.effort == "medium")
        await machine.cleanUp()
    }

    @Test("An agent that offers no choice of model is started on whatever it uses")
    func anAgentWithoutModels() async throws {
        let machine = try await StartedMachine(claude: false, agents: [("gemini", "ready", nil)])
        #expect(await machine.store.modelForNewChats() == "gemini/default")
        await machine.cleanUp()
    }

    @Test("With no agent ready either, and on a machine that has Claude Code, a chat runs what Claude would")
    func otherwiseClaudes() async throws {
        let bare = try await StartedMachine(claude: false, agents: [("opencode", "failed", "big")])
        #expect(await bare.store.modelForNewChats() == "sonnet")
        #expect(await bare.store.create(CreateRequest()).effort == "medium")
        await bare.cleanUp()

        let both = try await StartedMachine(claude: true, agents: [("omp", "ready", "local/small")])
        #expect(await both.store.hasClaude)
        #expect(await both.store.modelForNewChats() == "sonnet")
        let started = await both.store.create(CreateRequest())
        #expect(started.model == "sonnet")
        #expect(started.effort == "medium")
        await both.cleanUp()
    }

    @Test("The stand-in follows the agents: one that becomes ready is what the next chat starts on")
    func followsTheAgents() async throws {
        let machine = try await StartedMachine(claude: false, agents: [])
        #expect(await machine.store.modelForNewChats() == "sonnet")
        await machine.store.noteStandIn("opencode/big")
        #expect(await machine.store.modelForNewChats() == "opencode/big")
        await machine.store.noteStandIn(nil)
        #expect(await machine.store.modelForNewChats() == "sonnet")
        await machine.cleanUp()
    }

    @Test("Status says whether Claude Code is there, and a bridge that says nothing is taken to have it")
    func statusSaysSo() throws {
        let said = BridgeStatus(
            agent: "claude", model: "omp/local/small", version: "1.48.0", authenticated: false, access: nil,
            proto: 2, epoch: "e", turnWait: 2, marks: 2, queue: 1, claudeInstalled: false)
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(said)) as? [String: Any]
        #expect(object?["claudeInstalled"] as? Bool == false)
        #expect(object?["model"] as? String == "omp/local/small")
        let usual = BridgeStatus(
            agent: "claude", model: "sonnet", version: "1.48.0", authenticated: true, access: nil,
            proto: 2, epoch: "e", turnWait: 2, marks: 2, queue: 1)
        let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(usual)) as? [String: Any]
        #expect(plain?["claudeInstalled"] as? Bool == true)
    }
}
