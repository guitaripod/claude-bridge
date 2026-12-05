import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// What a move of the install wrote down about itself: how often it was tried for one version of
/// the program, why the last try was taken back, and the process that is at it now. It lives in
/// the state folder, read through the former folder's path, which leads there before the move,
/// after it and after one that was taken back.
struct InstallMoveJournal: Codable, Sendable, Equatable {
    var version: String
    var attempts: Int
    var reason: String?
    var pid: Int32?
    var startedAt: Date?

    static let allowedAttempts = 3
    /// How long a move is believed to be still at it by its process id alone.
    static let longestMove: TimeInterval = 600

    static func path(_ move: InstallMove) -> String { "\(move.formerFolder)/move.json" }

    static func read(_ move: InstallMove) -> InstallMoveJournal? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path(move))) else { return nil }
        return try? JSONCoding.decoder.decode(InstallMoveJournal.self, from: data)
    }

    func write(_ move: InstallMove) {
        guard let data = try? JSONCoding.encoder.encode(self) else { return }
        try? data.write(to: URL(fileURLWithPath: Self.path(move)), options: .atomic)
    }

    static func remove(_ move: InstallMove) {
        try? FileManager.default.removeItem(atPath: path(move))
    }

    /// Whether a move is at work right now: its process is there and it has not been at it longer
    /// than any move takes, which is what tells a number another process took after a restart.
    func isInFlight(now: Date = Date()) -> Bool {
        guard let pid, let startedAt, now.timeIntervalSince(startedAt) < Self.longestMove else { return false }
        return kill(pid, 0) == 0
    }

    /// Whether this version of the program may try once more.
    static func allowsAnother(_ journal: InstallMoveJournal?, version: String) -> Bool {
        guard let journal, journal.version == version else { return true }
        return journal.attempts < allowedAttempts
    }
}

/// Whether a moved server came up under its new service: it answers on its port, or its service
/// has kept one process alive for long enough that it is serving and merely out of this check's
/// reach, bound to an address that is not asked here.
struct InstallHealth: Sendable {
    var patience: TimeInterval = 60
    var steady: TimeInterval = 20
    var pause: Duration = .seconds(1)
    /// Whether anything answers HTTP at that address.
    var answers: @Sendable (_ address: String) async -> Bool

    static let machine = InstallHealth { address in
        guard let url = URL(string: "\(address)/health") else { return false }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 3
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        guard let (_, response) = try? await session.data(for: URLRequest(url: url)) else { return false }
        return response is HTTPURLResponse
    }

    func comesUp(_ move: InstallMove) async -> Bool {
        let address = Self.address(of: move)
        let deadline = Date().addingTimeInterval(patience)
        var held: (pid: String, since: Date)?
        while Date() < deadline {
            if await answers(address) { return true }
            if let pid = Self.process(of: move) {
                if held?.pid != pid { held = (pid, Date()) }
                if let held, Date().timeIntervalSince(held.since) >= steady { return true }
            } else {
                held = nil
            }
            try? await Task.sleep(for: pause)
        }
        return false
    }

    /// Where the moved server listens, as its settings and its service say it: the settings file
    /// is read last by the runner and wins.
    static func address(of move: InstallMove) -> String {
        let settings = (try? String(contentsOfFile: "\(move.ownFolder)/config.env", encoding: .utf8)) ?? ""
        let service = (try? String(contentsOfFile: move.serviceFile(move.to), encoding: .utf8)) ?? ""
        let port = EnvironmentFile.value(of: "BRIDGE_PORT", in: settings) ?? said("BRIDGE_PORT", in: service)
        let bound = EnvironmentFile.value(of: "BRIDGE_BIND", in: settings) ?? said("BRIDGE_BIND", in: service) ?? ""
        let host = ["", "0.0.0.0", "::", "*"].contains(bound) ? "127.0.0.1" : bound
        return "http://\(host.contains(":") ? "[\(host)]" : host):\(port.flatMap { Int($0) } ?? PairingCommand.defaultPort)"
    }

