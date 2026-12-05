import Foundation
import Testing

@testable import tailscode_server

/// A bridge with one scripted ACP agent on it (`Fixtures/fake-acp-agent.py`), ready under the id
/// a test gives it, so a test runs whole turns against an agent whose every move it chose:
/// `fake` is an agent nobody has a recipe for, `opencode` one whose requests for leave the
/// bridge passes on.
struct ScriptedAgentMachine {
    let root: URL
    let store: SessionStore
    let agents: AgentService
    let agent: String

    init(agent: String = "fake") async throws {
        self.agent = agent
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("agent-ask-tests-\(UUID().uuidString)", isDirectory: true)
        let agentsDirectory = root.appendingPathComponent("agents")
        try FileManager.default.createDirectory(at: agentsDirectory, withIntermediateDirectories: true)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/fake-acp-agent.py").path
        var ledger = AgentLedger()
        ledger.added = [agent]
        ledger.custom[agent] = AgentLedger.CustomAgent(name: "Scripted", command: "python3", args: [fixture])
        ledger.probes[agent] = AgentLedger.Probe(
            state: "ready", checkedAt: Date(), version: "9.9.9",
            models: [.init(id: "fast", name: "Fast")], currentModel: "fast", efforts: [],
            failure: nil, authMethods: [])
        ledger.write(to: agentsDirectory.appendingPathComponent("state.json"))
        agents = AgentService(home: NSHomeDirectory(), stateDirectory: root, fetchRegistry: { nil })
        let runner = ClaudeRunner(claudePath: "/bin/false", workdir: root.path, permissionMode: "default")
        store = SessionStore(
            runner: runner,
            defaults: MachineDefaults(modelOverride: "sonnet", effortOverride: "medium", home: root.path),
            storeURL: root.appendingPathComponent("sessions.json"), projectsDir: root.path)
        await store.attach(agents: agents)
    }

    func begin() async -> String {
        await store.create(CreateRequest(directory: root.path)).id
    }

    @discardableResult
    func say(
        _ text: String, in id: String, features: [String]? = nil, mode: String? = nil
    ) async -> SessionStore.SendOutcome {
        await store.send(
            id, request: SendRequest(text: text, model: "\(agent)/fast", mode: mode), features: features)
    }

    func settled(_ id: String) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            if await !store.hasQueuedOrRunningTurn(id) { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("the turn never settled")
    }

    func session(_ id: String) async throws -> Session {
        try #require(await store.get(id))
    }

    func cleanUp() async {
        await store.shutdownProcesses()
        try? FileManager.default.removeItem(at: root)
    }
}
