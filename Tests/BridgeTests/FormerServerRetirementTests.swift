import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import Testing

@testable import tailscode_server

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A former server that answers what it was told to, path by path, and keeps what it was asked.
final class ScriptedFormerServer: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String: (Int, String)] = [:]
    private var requests: [URLRequest] = []

    func answer(_ path: String, _ body: String, status: Int = 200) {
        lock.withLock { answers[path] = (status, body) }
    }

    func goSilent() { lock.withLock { answers = [:] } }

    var asked: [String] {
        lock.withLock {
            requests.compactMap { request in
                request.url.map { $0.path + ($0.query.map { "?\($0)" } ?? "") }
            }
        }
    }

    var hosts: Set<String> {
        lock.withLock { Set(requests.compactMap { $0.url }.map { "\($0.host ?? ""):\($0.port ?? 0)" }) }
    }

    var proofs: Set<String> {
        lock.withLock { Set(requests.map { $0.value(forHTTPHeaderField: "Authorization") ?? "none" }) }
    }

    func respond(_ request: URLRequest) -> FormerServerAnswer? {
        lock.withLock {
            requests.append(request)
            guard let url = request.url else { return nil }
            let asked = url.path + (url.query.map { "?\($0)" } ?? "")
            guard let (status, body) = answers[asked] ?? answers[url.path] else { return nil }
            return FormerServerAnswer(status: status, body: Data(body.utf8))
        }
    }

    func pulse(_ desk: FormerServerDesk) -> FormerServerPulse {
        FormerServerPulse(desk: desk) { self.respond($0) }
    }
}

@Suite("Whether a former server is in the middle of a turn")
struct FormerServerPulseTests {
    private func pulse(_ server: ScriptedFormerServer, settings: [String: String] = [:]) throws -> (
        FormerServerPulse, ServiceHome
    ) {
        let home = try ServiceHome()
        for (file, text) in settings { try home.write(text, to: file) }
        return (server.pulse(home.desk(.systemd, ServiceManager())), home)
    }

