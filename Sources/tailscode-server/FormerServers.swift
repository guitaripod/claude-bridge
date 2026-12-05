import Foundation

/// A server an agent was reached through before this bridge hosted it: `opencode serve` as
/// Tailscode's installer set it up, and omp-bridge. Once a device has moved an agent's chats
/// here nothing talks to that server any more, so the bridge turns its service off: stopped and
/// kept from starting again, with every file left where it is, so `systemctl --user enable` or
/// `launchctl enable` brings it back.
struct FormerServer: Sendable, Equatable {
    /// The id this bridge hosts the agent under.
    var agent: String
    /// Its systemd user units, in the order they are stopped: what restarts the server first.
    var units: [String]
    /// Its launchd agents, in the same order.
    var labels: [String]
    /// The word a service file of that name carries when it was set up for Tailscode: the
    /// installer writes it at the top of every file of its own, and a unit written by hand from
    /// the app's earlier instructions says it in its description. Read without regard to case.
    /// Nil where the file's name alone says what it is for.
    var sign: String?
    /// Where its installer keeps the password, under the home directory, and the name it has
    /// there.
    var passwordFile: String
    var passwordKey: String
    /// Where it listens on this machine, as the same file says it, and how it is asked whether a
    /// turn is running on it (``FormerServerPulse``).
    var door: Door

    struct Door: Sendable, Equatable {
        /// The name it is signed in to with the password.
        var user: String
        var portKey: String
        var port: Int
        /// The setting that names the address it listens on, nil where it listens on all of them.
        var bindKey: String?
        var speaks: Tongue
    }

    enum Tongue: Sendable, Equatable {
        case opencode
        case ompBridge
    }

    static let opencode = FormerServer(
        agent: "opencode",
        units: ["opencode-serve-refresh.timer", "opencode-serve-refresh.service", "opencode-serve.service"],
        labels: ["io.github.guitaripod.opencode-serve.refresh", "io.github.guitaripod.opencode-serve"],
        sign: "tailscode",
        passwordFile: ".config/opencode-serve.env", passwordKey: "OPENCODE_SERVER_PASSWORD",
        door: Door(user: "opencode", portKey: "OPENCODE_SERVE_PORT", port: 4096, bindKey: nil, speaks: .opencode))

    static let omp = FormerServer(
        agent: "omp", units: ["omp-bridge.service"], labels: ["com.omp.bridge"], sign: nil,
        passwordFile: ".config/omp-bridge.env", passwordKey: "OMP_PASSWORD",
        door: Door(user: "omp", portKey: "OMP_PORT", port: 4099, bindKey: "OMP_BIND", speaks: .ompBridge))

    static let all = [opencode, omp]

    static func of(_ agent: String) -> FormerServer? { all.first { $0.agent == agent } }
}

/// What became of a former server's service on this machine.
enum FormerServerState: String, Codable, Sendable {
    /// Up, or set to come up at the next login.
    case running
    /// Up and in the middle of a turn, which stopping it would end: it is turned off by the
    /// bridge itself as soon as it is quiet.
    case busy
    /// Stopped and kept from starting.
    case off
    /// No service of that name is here.
    case absent
    /// A service of that name is here and nothing in it says it was set up for Tailscode: it is
    /// its owner's and is left alone.
    case kept
}

struct FormerServerReport: Codable, Sendable, Equatable {
    var agent: String
    var state: FormerServerState
}

/// The former servers' services on this machine, read and turned off through the service
/// manager the machine has.
struct FormerServerDesk: Sendable {
    enum Manager: Sendable, Equatable {
        case systemd
        /// With the id of the user whose agents these are.
        case launchd(user: String)
    }

    var manager: Manager
    var home: String
    /// Runs a service manager's command and gives back what it printed.
    var run: @Sendable (_ executable: String, _ arguments: [String]) -> String

    static func machine(home: String) -> FormerServerDesk {
        #if os(macOS)
            let manager = Manager.launchd(user: String(getuid()))
        #else
            let manager = Manager.systemd
        #endif
        return FormerServerDesk(manager: manager, home: home) { Shell.run($0, $1, timeout: 20) }
    }

    func report() -> [FormerServerReport] {
        FormerServer.all.map { FormerServerReport(agent: $0.agent, state: state(of: $0)) }
    }

    func state(of server: FormerServer) -> FormerServerState {
        guard let main = names(of: server).last, exists(main) else { return .absent }
        guard isOurs(main, of: server) else { return .kept }
        return names(of: server).contains { exists($0) && isUp($0) } ? .running : .off
    }

