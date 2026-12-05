import Foundation
import Testing

@testable import tailscode_server

/// A service manager that keeps which services run and start by themselves, answers the way
/// systemd and launchd do, and keeps every command in the order it came.
final class MoveServices: @unchecked Sendable {
    private let lock = NSLock()
    private let home: String
    private var up: Set<String>
    private var enabled: Set<String>
    private var asked: [String] = []
    private var refused: Set<String> = []

    init(home: String, up: Set<String> = [], enabled: Set<String> = []) {
        self.home = home
        self.up = up
        self.enabled = enabled
    }

    var commands: [String] { lock.withLock { asked } }
    var running: Set<String> { lock.withLock { up } }
    var startingByThemselves: Set<String> { lock.withLock { enabled } }

    /// Makes every later command that starts with these words fail.
    func refuse(_ command: String) { lock.withLock { _ = refused.insert(command) } }

    func answer(_ executable: String, _ arguments: [String]) -> ServiceAnswer {
        lock.withLock {
            let line = ([executable] + arguments).joined(separator: " ")
            asked.append(line)
            if refused.contains(where: line.hasPrefix) { return ServiceAnswer(status: 1, output: "refused") }
            return executable == "systemctl" ? systemd(arguments) : launchd(arguments)
        }
    }

    private func systemd(_ arguments: [String]) -> ServiceAnswer {
        let unit = arguments.last ?? ""
        let known = FileManager.default.fileExists(atPath: "\(home)/.config/systemd/user/\(unit)")
        switch arguments.dropFirst().first {
        case "stop":
            up.remove(unit)
        case "start":
            guard known else { return ServiceAnswer(status: 5, output: "Unit \(unit) not found.") }
            up.insert(unit)
        case "enable":
            guard known else { return ServiceAnswer(status: 1, output: "Unit \(unit) does not exist.") }
            enabled.insert(unit)
        case "disable":
            enabled.remove(unit)
            if arguments.contains("--now") { up.remove(unit) }
        case "show":
            let asked = arguments.first { $0.hasSuffix(".service") } ?? ""
            return ServiceAnswer(status: 0, output: up.contains(asked) ? "4242\n" : "0\n")
        default: break
        }
        return ServiceAnswer(status: 0, output: "")
    }

    private func launchd(_ arguments: [String]) -> ServiceAnswer {
        let last = arguments.last ?? ""
        let label = last.split(separator: "/").last.map(String.init) ?? ""
        switch arguments.first {
        case "bootout":
            up.remove(label)
        case "bootstrap":
            guard let text = try? String(contentsOfFile: last, encoding: .utf8),
                let named = text.range(of: "<key>Label</key><string>")
            else { return ServiceAnswer(status: 5, output: "Bootstrap failed: 5: Input/output error") }
            up.insert(String(text[named.upperBound...].prefix { $0 != "<" }))
        case "print":
            return up.contains(label)
                ? ServiceAnswer(status: 0, output: "\(label) = {\n\tstate = running\n\tpid = 4242\n}\n")
                : ServiceAnswer(status: 113, output: "Could not find service")
        default: break
        }
        return ServiceAnswer(status: 0, output: "")
    }
}

/// A home directory holding an install the way the installer left it before the rename.
struct FormerHome {
    let root: URL
    var path: String { root.path }
    var former: String { "\(path)/.claude-bridge" }
    var own: String { "\(path)/.tailscode-server" }
    var unit: String { "\(path)/.config/systemd/user/claude-bridge.service" }
    var ownUnit: String { "\(path)/.config/systemd/user/tailscode-server.service" }
    var plist: String { "\(path)/Library/LaunchAgents/com.guitaripod.claude-bridge.plist" }
    var ownPlist: String { "\(path)/Library/LaunchAgents/com.guitaripod.tailscode-server.plist" }

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
            .appendingPathComponent("install-move-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func write(_ text: String, to file: String) throws {
        try FileManager.default.createDirectory(
            atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: file, atomically: true, encoding: .utf8)
    }

    func read(_ file: String) -> String? { try? String(contentsOfFile: file, encoding: .utf8) }

    func exists(_ file: String) -> Bool { FileManager.default.fileExists(atPath: file) }

    func isLink(_ file: String) -> Bool { linkTarget(file) != nil }

