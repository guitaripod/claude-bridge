import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import Testing

@testable import claude_bridge

/// A service manager that keeps what it was told: which services are up, which start by
/// themselves, and every command in the order it came.
final class ServiceManager: @unchecked Sendable {
    private let lock = NSLock()
    private var up: Set<String>
    private var enabled: Set<String>
    private var disabled: Set<String> = []
    private var asked: [String] = []

    init(up: Set<String> = [], enabled: Set<String> = []) {
        self.up = up
        self.enabled = enabled
    }

    var changes: [String] {
        lock.withLock { asked.filter { $0.contains(" disable ") || $0.contains(" bootout ") } }
    }

    func answer(_ executable: String, _ arguments: [String]) -> String {
        lock.withLock {
            asked.append(([executable] + arguments).joined(separator: " "))
            return executable == "systemctl" ? systemd(arguments) : launchd(arguments)
        }
    }

    private func systemd(_ arguments: [String]) -> String {
        guard arguments.first == "--user", arguments.count >= 3 else { return "" }
        let name = arguments.last ?? ""
        switch arguments[1] {
        case "is-active": return up.contains(name) ? "active\n" : "inactive\n"
        case "is-enabled": return enabled.contains(name) ? "enabled\n" : "disabled\n"
        case "disable":
            up.remove(name)
            enabled.remove(name)
            return ""
        default: return ""
        }
    }

    private func launchd(_ arguments: [String]) -> String {
        let label = (arguments.last ?? "").split(separator: "/").last.map(String.init) ?? ""
        switch arguments.first {
        case "print": return up.contains(label) ? "\(label) = {\n\tstate = running\n}\n" : ""
        case "print-disabled":
            let rows = disabled.sorted().map { "\t\t\"\($0)\" => disabled" }
            return (["disabled services = {"] + rows + ["}"]).joined(separator: "\n")
        case "disable":
            disabled.insert(label)
            return ""
        case "bootout":
            up.remove(label)
            return ""
        default: return ""
        }
    }
}

/// A home directory with the service files a former server's installer leaves.
struct ServiceHome {
    let root: URL

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("former-servers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func unit(_ name: String, opening: String) throws {
        try write("\(opening)\n[Unit]\nDescription=a server\n", to: ".config/systemd/user/\(name)")
    }