    /// Stops the server's services and keeps them from starting again. Where the server itself
    /// is its owner's, nothing beside it is touched either.
    @discardableResult
    func retire(_ server: FormerServer) -> FormerServerReport {
        guard state(of: server) == .running else {
            return FormerServerReport(agent: server.agent, state: state(of: server))
        }
        for name in names(of: server) where exists(name) && isOurs(name, of: server) {
            switch manager {
            case .systemd:
                _ = run("systemctl", ["--user", "disable", "--now", name])
            case .launchd(let user):
                _ = run("launchctl", ["disable", "gui/\(user)/\(name)"])
                _ = run("launchctl", ["bootout", "gui/\(user)/\(name)"])
            }
        }
        return FormerServerReport(agent: server.agent, state: state(of: server))
    }

    /// The password the server's installer saved, nil where there is none: a server set up
    /// another way, or one that asked for no password.
    func password(of server: FormerServer) -> String? {
        setting(server.passwordKey, of: server)
    }

    /// One setting from the file the server's installer keeps its settings in.
    func setting(_ key: String, of server: FormerServer) -> String? {
        let path = "\(home)/\(server.passwordFile)"
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        return EnvironmentFile.value(of: key, in: text)
    }

    private func names(of server: FormerServer) -> [String] {
        switch manager {
        case .systemd: return server.units
        case .launchd: return server.labels
        }
    }

    private func file(_ name: String) -> String {
        switch manager {
        case .systemd: return "\(home)/.config/systemd/user/\(name)"
        case .launchd: return "\(home)/Library/LaunchAgents/\(name).plist"
        }
    }

    private func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: file(name))
    }

    private func isOurs(_ name: String, of server: FormerServer) -> Bool {
        guard let sign = server.sign else { return true }
        guard let text = try? String(contentsOfFile: file(name), encoding: .utf8) else { return false }
        return text.range(of: sign, options: .caseInsensitive) != nil
    }

    /// Whether the service runs now or would start by itself.
    private func isUp(_ name: String) -> Bool {
        switch manager {
        case .systemd:
            let active = said("systemctl", ["--user", "is-active", name])
            let enabled = said("systemctl", ["--user", "is-enabled", name])
            return ["active", "activating", "reloading"].contains(active) || enabled == "enabled"
        case .launchd(let user):
            if !said("launchctl", ["print", "gui/\(user)/\(name)"]).isEmpty { return true }
            let disabled = run("launchctl", ["print-disabled", "gui/\(user)"])
            return !disabled.split(whereSeparator: \.isNewline).contains { line in
                line.contains("\"\(name)\"") && (line.contains("=> disabled") || line.contains("=> true"))
            }
        }
    }

    private func said(_ executable: String, _ arguments: [String]) -> String {
        run(executable, arguments).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A file of settings a shell reads before it starts a server.
enum EnvironmentFile {
    /// One setting, as a shell would read it: an `export` in front and quotes around the value
    /// are not part of it. The last line that sets it wins.
    static func value(of key: String, in text: String) -> String? {
        var found: String?
        for line in text.split(whereSeparator: \.isNewline) {
            var rest = line.trimmingCharacters(in: .whitespaces)
            if rest.hasPrefix("export ") { rest = String(rest.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            guard rest.hasPrefix("\(key)=") else { continue }
            var value = String(rest.dropFirst(key.count + 1))
            for quote in ["\"", "'"] where value.count >= 2 && value.hasPrefix(quote) && value.hasSuffix(quote) {
                value = String(value.dropFirst().dropLast())
            }
            found = value
        }
        return found?.isEmpty == false ? found : nil
    }
}

/// Hands this bridge's password to a device that proves it held a former server's.
///
/// A device that reached this machine through `opencode serve` or omp-bridge was trusted with
/// everything that server could do here, a shell included. When the bridge wants a password the
/// device does not hold, the former server's own password, as its installer saved it on this
/// machine, is that proof, so nobody walks to the machine for a pairing link. A former server
/// that had no password proves nothing and is answered with a refusal, and so are guesses: a
/// handful of wrong ones closes the door for a while.
actor FormerPairing {
    enum Answer: Equatable, Sendable {
        case key(String)
        case refused
        case tooMany
        /// This bridge has no password to hand over.
        case nothing
    }

    private let password: String
    private let desk: FormerServerDesk
    private let now: @Sendable () -> Date
    private var misses: [Date] = []

    init(password: String, desk: FormerServerDesk, now: @escaping @Sendable () -> Date = { Date() }) {
        self.password = password
        self.desk = desk
        self.now = now
    }

    func key(agent: String, proving supplied: String) -> Answer {
        guard !password.isEmpty else { return .nothing }
        let moment = now()
        misses.removeAll { moment.timeIntervalSince($0) > Self.window }
        guard misses.count < Self.allowedMisses else { return .tooMany }
        guard let server = FormerServer.of(agent), let saved = desk.password(of: server),
            !supplied.isEmpty, AccessMiddleware.matches(supplied, saved)
        else {
            misses.append(moment)
            return .refused
        }
        return .key(password)
    }

    static let path = "/pairing/former"
    static let allowedMisses = 5
    static let window: TimeInterval = 600
}