    /// A setting a service file gives its program: `Environment=NAME=value` in a unit, a key and
    /// its string in a launch agent.
    static func said(_ name: String, in service: String) -> String? {
        let key = NSRegularExpression.escapedPattern(for: name)
        for pattern in ["<key>\(key)</key>\\s*<string>([^<]*)</string>", "\(key)=\"?([^\"\\s]+)"] {
            guard let expression = try? NSRegularExpression(pattern: pattern),
                let match = expression.firstMatch(in: service, range: NSRange(service.startIndex..., in: service)),
                let value = Range(match.range(at: 1), in: service)
            else { continue }
            return String(service[value])
        }
        return nil
    }

    /// The process the new service runs now, nil while it has none.
    static func process(of move: InstallMove) -> String? {
        switch move.manager {
        case .systemd:
            let pid = move.run("systemctl", ["--user", "show", move.to.unit, "-p", "MainPID", "--value"]).output
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return pid.isEmpty || pid == "0" ? nil : pid
        case .launchd(let user):
            let printed = move.run("launchctl", ["print", "gui/\(user)/\(move.to.label)"]).output
            for line in printed.split(whereSeparator: \.isNewline) {
                let words = line.split(whereSeparator: \.isWhitespace)
                if words.count == 3, words[0] == "pid", words[1] == "=" { return String(words[2]) }
            }
            return nil
        }
    }
}

/// `tailscode-server rename-install`: the move, run as a process of its own.
enum InstallMoveCommand {
    static let word = "rename-install"

    static func isRequest(_ arguments: [String]) -> Bool {
        arguments.dropFirst().first == word
    }

    /// Moves the install and says what happened. The journal is written before the first step,
    /// so a move that never finishes still counts as a try.
    static func run(home: String, version: String = BridgeVersion.fallback) async -> Int32 {
        let move = InstallMove.machine(home: home)
        defer { InstallMoveHandOver.leave(move) }
        guard move.isOwed else {
            print("\(ServerIdentity.program): nothing to move: this install carries its own name already, or its service was set up by hand.")
            return 0
        }
        let before = InstallMoveJournal.read(move)
        let attempts = before?.version == version ? (before?.attempts ?? 0) + 1 : 1
        InstallMoveJournal(
            version: version, attempts: attempts, reason: nil, pid: getpid(), startedAt: Date()
        ).write(move)
        switch await move.move() {
        case .moved:
            InstallMoveJournal.remove(move)
            print("\(ServerIdentity.program): moved this install to \(move.ownFolder) and \(move.serviceName(move.to)).")
            return 0
        case .failed(let reason):
            InstallMoveJournal(version: version, attempts: attempts, reason: reason, pid: nil, startedAt: nil)
                .write(move)
            print("\(ServerIdentity.program): the install stays under its former name: \(reason).")
            return 1
        }
    }
}

/// A server that finds itself the service of an install under the former names hands that install
/// to the move, started by the service manager outside this service, and waits to be stopped by
/// it: the move's first step is stopping the service this process is.
enum InstallMoveHandOver {
    /// How long this process waits to be stopped before it serves under the former names after
    /// all.
    static let wait: Duration = .seconds(120)

    /// The service this process was started as, nil for one started by hand.
    static func ownService() -> String? {
        #if os(macOS)
            return ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"]
        #else
            return UpdateService.systemdUnit()
        #endif
    }

    /// Whether this process should hand its install over: something of the former names is left,
    /// this process is the former service, and this version has tries left.
    static func isOwed(
        _ move: InstallMove, service: String?, journal: InstallMoveJournal?, version: String
    ) -> Bool {
        move.isOwed && service == move.serviceName(move.from)
            && InstallMoveJournal.allowsAnother(journal, version: version)
    }

