import Foundation
import Testing

@testable import tailscode_server

@Suite("An agent the person already uses is found, whichever copy of it speaks ACP")
struct AgentSignsTests {
    /// A machine whose home holds the named commands and nothing else of its own.
    private static func machine(holding commands: [String]) throws -> (agents: AgentService, root: URL) {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("agent-signs-tests-\(UUID().uuidString)", isDirectory: true)
        let bin = root.appendingPathComponent("home/.local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for command in commands {
            let file = bin.appendingPathComponent(command)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let agents = AgentService(
            home: root.appendingPathComponent("home").path, stateDirectory: root.appendingPathComponent("state"),
            fetchRegistry: { nil }, fetchRelease: { _ in nil })
        return (agents, root)
    }

    @Test("A Codex CLI on the machine is Codex found there, though the adapter is what speaks ACP")
    func codexIsFound() async throws {
        let machine = try Self.machine(holding: ["codex"])
        defer { try? FileManager.default.removeItem(at: machine.root) }
        let row = try #require(await machine.agents.report().agents.first { $0.id == "codex-acp" })
        #expect(row.name == "Codex")
        #expect(row.source == "found")
        #expect(row.state == "notAdded" && !row.added)
    }

    @Test("A machine without one is not told Codex was found")
    func codexIsNotInvented() async throws {
        let elsewhere = ["codex", "codex-acp"].contains { CommandLocator.find($0, home: "/nonexistent") != nil }
        guard !elsewhere else { return }
        let machine = try Self.machine(holding: [])
        defer { try? FileManager.default.removeItem(at: machine.root) }
        let row = await machine.agents.report().agents.first { $0.id == "codex-acp" }
        #expect(row?.source != "found")
    }
}