    @Test("omp-bridge is busy while its machine is not quiet")
    func ompBridge() async throws {
        let server = ScriptedFormerServer()
        let (pulse, home) = try pulse(server)
        defer { home.remove() }
        server.answer("/update", #"{"busy": {"quiet": false, "turns": 2}, "commit": "abc"}"#)
        #expect(await pulse.isBusy(.omp))
        server.answer("/update", #"{"busy": {"quiet": false, "turns": 0, "reason": "a command runs"}}"#)
        #expect(await pulse.isBusy(.omp))
        server.answer("/update", #"{"busy": {"quiet": true, "turns": 0}}"#)
        #expect(await pulse.isBusy(.omp) == false)
        #expect(server.asked.allSatisfy { $0 == "/update" })
    }

    @Test("opencode 2 is busy while its map of sessions in flight names one")
    func opencodeTwo() async throws {
        let server = ScriptedFormerServer()
        let (pulse, home) = try pulse(server)
        defer { home.remove() }
        server.answer("/api/session/active", #"{"data": {}}"#)
        #expect(await pulse.isBusy(.opencode) == false)
        for type in ["running", "busy", "retry"] {
            server.answer("/api/session/active", #"{"data": {"ses_1": {"type": "\#(type)"}}}"#)
            #expect(await pulse.isBusy(.opencode))
        }
        server.answer("/api/session/active", #"{"data": {"ses_1": {"type": "idle"}}}"#)
        #expect(await pulse.isBusy(.opencode) == false)
        #expect(server.asked.allSatisfy { $0 == "/api/session/active" })
    }

    @Test("opencode 1 keeps its map per project, so every project is asked until one is busy")
    func opencodeOne() async throws {
        let server = ScriptedFormerServer()
        let (pulse, home) = try pulse(server)
        defer { home.remove() }
        server.answer("/api/session/active", "not found", status: 404)
        server.answer(
            "/project",
            #"[{"id": "a", "worktree": "/home/me/one"}, {"id": "b", "worktree": "/home/me/my code+notes"}, {"id": "c", "worktree": "/home/me/one"}]"#)
        server.answer("/session/status", "{}")
        #expect(await pulse.isBusy(.opencode) == false)
        #expect(
            server.asked == [
                "/api/session/active", "/project", "/session/status?directory=/home/me/one",
                "/session/status?directory=/home/me/my%20code%2Bnotes",
            ])
        server.answer(
            "/session/status?directory=/home/me/my%20code%2Bnotes", #"{"ses_9": {"type": "busy"}}"#)
        #expect(await pulse.isBusy(.opencode))
        server.answer(
            "/session/status?directory=/home/me/my%20code%2Bnotes", #"{"ses_9": {"type": "idle"}}"#)
        #expect(await pulse.isBusy(.opencode) == false)
    }

    @Test("a server that does not answer, refuses or says something else counts as quiet")
    func unreadableIsQuiet() async throws {
        let server = ScriptedFormerServer()
        let (pulse, home) = try pulse(server)
        defer { home.remove() }
        #expect(await pulse.isBusy(.omp) == false)
        #expect(await pulse.isBusy(.opencode) == false)
        server.answer("/update", #"{"busy": {"quiet": false}}"#, status: 401)
        server.answer("/api/session/active", #"{"data": {"s": {"type": "busy"}}}"#, status: 401)
        #expect(await pulse.isBusy(.omp) == false)
        #expect(await pulse.isBusy(.opencode) == false)
        server.answer("/update", #"{"commit": "an omp-bridge from before it counted"}"#)
        server.answer("/api/session/active", "<html>the web app</html>")
        server.answer("/project", "<html>the web app</html>")
        #expect(await pulse.isBusy(.omp) == false)
        #expect(await pulse.isBusy(.opencode) == false)
    }

    @Test("each server is asked where its settings say it listens, signed in with its own password")
    func asksAtItsOwnDoor() async throws {
        let server = ScriptedFormerServer()
        let (pulse, home) = try pulse(
            server,
            settings: [
                ".config/opencode-serve.env": "OPENCODE_SERVE_PORT=4196\nOPENCODE_SERVER_PASSWORD=old pass\n",
                ".config/omp-bridge.env": "OMP_PORT=4299\nOMP_BIND=100.64.0.7\n",
            ])
        defer { home.remove() }
        #expect(pulse.address(of: .opencode) == "http://127.0.0.1:4196")
        #expect(pulse.address(of: .omp) == "http://100.64.0.7:4299")
        _ = await pulse.isBusy(.opencode)
        #expect(server.hosts == ["127.0.0.1:4196"])
        #expect(server.proofs == ["Basic " + Data("opencode:old pass".utf8).base64EncodedString()])
    }

    @Test("without settings a server is asked on this machine at its usual port, unsigned")
    func usualDoor() async throws {
        let server = ScriptedFormerServer()
        let (pulse, home) = try pulse(server, settings: [".config/omp-bridge.env": "OMP_BIND=0.0.0.0\n"])
        defer { home.remove() }
        #expect(pulse.address(of: .opencode) == "http://127.0.0.1:4096")
        #expect(pulse.address(of: .omp) == "http://127.0.0.1:4099")
        _ = await pulse.isBusy(.omp)
        #expect(server.proofs == ["none"])
    }

    @Test("the bridge's own asker reaches a server on this machine and signs in to it")
    func asksOverRealHTTP() async throws {
        let router = Router()
        router.get("update") { request, _ -> Response in
            let signed = request.headers[.authorization] == "Basic " + Data("omp:old pass".utf8).base64EncodedString()
            return Response(
                status: signed ? .ok : .unauthorized, headers: [.contentType: "application/json"],
                body: .init(byteBuffer: ByteBuffer(string: #"{"busy": {"quiet": false, "turns": 1}}"#)))
        }
        let (ports, bound) = AsyncStream<Int>.makeStream()
        let app = Application(
            router: router, configuration: .init(address: .hostname("127.0.0.1", port: 0)),
            onServerRunning: { bound.yield($0.localAddress?.port ?? 0) })
        let serving = Task { try await app.runService() }
        defer { serving.cancel() }
        let port = await ports.first { _ in true } ?? 0
        let home = try ServiceHome()
        defer { home.remove() }
        let desk = home.desk(.systemd, ServiceManager())
        try home.write("OMP_PORT=\(port)\nOMP_PASSWORD=\"old pass\"\n", to: ".config/omp-bridge.env")
        #expect(await FormerServerPulse.machine(desk: desk).isBusy(.omp))
        try home.write("OMP_PORT=\(port)\nOMP_PASSWORD=wrong\n", to: ".config/omp-bridge.env")
        #expect(await FormerServerPulse.machine(desk: desk).isBusy(.omp) == false)
        try home.write("OMP_PORT=1\n", to: ".config/omp-bridge.env")
        #expect(await FormerServerPulse.machine(desk: desk).isBusy(.omp) == false)
    }

    @Test("an address written the long way is asked in brackets")
    func longAddress() async throws {
        let server = ScriptedFormerServer()
        let (pulse, home) = try pulse(server, settings: [".config/omp-bridge.env": "OMP_BIND=fd7a:115c::7\n"])
        defer { home.remove() }
        #expect(pulse.address(of: .omp) == "http://[fd7a:115c::7]:4099")
    }
}

@Suite("Turning a former server off once it is quiet")
struct FormerServerRetirementTests {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var moment = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { moment } }
        func pass(_ seconds: TimeInterval) { lock.withLock { moment += seconds } }
    }

    private final class Hosting: @unchecked Sendable {
        private let lock = NSLock()
        private var hosted = true
        var isHosted: Bool {
            get { lock.withLock { hosted } }
            set { lock.withLock { hosted = newValue } }
        }
    }

    /// A machine with omp-bridge up under systemd, the server it is asked through, and the file
    /// a retirement keeps what it waits for in.
    private struct Machine {
        let home: ServiceHome
        let services = ServiceManager(up: ["omp-bridge.service"], enabled: ["omp-bridge.service"])
        let server = ScriptedFormerServer()
        let clock = Clock()
        let hosting = Hosting()

        init() throws {
            home = try ServiceHome()
            try home.unit("omp-bridge.service", opening: "[Unit]")
        }

        var file: URL { home.root.appendingPathComponent("state/former-servers.json") }
        var kept: [String: Date] {
            (try? JSONDecoder().decode([String: Date].self, from: Data(contentsOf: file))) ?? [:]
        }

        func busy(_ busy: Bool) { server.answer("/update", #"{"busy": {"quiet": \#(!busy), "turns": 1}}"#) }

        func retirement() -> FormerServerRetirement {
            let desk = home.desk(.systemd, services)
            let clock = clock
            let hosting = hosting
            return FormerServerRetirement(
                desk: desk, pulse: server.pulse(desk), file: file, pause: .milliseconds(20),
                now: { clock.now }, hosts: { _ in hosting.isHosted })
        }
    }

    @Test("a quiet server is turned off at once and nothing is left waiting")
    func quietGoesAtOnce() async throws {
        let machine = try Machine()
        defer { machine.home.remove() }
        machine.busy(false)
        let retirement = machine.retirement()
        #expect(await retirement.retire(.omp) == FormerServerReport(agent: "omp", state: .off))
        #expect(machine.services.changes == ["systemctl --user disable --now omp-bridge.service"])
        #expect(await retirement.isWaiting == false)
        #expect(FileManager.default.fileExists(atPath: machine.file.path) == false)
    }

    @Test("a server in the middle of a turn stays up, and the bridge turns it off when the turn is over")
    func busyWaits() async throws {
        let machine = try Machine()
        defer { machine.home.remove() }
        machine.busy(true)
        let retirement = machine.retirement()
        #expect(await retirement.retire(.omp) == FormerServerReport(agent: "omp", state: .busy))
        #expect(await retirement.retire(.omp)?.state == .busy)
        try await Task.sleep(for: .milliseconds(120))
        #expect(machine.services.changes.isEmpty)
        #expect(await retirement.report().first { $0.agent == "omp" }?.state == .busy)
        #expect(machine.kept.keys.sorted() == ["omp"])
        machine.busy(false)
        #expect(await eventually(timeout: 10) { machine.services.changes.count == 1 })
        #expect(await eventually(timeout: 10) { await retirement.isWaiting == false })
        #expect(await retirement.report().first { $0.agent == "omp" }?.state == .off)
        #expect(machine.kept.isEmpty)
    }

    @Test("what waits is carried over a restart of the bridge")
    func carriedOverARestart() async throws {
        let machine = try Machine()
        defer { machine.home.remove() }
        machine.busy(true)
        try FileManager.default.createDirectory(
            at: machine.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(["omp": machine.clock.now]).write(to: machine.file)
        let next = machine.retirement()
        #expect(await next.report().first { $0.agent == "omp" }?.state == .busy)
        await next.resume()
        machine.busy(false)
        #expect(await eventually(timeout: 10) { machine.services.changes.count == 1 })
    }

    @Test("a server that goes silent in the middle of its turn is turned off")
    func silentIsQuiet() async throws {
        let machine = try Machine()
        defer { machine.home.remove() }
        machine.busy(true)
        let retirement = machine.retirement()
        #expect(await retirement.retire(.omp)?.state == .busy)
        machine.server.goSilent()
        #expect(await eventually(timeout: 10) { machine.services.changes.count == 1 })
    }

    @Test("while the bridge does not host the agent, its server stays, asked or waited for")
    func staysWhileNotHosted() async throws {
        let machine = try Machine()
        defer { machine.home.remove() }
        machine.busy(false)
        machine.hosting.isHosted = false
        let retirement = machine.retirement()
        #expect(await retirement.retire(.omp) == nil)
        machine.hosting.isHosted = true
        machine.busy(true)
        #expect(await retirement.retire(.omp)?.state == .busy)
        machine.hosting.isHosted = false
        machine.busy(false)
        try await Task.sleep(for: .milliseconds(150))
        #expect(machine.services.changes.isEmpty)
        machine.hosting.isHosted = true
        #expect(await eventually(timeout: 10) { machine.services.changes.count == 1 })
    }

    @Test("a server never found quiet in a week is no longer waited for")
    func letGoAfterAWeek() async throws {
        let machine = try Machine()
        defer { machine.home.remove() }
        machine.busy(true)
        let retirement = machine.retirement()
        #expect(await retirement.retire(.omp)?.state == .busy)
        machine.clock.pass(FormerServerRetirement.patience + 1)
        #expect(await eventually(timeout: 10) { await retirement.isWaiting == false })
        #expect(machine.services.changes.isEmpty)
        #expect(await retirement.report().first { $0.agent == "omp" }?.state == .running)
        #expect(machine.kept.isEmpty)
    }

    @Test("a server somebody turned off meanwhile is no longer waited for")
    func turnedOffMeanwhile() async throws {
        let machine = try Machine()
        defer { machine.home.remove() }
        machine.busy(true)
        let retirement = machine.retirement()
        #expect(await retirement.retire(.omp)?.state == .busy)
        _ = machine.services.answer("systemctl", ["--user", "disable", "--now", "omp-bridge.service"])
        #expect(await eventually(timeout: 10) { await retirement.isWaiting == false })
        #expect(await retirement.report().first { $0.agent == "omp" }?.state == .off)
    }
}