    func linkTarget(_ file: String) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: file)
    }

    var runner: String {
        """
        #!/usr/bin/env bash
        set -euo pipefail
        export PATH="$HOME/.local/bin:/usr/bin:/bin"
        [ -f "\(former)/config.env" ] && . "\(former)/config.env"
        export BRIDGE_SRC="\(former)/src"
        export BRIDGE_STATE_DIR="\(former)"
        exec "\(former)/bin/claude-bridge"

        """
    }

    /// A release install as the installer wrote it: the program, the runner with its checksum,
    /// the settings, the install record and some state.
    func install(runner text: String? = nil) throws {
        try write("#!/bin/sh\nsleep 600\n", to: "\(former)/bin/claude-bridge")
        try write(runner, to: "\(former)/run.sh")
        try write(InstallMove.checksum(runner) + "\n", to: "\(former)/run.sh.sha")
        if let text { try write(text, to: "\(former)/run.sh") }
        try write(
            "# claude-bridge configuration. Edit, then restart the service.\nexport BRIDGE_PASSWORD=\"secret\"\nexport BRIDGE_PORT=4321\nexport BRIDGE_APNS_KEY=\(former)/AuthKey_X.p8\n# export BRIDGE_APNS_KEY=$HOME/.claude-bridge/AuthKey_XXXXXXXXXX.p8\n",
            to: "\(former)/config.env")
        try write(
            #"{"mode":"release","repo":"https://github.com/guitaripod/claude-bridge","base":"https://github.com/guitaripod/claude-bridge/releases/latest/download","installedAt":"2026-12-04T21:24:41Z"}"#
                + "\n", to: "\(former)/install.json")
        try write("{}", to: "\(former)/sessions.json")
    }

    func systemdUnit() throws {
        try write(
            """
            [Unit]
            Description=claude-bridge (headless Claude Code over HTTP/SSE)
            After=network-online.target

            [Service]
            Type=simple
            ExecStart=\(former)/run.sh
            Restart=always
            RestartSec=3

            [Install]
            WantedBy=default.target

            """, to: unit)
    }

    func launchAgent() throws {
        try write(
            """
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0">
            <dict>
              <key>EnvironmentVariables</key>
              <dict>
                <key>BRIDGE_APNS_KEY</key><string>\(former)/AuthKey_X.p8</string>
                <key>BRIDGE_PORT</key><string>4777</string>
                <key>PATH</key><string>/Users/me/claude-bridge-tools:/usr/bin:/bin</string>
              </dict>
              <key>Label</key><string>com.guitaripod.claude-bridge</string>
              <key>ProgramArguments</key><array><string>\(former)/run.sh</string></array>
              <key>RunAtLoad</key><true/>
              <key>KeepAlive</key><true/>
              <key>StandardOutPath</key><string>\(former)/bridge.log</string>
            </dict>
            </plist>

            """, to: plist)
    }

    func move(
        _ manager: InstallMove.Manager, _ services: MoveServices, comesUp: Bool = true
    ) -> InstallMove {
        InstallMove(
            home: path, manager: manager, run: { services.answer($0, $1) }, comesUp: { _ in comesUp })
    }
}

