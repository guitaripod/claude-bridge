import Foundation
import Testing

@testable import tailscode_server

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

private func at(_ seconds: TimeInterval) -> Date { epoch.addingTimeInterval(seconds) }

@Suite("Whose an uncommitted change is")
struct EditLedgerTests {
    @Test("a command's words give the file names it carries")
    func names() {
        let script = """
            cd ~/Dev/iOS/Tailscode-git && python3 - <<'EOF'
            p='TailscodeMac/GitPanelView.swift'
            s=open(p).read()
            EOF
            sed -i 's/a/b/' ./Sources/tailscode-server/Git.swift && mkdir -p docs/git-strata-mocks/
            """
        let names = EditScan.fileNames(in: script)
        #expect(names.contains("GitPanelView.swift"))
        #expect(names.contains("Git.swift"))
        #expect(names.contains("git-strata-mocks"))
        #expect(names.contains("Tailscode-git"))
        #expect(!names.contains("python3"))
        #expect(!names.contains("EOF"))
        #expect(!names.contains("cd"))
        #expect(EditScan.fileNames(in: "ls ../ .").isEmpty)
    }

    @Test("a file tool's edit that was running when the file was written claims it")
    func edits() async {
        let ledger = EditLedger(root: URL(fileURLWithPath: "/nowhere"), clock: { at(10_000) })
        await ledger.place([
            "t1": .init(session: "one", kind: .edit("/r/a.swift"), start: at(100), end: at(101)),
            "t2": .init(session: "two", kind: .edit("/r/a.swift"), start: at(500), end: at(502)),
        ])
        #expect(await ledger.owner(of: "/r/a.swift", written: at(101.5)) == "one")
        #expect(await ledger.owner(of: "/r/a.swift", written: at(503)) == "two")
        #expect(await ledger.owner(of: "/r/a.swift", written: at(900)) == nil)
        #expect(await ledger.owner(of: "/r/./a.swift", written: at(501)) == "two")
        #expect(await ledger.owner(of: "/r/b.swift", written: at(101)) == nil)
    }

    @Test("a shell command claims a file only when it names it and no other conversation's does")
    func shells() async {
        let ledger = EditLedger(root: URL(fileURLWithPath: "/nowhere"), clock: { at(10_000) })
        await ledger.place([
            "s1": .init(session: "one", kind: .shell(["a.swift"]), start: at(100), end: at(103)),
            "s2": .init(session: "two", kind: .shell(["swift"]), start: at(50), end: at(700)),
            "s3": .init(session: "two", kind: .shell(["b.swift"]), start: at(200), end: at(201)),
            "s4": .init(session: "one", kind: .shell(["b.swift"]), start: at(200), end: at(202)),
            "s5": .init(session: "three", kind: .shell(["c.swift"]), start: at(9_000), end: nil),
            "e1": .init(session: "four", kind: .edit("/r/a.swift"), start: at(400), end: at(401)),
        ])
        #expect(await ledger.owner(of: "/r/a.swift", written: at(102)) == "one")
        #expect(await ledger.owner(of: "/elsewhere/a.swift", written: at(102)) == "one")
        #expect(await ledger.owner(of: "/r/b.swift", written: at(200.5)) == nil)
        #expect(await ledger.owner(of: "/r/a.swift", written: at(400.5)) == "four")
        #expect(await ledger.owner(of: "/r/c.swift", written: at(9_500)) == "three")
        #expect(await ledger.owner(of: "/r/c.swift", written: at(8_000)) == nil)
        #expect(await ledger.owner(of: "/r/d.swift", written: at(300)) == nil)
    }

    private func scratch(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("edits-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func line(_ object: [String: Any]) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)! + "\n"
    }

    private func stamp(_ date: Date) -> String {
        date.formatted(TranscriptParser.fractionalTimestamp)
    }

    private func use(_ id: String, _ name: String, _ input: [String: Any], at date: Date) -> String {
        line([
            "type": "assistant", "cwd": "/home/me/repo", "timestamp": stamp(date),
            "message": [
                "content": [["type": "tool_use", "id": id, "name": name, "input": input]]
            ],
        ])
    }

    private func result(_ id: String, at date: Date) -> String {
        line([
            "type": "user", "cwd": "/home/me/repo", "timestamp": stamp(date),
            "message": [
                "content": [
                    ["type": "tool_result", "tool_use_id": id, "content": "said \\\"tool_use_id\\\":\\\"x\\\""]
                ]
            ],
        ])
    }

    @Test("the transcripts on disk are read, a subagent's write is its conversation's, and a file written since by nobody known is not traced")
    func endToEnd() async throws {
        let projects = try scratch("projects")
        let repository = try scratch("repo").resolvingSymlinksInPath()
        let now = Date()
        let session = UUID().uuidString
        let project = projects.appendingPathComponent("-repo")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let edited = repository.appendingPathComponent("Edited.swift")
        let shelled = repository.appendingPathComponent("Shelled.swift")
        let stranger = repository.appendingPathComponent("Stranger.swift")
        let agented = repository.appendingPathComponent("Agent.swift")
        for file in [edited, shelled, stranger, agented] {
            try "x".write(to: file, atomically: true, encoding: .utf8)
        }
        let editAt = now.addingTimeInterval(-600)
        let shellAt = now.addingTimeInterval(-300)
        let agentAt = now.addingTimeInterval(-200)
        try (use("toolu_e", "Write", ["file_path": edited.path, "content": "x"], at: editAt)
            + result("toolu_e", at: editAt.addingTimeInterval(1))
            + use("toolu_s", "Bash", ["command": "cat > Shelled.swift <<'EOF'\nx\nEOF"], at: shellAt)
            + result("toolu_s", at: shellAt.addingTimeInterval(1)))
            .write(
                to: project.appendingPathComponent("\(session).jsonl"), atomically: true,
                encoding: .utf8)
        let agents = project.appendingPathComponent(session).appendingPathComponent("subagents")
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        try (use("toolu_a", "Edit", ["file_path": agented.path, "old_string": "x", "new_string": "y"], at: agentAt)
            + result("toolu_a", at: agentAt.addingTimeInterval(1)))
            .write(to: agents.appendingPathComponent("agent-1.jsonl"), atomically: true, encoding: .utf8)
        func touch(_ file: URL, _ date: Date) throws {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        try touch(edited, editAt.addingTimeInterval(0.5))
        try touch(shelled, shellAt.addingTimeInterval(0.5))
        try touch(stranger, shellAt.addingTimeInterval(60))
        try touch(agented, agentAt.addingTimeInterval(0.5))

        let ledger = EditLedger(root: projects)
        let owners = try #require(
            await ledger.owners(
                of: ["Edited.swift", "Shelled.swift", "Stranger.swift", "Agent.swift", "Gone.swift"],
                root: repository.path))
        #expect(owners == ["Edited.swift": session, "Shelled.swift": session, "Agent.swift": session])

        try touch(edited, now)
        #expect(await ledger.owner(of: edited.path, written: now) == nil)
    }

    @Test("a wait for a pass ends at its limit and the pass goes on")
    func waits() async {
        let pass = Task<Void, Never> { try? await Task.sleep(for: .seconds(5)) }
        let began = Date()
        await PassWait.wait(for: pass, atMost: 0.2)
        #expect(Date().timeIntervalSince(began) < 2)
        #expect(!pass.isCancelled)
        pass.cancel()
        let quick = Task<Void, Never> {}
        await PassWait.wait(for: quick, atMost: 5)
        #expect(Date().timeIntervalSince(began) < 3)
    }
}