    /// Looks once, at startup. A server under its own name clears away a former service that a
    /// finished move left behind; one under the former name starts the move and waits.
    static func atStartup(home: String, version: String = BridgeVersion.fallback) async {
        let move = InstallMove.machine(home: home)
        let service = ownService()
        if service == move.serviceName(move.to) {
            if InstallMoveJournal.read(move)?.isInFlight() != true {
                move.sweepFormerService()
                move.keepFormerProgramPath()
            }
            return
        }
        guard service == move.serviceName(move.from), await isQuiet(move) else { return }
        let journal = InstallMoveJournal.read(move)
        guard isOwed(move, service: service, journal: journal, version: version) else { return }
        guard let executable = Bundle.main.executablePath, start(move, executable: executable) else {
            let attempts = journal?.version == version ? (journal?.attempts ?? 0) + 1 : 1
            InstallMoveJournal(
                version: version, attempts: attempts,
                reason: "the move could not be started outside the service", pid: nil, startedAt: nil
            ).write(move)
            log("could not start the move to \(move.to.program); serving under the former name")
            return
        }
        log("moving this install to \(move.to.program); this service is stopped and started again under its new name")
        try? await Task.sleep(for: wait)
        log("the move did not stop this service; serving under the former name")
    }

    /// Whether no move is at work, asked until none is. A former service that starts while one
    /// is, was started by that move putting things back, and the last thing such a move does is
    /// write down why: this lets it. A move that never ends is left alone.
    static func isQuiet(
        _ move: InstallMove, patience: Int = 90, pause: Duration = .seconds(1)
    ) async -> Bool {
        for _ in 0..<patience {
            guard InstallMoveJournal.read(move)?.isInFlight() == true else { return true }
            try? await Task.sleep(for: pause)
        }
        return false
    }

    /// Has the service manager run the move as a job of its own, so that stopping this service
    /// does not stop the move with it. The job is named after this process, so one that an
    /// earlier try has not quite left yet is not in its way.
    static func start(_ move: InstallMove, executable: String, process: Int32 = getpid()) -> Bool {
        switch move.manager {
        case .systemd:
            return move.run(
                "systemd-run",
                [
                    "--user", "--collect", "--quiet", "--unit", "\(move.to.program)-rename-\(process)",
                    executable, InstallMoveCommand.word,
                ]
            ).succeeded
        case .launchd(let user):
            let plist = jobFile(move)
            let text = """
                <?xml version="1.0" encoding="UTF-8"?>
                <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
                <plist version="1.0">
                <dict>
                  <key>Label</key><string>\(jobLabel(move))</string>
                  <key>ProgramArguments</key><array><string>\(executable)</string><string>\(InstallMoveCommand.word)</string></array>
                  <key>RunAtLoad</key><true/>
                  <key>StandardOutPath</key><string>\(move.formerFolder)/move.log</string>
                  <key>StandardErrorPath</key><string>\(move.formerFolder)/move.log</string>
                </dict>
                </plist>

                """
            guard (try? text.write(toFile: plist, atomically: true, encoding: .utf8)) != nil else { return false }
            _ = move.run("launchctl", ["bootout", "gui/\(user)/\(jobLabel(move))"])
            for _ in 0..<10 {
                if move.run("launchctl", ["bootstrap", "gui/\(user)", plist]).succeeded { return true }
                Thread.sleep(forTimeInterval: 1)
            }
            return false
        }
    }

    /// The last thing a move does: on a Mac it takes its own job out of launchd, which ends it.
    static func leave(_ move: InstallMove) {
        guard case .launchd(let user) = move.manager else { return }
        try? FileManager.default.removeItem(atPath: jobFile(move))
        _ = move.run("launchctl", ["bootout", "gui/\(user)/\(jobLabel(move))"])
    }

    private static func jobLabel(_ move: InstallMove) -> String { "\(move.to.label).rename" }

    private static func jobFile(_ move: InstallMove) -> String { "\(move.formerFolder)/move.plist" }

    private static func log(_ message: String) {
        FileHandle.standardError.write(Data("[install-move] \(message)\n".utf8))
    }
}