@Suite("Moving an install to the server's own name")
struct InstallMoveTests {
    @Test("a release install under systemd ends under the new folder, program and unit, with a link left behind")
    func movesUnderSystemd() async throws {
        let home = try FormerHome()
        defer { home.remove() }
        try home.install()
        try home.systemdUnit()
        let services = MoveServices(
            home: home.path, up: ["claude-bridge.service"], enabled: ["claude-bridge.service"])
        let move = home.move(.systemd, services)
        #expect(move.isOwed)
        #expect(await move.move() == .moved)

        #expect(home.isLink(home.former))
        #expect(home.read("\(home.former)/sessions.json") == "{}")
        #expect(home.exists("\(home.own)/bin/tailscode-server"))
        #expect(home.linkTarget("\(home.own)/bin/claude-bridge") == "tailscode-server")
        #expect(home.read("\(home.former)/bin/claude-bridge") == home.read("\(home.own)/bin/tailscode-server"))
        let runner = try #require(home.read("\(home.own)/run.sh"))
        #expect(runner.contains("exec \"\(home.own)/bin/tailscode-server\""))
        #expect(runner.contains("export BRIDGE_STATE_DIR=\"\(home.own)\""))
        #expect(!runner.contains(".claude-bridge"))
        #expect(home.read("\(home.own)/run.sh.sha") == InstallMove.checksum(runner) + "\n")
        #expect(home.read("\(home.own)/config.env")?.contains("BRIDGE_APNS_KEY=\(home.own)/AuthKey_X.p8") == true)
        #expect(home.read("\(home.own)/config.env")?.contains("BRIDGE_PASSWORD=\"secret\"") == true)
        #expect(home.read("\(home.own)/config.env")?.contains("# export BRIDGE_APNS_KEY=$HOME/.tailscode-server/AuthKey_XXXXXXXXXX.p8") == true)
        #expect(home.read("\(home.own)/config.env")?.contains("claude-bridge") == false)
        #expect(home.read("\(home.own)/config.env")?.hasPrefix("# tailscode-server configuration. Edit, then restart the service.\n") == true)
        #expect(home.read("\(home.own)/install.json")?.contains("guitaripod/tailscode-server/releases/latest/download") == true)
        #expect(home.read("\(home.own)/install.json")?.contains("claude-bridge") == false)

        let unit = try #require(home.read(home.ownUnit))
        #expect(unit.contains("ExecStart=\(home.own)/run.sh"))
        #expect(unit.contains("Description=tailscode-server (headless Claude Code over HTTP/SSE)"))
        #expect(unit.contains("Restart=always"))
        #expect(!home.exists(home.unit))
        #expect(services.running == ["tailscode-server.service"])
        #expect(services.startingByThemselves == ["tailscode-server.service"])
        #expect(
            services.commands == [
                "systemctl --user stop claude-bridge.service",
                "systemctl --user daemon-reload",
                "systemctl --user enable tailscode-server.service",
                "systemctl --user start tailscode-server.service",
                "systemctl --user disable --now claude-bridge.service",
                "systemctl --user daemon-reload",
            ])
        #expect(!move.isOwed)
        #expect(await move.move() == .moved)
        #expect(services.commands.count == 6)
    }

    @Test("a launch agent somebody edited keeps everything but its label and its folder")
    func movesUnderLaunchd() async throws {
        let home = try FormerHome()
        defer { home.remove() }
        try home.install()
        try home.launchAgent()
        let services = MoveServices(home: home.path, up: ["com.guitaripod.claude-bridge"])
        #expect(await home.move(.launchd(user: "501"), services).move() == .moved)

        let agent = try #require(home.read(home.ownPlist))
        #expect(agent.contains("<key>Label</key><string>com.guitaripod.tailscode-server</string>"))
        #expect(agent.contains("<string>\(home.own)/run.sh</string>"))
        #expect(agent.contains("<string>\(home.own)/AuthKey_X.p8</string>"))
        #expect(agent.contains("<string>\(home.own)/bridge.log</string>"))
        #expect(agent.contains("<string>/Users/me/claude-bridge-tools:/usr/bin:/bin</string>"))
        #expect(agent.contains("<key>BRIDGE_PORT</key><string>4777</string>"))
        #expect(!home.exists(home.plist))
        #expect(services.running == ["com.guitaripod.tailscode-server"])
        #expect(services.commands.first == "launchctl bootout gui/501/com.guitaripod.claude-bridge")
        #expect(services.commands.contains("launchctl bootstrap gui/501 \(home.ownPlist)"))
        #expect(
            services.commands.contains(
                "codesign --force --sign - --identifier com.guitaripod.tailscode-server --requirements =designated => identifier \"com.guitaripod.tailscode-server\" \(home.own)/bin/.tailscode-server.new"))
        #expect(home.exists("\(home.own)/bin/tailscode-server"))
        #expect(home.linkTarget("\(home.own)/bin/claude-bridge") == "tailscode-server")
        #expect(!home.exists("\(home.own)/bin/.tailscode-server.new"))
    }

    @Test("a runner somebody edited keeps their lines and stays theirs")
    func keepsAnEditedRunner() async throws {
        let home = try FormerHome()
        defer { home.remove() }
        let edited = home.runner.replacingOccurrences(
            of: "set -euo pipefail", with: "set -euo pipefail\nexport MY_OWN=\"/opt/claude-bridge-extras\"")
        try home.install(runner: edited)
        try home.systemdUnit()
        let services = MoveServices(home: home.path, up: ["claude-bridge.service"], enabled: ["claude-bridge.service"])
        #expect(await home.move(.systemd, services).move() == .moved)
        let runner = try #require(home.read("\(home.own)/run.sh"))
        #expect(runner.contains("export MY_OWN=\"/opt/claude-bridge-extras\""))
        #expect(runner.contains("exec \"\(home.own)/bin/tailscode-server\""))
        #expect(home.read("\(home.own)/run.sh.sha") == InstallMove.checksum(home.runner) + "\n")
    }

    @Test("a runner that reaches the program in a way the move cannot follow keeps the program it starts")
    func keepsAProgramARunnerStillStarts() async throws {
        let home = try FormerHome()
        defer { home.remove() }
        try home.install(runner: "#!/usr/bin/env bash\nDIR=\"$HOME/.claude-bridge\"\nexec \"$DIR/bin/claude-bridge\"\n")
        try home.systemdUnit()
        let services = MoveServices(home: home.path, up: ["claude-bridge.service"], enabled: ["claude-bridge.service"])
        #expect(await home.move(.systemd, services).move() == .moved)
        #expect(home.read("\(home.own)/run.sh")?.contains("exec \"$DIR/bin/claude-bridge\"") == true)
        #expect(home.exists("\(home.own)/bin/claude-bridge"))
        #expect(home.exists("\(home.own)/bin/tailscode-server"))
    }

    @Test("a build from source starts the program its checkout built under the new name")
    func movesASourceInstall() async throws {
        let home = try FormerHome()
        defer { home.remove() }
        let runner = home.runner.replacingOccurrences(
            of: "exec \"\(home.former)/bin/claude-bridge\"",
            with: "exec \"\(home.former)/src/.build/release/claude-bridge\"")
        try home.install(runner: runner)
        try home.write("x", to: "\(home.former)/src/.build/release/claude-bridge")
        try home.write("x", to: "\(home.former)/src/.build/release/tailscode-server")
        try home.systemdUnit()
        let services = MoveServices(home: home.path, up: ["claude-bridge.service"], enabled: ["claude-bridge.service"])
        #expect(await home.move(.systemd, services).move() == .moved)
        #expect(home.read("\(home.own)/run.sh")?.contains("exec \"\(home.own)/src/.build/release/tailscode-server\"") == true)
        #expect(!services.commands.contains { $0.hasPrefix("codesign") })

        let mac = try FormerHome()
        defer { mac.remove() }
        try mac.install(runner: runner.replacingOccurrences(of: home.path, with: mac.path))
        try mac.write("x", to: "\(mac.former)/src/.build/release/claude-bridge")
        try mac.write("built", to: "\(mac.former)/src/.build/release/tailscode-server")
        try mac.launchAgent()
        let agents = MoveServices(home: mac.path, up: ["com.guitaripod.claude-bridge"])
        #expect(await mac.move(.launchd(user: "501"), agents).move() == .moved)
        #expect(agents.commands.contains { $0.hasPrefix("codesign") && $0.hasSuffix("\(mac.own)/src/.build/release/.tailscode-server.new") })
        #expect(mac.read("\(mac.own)/src/.build/release/tailscode-server") == "built")
    }

    @Test("a runner is pointed at the new program only where that program is")
    func runnerText() {
        let there: Set<String> = ["/new/bin/tailscode-server", "/elsewhere/checkout/.build/release/tailscode-server"]
        func moved(_ text: String) -> String {
            InstallMove.runner(
                text, from: "/old", to: "/new", former: "claude-bridge", own: "tailscode-server"
            ) { there.contains($0) }
        }
        #expect(moved("exec \"/old/bin/claude-bridge\"\n") == "exec \"/new/bin/tailscode-server\"\n")
        #expect(moved("exec /old/bin/claude-bridge") == "exec /new/bin/tailscode-server")
        #expect(
            moved("exec \"/elsewhere/checkout/.build/release/claude-bridge\"\n")
                == "exec \"/elsewhere/checkout/.build/release/tailscode-server\"\n")
        #expect(moved("exec \"/missing/bin/claude-bridge\"\n") == "exec \"/missing/bin/claude-bridge\"\n")
        #expect(moved("exec \"/old/bin/claude-bridge-wrapper\"\n") == "exec \"/new/bin/claude-bridge-wrapper\"\n")
        #expect(moved("cd /old/work\n") == "cd /new/work\n")
    }

    @Test("a server that does not come up is put back exactly as it was")
    func takesEverythingBack() async throws {
        let home = try FormerHome()
        defer { home.remove() }
        try home.install()
        try home.systemdUnit()
        let unit = try #require(home.read(home.unit))
        let services = MoveServices(home: home.path, up: ["claude-bridge.service"], enabled: ["claude-bridge.service"])
        let move = home.move(.systemd, services, comesUp: false)
        #expect(await move.move() == .failed("the server did not come up under tailscode-server.service"))

        #expect(!home.isLink(home.former))
        #expect(!home.exists(home.own))
        #expect(home.exists("\(home.former)/bin/claude-bridge"))
        #expect(!home.exists("\(home.former)/bin/tailscode-server"))
        #expect(home.read("\(home.former)/run.sh") == home.runner)
        #expect(home.read("\(home.former)/run.sh.sha") == InstallMove.checksum(home.runner) + "\n")
        #expect(home.read("\(home.former)/config.env")?.contains("\(home.former)/AuthKey_X.p8") == true)
        #expect(home.read("\(home.former)/install.json")?.contains("guitaripod/claude-bridge") == true)
        #expect(home.read(home.unit) == unit)
        #expect(!home.exists(home.ownUnit))
        #expect(services.running == ["claude-bridge.service"])
        #expect(services.startingByThemselves == ["claude-bridge.service"])
        #expect(move.isOwed)
    }

    @Test("what somebody added to the unit from outside follows it to the new name beside what is already there, and stays where it was when the move is taken back")
    func carriesDropIns() async throws {
        let limit = "[Service]\nMemoryMax=8G\n"
        for comesUp in [true, false] {
            let home = try FormerHome()
            defer { home.remove() }
            try home.install()
            try home.systemdUnit()
            try home.write(limit, to: "\(home.unit).d/limits.conf")
            try home.write(limit, to: "\(home.unit).d/shared.conf")
            try home.write("[Service]\n", to: "\(home.ownUnit).d/shared.conf")
            let services = MoveServices(
                home: home.path, up: ["claude-bridge.service"], enabled: ["claude-bridge.service"])
            let outcome = await home.move(.systemd, services, comesUp: comesUp).move()

            #expect((outcome == .moved) == comesUp)
            #expect(home.read("\(home.ownUnit).d/limits.conf") == (comesUp ? limit : nil))
            #expect(home.read("\(home.unit).d/limits.conf") == (comesUp ? nil : limit))
            #expect(home.exists("\(home.unit).d") == !comesUp)
            #expect(home.read("\(home.ownUnit).d/shared.conf") == "[Service]\n")
        }
    }

    @Test("a service manager that refuses the new service leaves the former one running")
    func takesBackARefusedService() async throws {
        let home = try FormerHome()
        defer { home.remove() }
        try home.install()
        try home.systemdUnit()
        let services = MoveServices(home: home.path, up: ["claude-bridge.service"], enabled: ["claude-bridge.service"])
        services.refuse("systemctl --user enable tailscode-server.service")
        let outcome = await home.move(.systemd, services).move()
        #expect(outcome == .failed("tailscode-server.service could not be enabled: refused"))
        #expect(!home.exists(home.own))
        #expect(home.exists(home.unit))
        #expect(!home.exists(home.ownUnit))
        #expect(services.running == ["claude-bridge.service"])
    }

    @Test("under launchd a move taken back loads the former agent again")
    func takesBackUnderLaunchd() async throws {
        let home = try FormerHome()
        defer { home.remove() }
        try home.install()
        try home.launchAgent()
        let agent = try #require(home.read(home.plist))
        let services = MoveServices(home: home.path, up: ["com.guitaripod.claude-bridge"])
        #expect(await home.move(.launchd(user: "501"), services, comesUp: false).move() != .moved)
        #expect(home.read(home.plist) == agent)
        #expect(!home.exists(home.ownPlist))
        #expect(!home.exists(home.own))
        #expect(services.running == ["com.guitaripod.claude-bridge"])
    }

    @Test("an install 1.52.0 moved is given the former program's path as a link, and a new install is given nothing")
    func linksTheFormerProgramAfterwards() async throws {
        let home = try FormerHome()
        defer { home.remove() }
        try home.install()
        try home.systemdUnit()
        let services = MoveServices(home: home.path, up: ["claude-bridge.service"], enabled: ["claude-bridge.service"])
        let move = home.move(.systemd, services)
        #expect(await move.move() == .moved)
        try FileManager.default.removeItem(atPath: "\(home.own)/bin/claude-bridge")

        move.keepFormerProgramPath()
        #expect(home.linkTarget("\(home.own)/bin/claude-bridge") == "tailscode-server")
        move.keepFormerProgramPath()
        #expect(home.linkTarget("\(home.own)/bin/claude-bridge") == "tailscode-server")

        try FileManager.default.removeItem(atPath: "\(home.own)/bin/claude-bridge")
        try FileManager.default.removeItem(atPath: home.former)
        move.keepFormerProgramPath()
        #expect(!home.exists("\(home.own)/bin/claude-bridge"))
    }

    @Test("a move a power cut ended after the folder went is finished by the next one")
    func finishesAHalfDoneMove() async throws {
        let home = try FormerHome()
        defer { home.remove() }
        try home.install()
        try home.systemdUnit()
        try FileManager.default.moveItem(atPath: home.former, toPath: home.own)
        try FileManager.default.createSymbolicLink(atPath: home.former, withDestinationPath: home.own)
        let services = MoveServices(home: home.path, up: ["claude-bridge.service"], enabled: ["claude-bridge.service"])
        let move = home.move(.systemd, services)
        #expect(move.isOwed)
        #expect(await move.move() == .moved)
        #expect(home.exists("\(home.own)/bin/tailscode-server"))
        #expect(home.read(home.ownUnit)?.contains("ExecStart=\(home.own)/run.sh") == true)
        #expect(!home.exists(home.unit))
        #expect(services.running == ["tailscode-server.service"])
    }

    @Test("a former service left enabled beside the new one is taken away by the server under its own name")
    func sweepsALeftoverService() async throws {
        let home = try FormerHome()
        defer { home.remove() }
        try home.install()
        try home.systemdUnit()
        let services = MoveServices(home: home.path, up: ["claude-bridge.service"], enabled: ["claude-bridge.service"])
        let move = home.move(.systemd, services)
        move.sweepFormerService()
        #expect(services.commands.isEmpty)
        #expect(await move.move() == .moved)
        try home.systemdUnit()
        _ = services.answer("systemctl", ["--user", "enable", "claude-bridge.service"])
        move.sweepFormerService()
        #expect(!home.exists(home.unit))
        #expect(services.startingByThemselves == ["tailscode-server.service"])
        #expect(home.exists(home.ownUnit))
    }

    @Test("an install that is somebody's own arrangement, or already moved, or new, is left alone")
    func leavesOthersAlone() async throws {
        let fresh = try FormerHome()
        defer { fresh.remove() }
        #expect(!fresh.move(.systemd, MoveServices(home: fresh.path)).isOwed)

        let theirs = try FormerHome()
        defer { theirs.remove() }
        try theirs.install()
        try theirs.write(
            "[Service]\nExecStart=/home/me/Dev/claude-bridge/.build/release/claude-bridge\n", to: theirs.unit)
        let services = MoveServices(home: theirs.path, up: ["claude-bridge.service"])
        let move = theirs.move(.systemd, services)
        #expect(!move.isOwed)
        #expect(await move.move() == .moved)
        #expect(services.commands.isEmpty)
        #expect(!theirs.exists(theirs.own))
        #expect(services.running == ["claude-bridge.service"])

        let both = try FormerHome()
        defer { both.remove() }
        try both.install()
        try both.systemdUnit()
        try both.write("x", to: "\(both.own)/run.sh")
        #expect(!both.move(.systemd, MoveServices(home: both.path)).isOwed)
    }
}

