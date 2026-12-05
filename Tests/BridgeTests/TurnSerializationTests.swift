import Foundation
import Testing

@testable import tailscode_server

/// A stand-in for the `claude` CLI: it records that it ran, emits one init line so the runner
/// learns a session id, holds the turn open long enough for a second client to send, then exits.
/// The real defect these tests cover is two of these running at once against one transcript.
private struct FakeClaude {
    let root: URL
    let binary: String
    let invocationLog: URL

    /// It speaks and holds only once the prompt arrives, as the real CLI does: a fake that held
    /// from its own start could exit before a busy test machine handed it the prompt, and the
    /// bridge rightly started another, and one that announced itself before any prompt opened a
    /// turn of its own after a stop had closed the one it was started for. `forkExtraSeconds`
    /// holds a forked launch that much longer, so a fork started a moment after its parent
    /// reliably outlives it.
    init(
        holdSeconds: Double = 0.6, sessionID: String = "fake-session", forkExtraSeconds: Double = 0
    ) throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bridge-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        invocationLog = root.appendingPathComponent("invocations.log")
        _ = FileManager.default.createFile(atPath: invocationLog.path, contents: Data())
        let script = root.appendingPathComponent("fake-claude")
        // `/usr/bin/printf` rather than the shell builtin: a builtin's stdout is block-buffered
        // into a pipe and would only flush at exit, so the runner would not learn the session id
        // until the turn it is meant to identify had already ended.
        let body = """
            #!/bin/sh
            echo "start $$" >> "\(invocationLog.path)"
            IFS= read -r prompt
            /usr/bin/printf '%s\\n' '{"type":"system","subtype":"init","session_id":"\(sessionID)"}'
            sleep \(holdSeconds)
            case "$*" in *--fork-session*) sleep \(forkExtraSeconds) ;; esac
            echo "end $$" >> "\(invocationLog.path)"
            """
        try writeExecutable(body, to: script)
        binary = script.path
    }

    /// Lines the fake wrote, in the order it wrote them — `start`/`end` pairs that interleave when
    /// two turns overlap and nest perfectly when they are serialized.
    func invocations() -> [String] {
        let text = (try? String(contentsOf: invocationLog, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init)
    }

    var starts: Int { invocations().count { $0.hasPrefix("start") } }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

private func makeStore(_ fake: FakeClaude) -> (SessionStore, URL) {
    let storeURL = fake.root.appendingPathComponent("sessions.json")
    let runner = ClaudeRunner(
        claudePath: fake.binary, workdir: fake.root.path, permissionMode: "default")
    let store = SessionStore(
        runner: runner, defaults: MachineDefaults(modelOverride: "sonnet", effortOverride: "medium", home: NSTemporaryDirectory()), storeURL: storeURL,
        projectsDir: fake.root.path)
    return (store, storeURL)
}

/// Waits for a condition rather than for a duration: a fixed sleep asserts how fast this machine
/// is under whatever else the suite is running, which is not what any of these tests are about.
private func until(
    _ limit: Duration, _ condition: @Sendable () async -> Bool
) async throws {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
}

@Suite("Turn serialization")
struct TurnSerializationTests {

    @Test("A second prompt during a running turn queues instead of starting a second claude")
    func secondPromptQueues() async throws {
        let fake = try FakeClaude()
        defer { fake.cleanUp() }
        let (store, _) = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        let first = await store.send(session.id, request: SendRequest(text: "one"))
        let second = await store.send(session.id, request: SendRequest(text: "two"))

        #expect(first == .started)
        #expect(second == .queued(position: 1))

        try await until(.seconds(3)) { fake.starts >= 1 }
        #expect(fake.starts == 1)

        try await until(.seconds(20)) { fake.starts >= 2 }
        #expect(fake.starts == 2)
        try await until(.seconds(3)) { await store.hasQueuedOrRunningTurn(session.id) == false }
        #expect(await store.hasQueuedOrRunningTurn(session.id) == false)

        let stored = await store.get(session.id)
        #expect(stored?.messages.count(where: { $0.role == .user }) == 2)
    }

    @Test("Turns never overlap: every start is closed before the next one opens")
    func turnsNeverOverlap() async throws {
        let fake = try FakeClaude(holdSeconds: 0.3)
        defer { fake.cleanUp() }
        let (store, _) = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        for index in 0..<3 {
            _ = await store.send(session.id, request: SendRequest(text: "prompt \(index)"))
        }
        try await until(.seconds(20)) { fake.invocations().count >= 6 }

        let log = fake.invocations()
        try #require(log.count == 6)
        for pair in stride(from: 0, to: log.count, by: 2) {
            #expect(log[pair].hasPrefix("start"))
            #expect(log[pair + 1].hasPrefix("end"))
        }
    }

    @Test("Stopping a turn holds what queued behind it instead of running it")
    func abortHoldsTheQueue() async throws {
        let fake = try FakeClaude(holdSeconds: 1.5)
        defer { fake.cleanUp() }
        let (store, _) = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "one"))
        try await Task.sleep(for: .milliseconds(300))
        _ = await store.send(session.id, request: SendRequest(text: "two"))

        let result = await store.abortTurn(session.id)
        #expect(result.stopped)
        #expect(result.discarded == 0)
        #expect(result.paused)

        try await until(.seconds(15)) { await store.hasQueuedOrRunningTurn(session.id) == false }
        try await Task.sleep(for: .milliseconds(500))
        #expect(fake.starts == 1)
        #expect(await store.hasQueuedOrRunningTurn(session.id) == false)
        #expect(await store.queueSnapshot(session.id).queue.count == 1)
    }

    @Test("A fork's first turn is not mistaken for its parent's")
    func forkDoesNotStealTheParentsTurnSlot() async throws {
        let fake = try FakeClaude(holdSeconds: 3.0, forkExtraSeconds: 2.0)
        defer { fake.cleanUp() }
        let (store, _) = makeStore(fake)
        let parent = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(parent.id, request: SendRequest(text: "parent turn"))
        let started = ContinuousClock.now + .seconds(5)
        while await store.get(parent.id)?.claudeSessionID != "fake-session", ContinuousClock.now < started {
            try await Task.sleep(for: .milliseconds(20))
        }

        let forked = try #require(await store.fork(parent.id))
        #expect(forked.claudeSessionID == "fake-session")
        #expect(await store.hasQueuedOrRunningTurn(forked.id) == false)

        _ = await store.send(forked.id, request: SendRequest(text: "fork turn"))
        #expect(await store.hasQueuedOrRunningTurn(forked.id))
        #expect(await store.hasRunnerTurnInFlight(claudeSessionID: "fake-session"))

        let deadline = ContinuousClock.now + .seconds(6)
        while await store.hasQueuedOrRunningTurn(parent.id), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await store.hasQueuedOrRunningTurn(parent.id) == false)
        #expect(await store.hasRunnerTurnInFlight(claudeSessionID: "fake-session"))

        let settled = ContinuousClock.now + .seconds(8)
        while await store.hasRunnerTurnInFlight(claudeSessionID: "fake-session"), ContinuousClock.now < settled {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await store.hasRunnerTurnInFlight(claudeSessionID: "fake-session") == false)
    }
}

/// The list's `active` flag must follow the bridge's own knowledge of a running turn, not just
/// transcript recency — a single quiet tool can run for ten minutes without writing a byte, and
/// the row must stay live the whole time.
@Suite("Runner liveness")
struct RunnerLivenessTests {
    @Test("A session with a bridge-run turn lists as active even with a silent transcript")
    func runnerTurnIsLive() async throws {
        let fake = try FakeClaude(holdSeconds: 0.8)
        defer { fake.cleanUp() }
        let (store, _) = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        let before = await store.list().first { $0.id == session.id }
        #expect(before?.active != true)

        _ = await store.send(session.id, request: SendRequest(text: "work quietly"))
        try await until(.seconds(10)) { fake.starts >= 1 }
        let during = await store.list().first { $0.id == session.id }
        #expect(during?.active == true, "a held turn must read as live with no transcript growth")

        try await until(.seconds(10)) { await store.hasQueuedOrRunningTurn(session.id) == false }
        let after = await store.list().first { $0.id == session.id }
        #expect(after?.active != true)
    }
}