    func agent(_ label: String, comment: String) throws {
        let text = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            \(comment)
            <plist version="1.0"><dict><key>Label</key><string>\(label)</string></dict></plist>
            """
        try write(text, to: "Library/LaunchAgents/\(label).plist")
    }

    func write(_ text: String, to path: String) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    func desk(_ manager: FormerServerDesk.Manager, _ services: ServiceManager) -> FormerServerDesk {
        FormerServerDesk(manager: manager, home: root.path) { services.answer($0, $1) }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Suite("Former servers")
struct FormerServerTests {
    private static let ours = "# managed by tailscode"

    @Test("opencode serve under systemd is stopped, timer first, and kept from starting")
    func retiresOpencodeUnderSystemd() throws {
        let home = try ServiceHome()
        defer { home.remove() }
        for unit in FormerServer.opencode.units { try home.unit(unit, opening: Self.ours) }
        let services = ServiceManager(
            up: ["opencode-serve.service", "opencode-serve-refresh.timer"],
            enabled: ["opencode-serve.service", "opencode-serve-refresh.timer"])
        let desk = home.desk(.systemd, services)
        #expect(desk.state(of: .opencode) == .running)
        #expect(desk.retire(.opencode) == FormerServerReport(agent: "opencode", state: .off))
        #expect(
            services.changes == [
                "systemctl --user disable --now opencode-serve-refresh.timer",
                "systemctl --user disable --now opencode-serve-refresh.service",
                "systemctl --user disable --now opencode-serve.service",
            ])
        #expect(desk.state(of: .opencode) == .off)
    }

    @Test("a stopped service that would start at the next login still counts as running")
    func enabledIsRunning() throws {
        let home = try ServiceHome()
        defer { home.remove() }
        try home.unit("omp-bridge.service", opening: "[Unit]")
        let desk = home.desk(.systemd, ServiceManager(enabled: ["omp-bridge.service"]))
        #expect(desk.state(of: .omp) == .running)
    }

    @Test("a service somebody wrote themselves is theirs and is not touched")
    func keepsTheirs() throws {
        let home = try ServiceHome()
        defer { home.remove() }
        try home.unit("opencode-serve.service", opening: "# my own opencode")
        let services = ServiceManager(up: ["opencode-serve.service"], enabled: ["opencode-serve.service"])
        let desk = home.desk(.systemd, services)
        #expect(desk.state(of: .opencode) == .kept)
        #expect(desk.retire(.opencode).state == .kept)
        #expect(services.changes.isEmpty)
    }

    @Test("a unit written by hand from the app's earlier instructions says what it is for")
    func retiresAHandWrittenUnit() throws {
        let home = try ServiceHome()
        defer { home.remove() }
        try home.write(
            "[Unit]\nDescription=opencode headless server (HTTP + SSE API for Tailscode)\n\n[Service]\nExecStart=/usr/bin/opencode serve\n",
            to: ".config/systemd/user/opencode-serve.service")
        let services = ServiceManager(up: ["opencode-serve.service"], enabled: ["opencode-serve.service"])
        let desk = home.desk(.systemd, services)
        #expect(desk.retire(.opencode).state == .off)
        #expect(services.changes == ["systemctl --user disable --now opencode-serve.service"])
    }

    @Test("where the server is its owner's, the installer's own helpers beside it stay too")
    func keepsEverythingBesideTheirs() throws {
        let home = try ServiceHome()
        defer { home.remove() }
        try home.unit("opencode-serve.service", opening: "# my own opencode")
        try home.unit("opencode-serve-refresh.timer", opening: Self.ours)
        let services = ServiceManager(
            up: ["opencode-serve.service", "opencode-serve-refresh.timer"],
            enabled: ["opencode-serve.service", "opencode-serve-refresh.timer"])
        #expect(home.desk(.systemd, services).retire(.opencode).state == .kept)
        #expect(services.changes.isEmpty)
    }

    @Test("retiring twice asks the service manager for nothing the second time")
    func retiringTwice() throws {
        let home = try ServiceHome()
        defer { home.remove() }
        try home.unit("omp-bridge.service", opening: "[Unit]")
        let services = ServiceManager(up: ["omp-bridge.service"], enabled: ["omp-bridge.service"])
        let desk = home.desk(.systemd, services)
        desk.retire(.omp)
        let asked = services.changes.count
        #expect(desk.retire(.omp).state == .off)
        #expect(services.changes.count == asked)
    }

    @Test("a machine with no such service has nothing to turn off")
    func absent() throws {
        let home = try ServiceHome()
        defer { home.remove() }
        let services = ServiceManager()
        let desk = home.desk(.systemd, services)
        #expect(desk.report() == [
            FormerServerReport(agent: "opencode", state: .absent),
            FormerServerReport(agent: "omp", state: .absent),
        ])
        #expect(desk.retire(.omp).state == .absent)
        #expect(services.changes.isEmpty)
    }

    @Test("omp-bridge's unit carries no marker and is its installer's by name")
    func retiresOmpBridge() throws {
        let home = try ServiceHome()
        defer { home.remove() }
        try home.unit("omp-bridge.service", opening: "[Unit]")
        let services = ServiceManager(up: ["omp-bridge.service"], enabled: ["omp-bridge.service"])
        let desk = home.desk(.systemd, services)
        #expect(desk.retire(.omp).state == .off)
        #expect(services.changes == ["systemctl --user disable --now omp-bridge.service"])
    }

    @Test("under launchd an agent is disabled, so a login does not load it, and then let go")
    func retiresUnderLaunchd() throws {
        let home = try ServiceHome()
        defer { home.remove() }
        for label in FormerServer.opencode.labels {
            try home.agent(label, comment: "<!-- \(Self.ours) -->")
        }
        let services = ServiceManager(up: Set(FormerServer.opencode.labels))
        let desk = home.desk(.launchd(user: "501"), services)
        #expect(desk.state(of: .opencode) == .running)
        #expect(desk.retire(.opencode).state == .off)
        #expect(
            services.changes == [
                "launchctl disable gui/501/io.github.guitaripod.opencode-serve.refresh",
                "launchctl bootout gui/501/io.github.guitaripod.opencode-serve.refresh",
                "launchctl disable gui/501/io.github.guitaripod.opencode-serve",
                "launchctl bootout gui/501/io.github.guitaripod.opencode-serve",
            ])
    }

    @Test("an agent launchd has not loaded and nobody disabled would load at the next login")
    func unloadedAgentIsRunning() throws {
        let home = try ServiceHome()
        defer { home.remove() }
        try home.agent("com.omp.bridge", comment: "<!-- omp-bridge -->")
        let desk = home.desk(.launchd(user: "501"), ServiceManager())
        #expect(desk.state(of: .omp) == .running)
        #expect(desk.retire(.omp).state == .off)
    }

    @Test("a launch agent without the installer's words is kept")
    func keepsTheirAgent() throws {
        let home = try ServiceHome()
        defer { home.remove() }
        try home.agent("io.github.guitaripod.opencode-serve", comment: "<!-- mine -->")
        let services = ServiceManager(up: ["io.github.guitaripod.opencode-serve"])
        let desk = home.desk(.launchd(user: "501"), services)
        #expect(desk.retire(.opencode).state == .kept)
        #expect(services.changes.isEmpty)
    }

    @Test("an environment file is read as a shell reads it")
    func readsEnvironmentFiles() {
        #expect(FormerServerDesk.value(of: "OMP_PASSWORD", in: "OMP_PASSWORD=\"abc def\"\n") == "abc def")
        #expect(FormerServerDesk.value(of: "A", in: "export A='one'\nB=two\n") == "one")
        #expect(FormerServerDesk.value(of: "A", in: "A=first\nA=second\n") == "second")
        #expect(FormerServerDesk.value(of: "A", in: "AB=no\n# A=commented\n") == nil)
        #expect(FormerServerDesk.value(of: "A", in: "A=\n") == nil)
        #expect(FormerServerDesk.value(of: "A", in: "A=\"\"\n") == nil)
    }
}

@Suite("Pairing through a former server")
struct FormerPairingTests {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var moment = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { moment } }
        func pass(_ seconds: TimeInterval) { lock.withLock { moment += seconds } }
    }

    private func home(opencode: String? = "old-secret") throws -> ServiceHome {
        let home = try ServiceHome()
        if let opencode {
            try home.write(
                "OPENCODE_SERVE_PORT=4096\nOPENCODE_SERVER_PASSWORD=\(opencode)\n",
                to: ".config/opencode-serve.env")
        }
        return home
    }

    @Test("the former server's own password is answered with the bridge's")
    func handsOverTheKey() async throws {
        let home = try home()
        defer { home.remove() }
        let pairing = FormerPairing(password: "bridge-secret", desk: home.desk(.systemd, ServiceManager()))
        #expect(await pairing.key(agent: "opencode", proving: "old-secret") == .key("bridge-secret"))
    }

    @Test("a wrong password, another agent's, an unknown agent and an empty one are refused")
    func refuses() async throws {
        let home = try home()
        defer { home.remove() }
        let pairing = FormerPairing(password: "bridge-secret", desk: home.desk(.systemd, ServiceManager()))
        #expect(await pairing.key(agent: "opencode", proving: "old-secreT") == .refused)
        #expect(await pairing.key(agent: "omp", proving: "old-secret") == .refused)
        #expect(await pairing.key(agent: "claude", proving: "old-secret") == .refused)
        #expect(await pairing.key(agent: "opencode", proving: "") == .refused)
    }

    @Test("a former server that had no password proves nothing")
    func noSavedPassword() async throws {
        let home = try home(opencode: nil)
        defer { home.remove() }
        try home.write("OPENCODE_SERVER_PASSWORD=\n", to: ".config/opencode-serve.env")
        let pairing = FormerPairing(password: "bridge-secret", desk: home.desk(.systemd, ServiceManager()))
        #expect(await pairing.key(agent: "opencode", proving: "") == .refused)
        #expect(await pairing.key(agent: "opencode", proving: "anything") == .refused)
    }

    @Test("a bridge without a password has none to hand over")
    func nothingToHand() async throws {
        let home = try home()
        defer { home.remove() }
        let pairing = FormerPairing(password: "", desk: home.desk(.systemd, ServiceManager()))
        #expect(await pairing.key(agent: "opencode", proving: "old-secret") == .nothing)
    }

    @Test("five wrong guesses close the door, the right password included, until ten minutes pass")
    func guessesAreCounted() async throws {
        let home = try home()
        defer { home.remove() }
        let clock = Clock()
        let pairing = FormerPairing(
            password: "bridge-secret", desk: home.desk(.systemd, ServiceManager()), now: { clock.now })
        for guess in 0..<FormerPairing.allowedMisses {
            #expect(await pairing.key(agent: "opencode", proving: "guess-\(guess)") == .refused)
        }
        #expect(await pairing.key(agent: "opencode", proving: "old-secret") == .tooMany)
        clock.pass(FormerPairing.window + 1)
        #expect(await pairing.key(agent: "opencode", proving: "old-secret") == .key("bridge-secret"))
    }

    @Test("only that one route is asked before a device signs in")
    func oneRoutePassesTheDoor() {
        func request(_ method: HTTPRequest.Method, _ path: String) -> Request {
            Request(
                head: HTTPRequest(method: method, scheme: "http", authority: "machine:4098", path: path),
                body: RequestBody(buffer: ByteBuffer()))
        }
        #expect(AccessMiddleware.isAskedBeforeSignIn(request(.post, "/pairing/former")))
        #expect(!AccessMiddleware.isAskedBeforeSignIn(request(.get, "/pairing/former")))
        #expect(!AccessMiddleware.isAskedBeforeSignIn(request(.post, "/pairing/former/x")))
        #expect(!AccessMiddleware.isAskedBeforeSignIn(request(.post, "/former-servers/opencode/retire")))
    }
}