@Suite("Handing an install over to its move")
struct InstallMoveHandOverTests {
    @Test("only the former service of an install that still carries the former names hands over, three times a version")
    func whoHandsOver() throws {
        let home = try FormerHome()
        defer { home.remove() }
        try home.install()
        try home.systemdUnit()
        let move = home.move(.systemd, MoveServices(home: home.path))
        #expect(InstallMoveHandOver.isOwed(move, service: "claude-bridge.service", journal: nil, version: "1.52.0"))
        #expect(!InstallMoveHandOver.isOwed(move, service: nil, journal: nil, version: "1.52.0"))
        #expect(!InstallMoveHandOver.isOwed(move, service: "my-own.service", journal: nil, version: "1.52.0"))
        let twice = InstallMoveJournal(version: "1.52.0", attempts: 2, reason: "x", pid: nil, startedAt: nil)
        let spent = InstallMoveJournal(version: "1.52.0", attempts: 3, reason: "x", pid: nil, startedAt: nil)
        #expect(InstallMoveHandOver.isOwed(move, service: "claude-bridge.service", journal: twice, version: "1.52.0"))
        #expect(!InstallMoveHandOver.isOwed(move, service: "claude-bridge.service", journal: spent, version: "1.52.0"))
        #expect(InstallMoveHandOver.isOwed(move, service: "claude-bridge.service", journal: spent, version: "1.53.0"))
    }

    @Test("the journal is read through the former folder before a move, after it and after one taken back")
    func journalFollowsTheFolder() async throws {
        let home = try FormerHome()
        defer { home.remove() }
        try home.install()
        try home.systemdUnit()
        let services = MoveServices(home: home.path, up: ["claude-bridge.service"], enabled: ["claude-bridge.service"])
        let move = home.move(.systemd, services)
        let journal = InstallMoveJournal(
            version: "1.52.0", attempts: 1, reason: nil, pid: getpid(), startedAt: Date())
        journal.write(move)
        #expect(InstallMoveJournal.read(move)?.attempts == 1)
        #expect(InstallMoveJournal.read(move)?.isInFlight() == true)
        #expect(await move.move() == .moved)
        #expect(home.exists("\(home.own)/move.json"))
        #expect(InstallMoveJournal.read(move)?.pid == getpid())
        InstallMoveJournal.remove(move)
        #expect(InstallMoveJournal.read(move) == nil)
    }

    @Test("a former service started by a move that is putting things back waits for it to write down why")
    func waitsForAMoveToEnd() async throws {
        let home = try FormerHome()
        defer { home.remove() }
        try home.install()
        let move = home.move(.systemd, MoveServices(home: home.path))
        #expect(await InstallMoveHandOver.isQuiet(move, patience: 1, pause: .milliseconds(10)))
        InstallMoveJournal(version: "1", attempts: 1, reason: nil, pid: getpid(), startedAt: Date()).write(move)
        #expect(await InstallMoveHandOver.isQuiet(move, patience: 3, pause: .milliseconds(10)) == false)
        let ending = Task {
            try? await Task.sleep(for: .milliseconds(150))
            InstallMoveJournal(version: "1", attempts: 1, reason: "taken back", pid: nil, startedAt: nil).write(move)
        }
        #expect(await InstallMoveHandOver.isQuiet(move, patience: 200, pause: .milliseconds(10)))
        await ending.value
        #expect(InstallMoveJournal.read(move)?.reason == "taken back")
    }

    @Test("a move is in flight while its process is there and it has not outlasted any move")
    func inFlight() {
        let now = Date()
        func journal(pid: Int32?, started: Date?) -> InstallMoveJournal {
            InstallMoveJournal(version: "1", attempts: 1, reason: nil, pid: pid, startedAt: started)
        }
        #expect(journal(pid: getpid(), started: now).isInFlight(now: now))
        #expect(!journal(pid: getpid(), started: now.addingTimeInterval(-601)).isInFlight(now: now))
        #expect(!journal(pid: nil, started: now).isInFlight(now: now))
        #expect(!journal(pid: 2_000_000_000, started: now).isInFlight(now: now))
    }

    @Test("systemd is asked to run the move as a unit of its own")
    func startsUnderSystemd() throws {
        let home = try FormerHome()
        defer { home.remove() }
        try home.install()
        let services = MoveServices(home: home.path)
        #expect(InstallMoveHandOver.start(home.move(.systemd, services), executable: "/opt/bin/claude-bridge", process: 77))
        #expect(
            services.commands == [
                "systemd-run --user --collect --quiet --unit tailscode-server-rename-77 /opt/bin/claude-bridge rename-install"
            ])
        services.refuse("systemd-run")
        #expect(!InstallMoveHandOver.start(home.move(.systemd, services), executable: "/opt/bin/claude-bridge"))
    }

    @Test("launchd is handed a job that runs the move once")
    func startsUnderLaunchd() throws {
        let home = try FormerHome()
        defer { home.remove() }
        try home.install()
        let services = MoveServices(home: home.path)
        let move = home.move(.launchd(user: "501"), services)
        #expect(InstallMoveHandOver.start(move, executable: "\(home.former)/bin/claude-bridge"))
        let job = try #require(home.read("\(home.former)/move.plist"))
        #expect(job.contains("<key>Label</key><string>com.guitaripod.tailscode-server.rename</string>"))
        #expect(job.contains("<string>\(home.former)/bin/claude-bridge</string><string>rename-install</string>"))
        #expect(!job.contains("KeepAlive"))
        #expect(services.commands.last == "launchctl bootstrap gui/501 \(home.former)/move.plist")
        InstallMoveHandOver.leave(move)
        #expect(!home.exists("\(home.former)/move.plist"))
        #expect(services.commands.last == "launchctl bootout gui/501/com.guitaripod.tailscode-server.rename")
    }

    @Test("the program knows the word and answers to both of its names")
    func commandLine() {
        #expect(InstallMoveCommand.isRequest(["tailscode-server", "rename-install"]))
        #expect(!InstallMoveCommand.isRequest(["tailscode-server"]))
        #expect(BridgeVersion.unknownCommand(["tailscode-server", "rename-install"]) == nil)
        #expect(ServerIdentity.spoken(arguments: ["/home/me/.claude-bridge/bin/claude-bridge", "--version"]) == "claude-bridge")
        #expect(ServerIdentity.spoken(arguments: ["/home/me/.tailscode-server/bin/tailscode-server"]) == "tailscode-server")
        #expect(ServerIdentity.spoken(arguments: ["./anything-else"]) == "tailscode-server")
    }

    @Test("the state folder is the server's own, the former one only where nothing else is there")
    func stateFolder() throws {
        let home = try FormerHome()
        defer { home.remove() }
        #expect(ServerIdentity.homeFolder(home: home.path) == home.own)
        try home.install()
        #expect(ServerIdentity.homeFolder(home: home.path) == home.former)
        #expect(ServerIdentity.stateDirectory(environment: [:], home: home.path) == home.former)
        #expect(ServerIdentity.stateDirectory(environment: ["BRIDGE_STATE_DIR": "/srv/state"], home: home.path) == "/srv/state")
        #expect(ServerIdentity.stateDirectory(environment: ["BRIDGE_STORE": "/srv/store/sessions.json"], home: home.path) == "/srv/store")
        try home.write("x", to: "\(home.own)/run.sh")
        #expect(ServerIdentity.homeFolder(home: home.path) == home.own)
    }
}

@Suite("Whether a moved server came up")
struct InstallHealthTests {
    private func moved(_ manager: InstallMove.Manager = .systemd, up: Bool) throws -> (FormerHome, InstallMove) {
        let home = try FormerHome()
        try home.write("export BRIDGE_PORT=4321\n", to: "\(home.own)/config.env")
        let services = MoveServices(home: home.path, up: up ? ["tailscode-server.service", "com.guitaripod.tailscode-server"] : [])
        return (home, home.move(manager, services))
    }

    @Test("a server that answers has come up")
    func answers() async throws {
        let (home, move) = try moved(up: false)
        defer { home.remove() }
        let health = InstallHealth(patience: 2, steady: 60, pause: .milliseconds(10)) { $0 == "http://127.0.0.1:4321" }
        #expect(await health.comesUp(move))
    }

    @Test("a service that keeps one process alive has come up, though nothing answers where this asks")
    func steady() async throws {
        for manager in [InstallMove.Manager.systemd, .launchd(user: "501")] {
            let (home, move) = try moved(manager, up: true)
            defer { home.remove() }
            let health = InstallHealth(patience: 5, steady: 0.2, pause: .milliseconds(20)) { _ in false }
            #expect(await health.comesUp(move))
        }
    }

    @Test("a service with no process and no answer has not")
    func neither() async throws {
        let (home, move) = try moved(up: false)
        defer { home.remove() }
        let health = InstallHealth(patience: 0.3, steady: 0.1, pause: .milliseconds(20)) { _ in false }
        #expect(await health.comesUp(move) == false)
    }

    @Test("the server is asked where its settings and its service say it listens")
    func address() throws {
        let home = try FormerHome()
        defer { home.remove() }
        let move = home.move(.launchd(user: "501"), MoveServices(home: home.path))
        #expect(InstallHealth.address(of: move) == "http://127.0.0.1:4098")
        try home.write(
            "<dict><key>BRIDGE_PORT</key>\n<string>4777</string><key>BRIDGE_BIND</key><string>100.64.0.9</string></dict>",
            to: home.ownPlist)
        #expect(InstallHealth.address(of: move) == "http://100.64.0.9:4777")
        try home.write("export BRIDGE_PORT=4321\nexport BRIDGE_BIND=0.0.0.0\n", to: "\(home.own)/config.env")
        #expect(InstallHealth.address(of: move) == "http://127.0.0.1:4321")
        #expect(InstallHealth.said("BRIDGE_PORT", in: "Environment=BRIDGE_PORT=4100\n") == "4100")
        #expect(InstallHealth.said("BRIDGE_PORT", in: "Environment=\"BRIDGE_PORT=4100\"\n") == "4100")
        #expect(InstallHealth.said("BRIDGE_PORT", in: "[Service]\n") == nil)
    }
}
