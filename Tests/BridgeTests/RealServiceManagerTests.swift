import Foundation
import Testing

@testable import tailscode_server

/// The desk against the machine's own service manager, with a scratch service that sleeps:
/// what ``FormerServerTests`` scripts is what systemd and launchd really answer. It changes the
/// user's services, so it runs only where it is asked for (`BRIDGE_REAL_SERVICES=1`).
@Suite(
    "Former servers, against the real service manager",
    .enabled(if: ProcessInfo.processInfo.environment["BRIDGE_REAL_SERVICES"] == "1"), .serialized)
struct RealServiceManagerTests {

    private static let scratch = FormerServer(
        agent: "scratch", units: ["tailscode-scratch-former.service"],
        labels: ["com.guitaripod.tailscode.scratch-former"], sign: "tailscode",
        passwordFile: ".config/none.env", passwordKey: "NONE",
        door: FormerServer.Door(user: "none", portKey: "NONE_PORT", port: 9, bindKey: nil, speaks: .ompBridge))

    private static let realHome = FileManager.default.homeDirectoryForCurrentUser.path

    /// The scratch service as the machine's own manager runs it.
    private struct Scratch: Sendable {
        var desk: FormerServerDesk
        /// Whether the manager says the service runs now.
        var isUp: @Sendable () -> Bool
        /// Whether the manager would leave it off: at the next login, and on the Mac when it is
        /// loaded again.
        var staysOff: @Sendable () -> Bool
    }

    @Test("a running service is seen, stopped, kept from starting, and seen to be off")
    func stopsAndDisables() async throws {
        try await withScratchService { scratch in
            #expect(scratch.isUp())
            #expect(scratch.desk.state(of: Self.scratch) == .running)
            #expect(scratch.desk.retire(Self.scratch).state == .off)
            #expect(!scratch.isUp())
            #expect(scratch.staysOff())
        }
    }

    @Test("a service whose server is in the middle of a turn stays up until the server is quiet")
    func waitsOutATurn() async throws {
        try await withScratchService { scratch in
            let server = ScriptedFormerServer()
            server.answer("/update", #"{"busy": {"quiet": false, "turns": 1}}"#)
            let file = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("real-retirement-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            let retirement = FormerServerRetirement(
                desk: scratch.desk, pulse: server.pulse(scratch.desk), file: file, pause: .milliseconds(200),
                servers: [Self.scratch], hosts: { _ in true })
            #expect(await retirement.retire(Self.scratch)?.state == .busy)
            try await Task.sleep(for: .seconds(1))
            #expect(scratch.isUp())
            #expect(scratch.desk.state(of: Self.scratch) == .running)
            server.answer("/update", #"{"busy": {"quiet": true, "turns": 0}}"#)
            #expect(await eventually(timeout: 30) { !scratch.isUp() })
            #expect(await eventually(timeout: 30) { await retirement.isWaiting == false })
            #expect(scratch.desk.state(of: Self.scratch) == .off)
            #expect(scratch.staysOff())
        }
    }

    /// Starts the scratch service under the machine's manager, hands it over, and takes every
    /// trace of it away afterwards.
    private func withScratchService(_ body: (Scratch) async throws -> Void) async throws {
        #if os(macOS)
            let user = String(getuid())
            let label = Self.scratch.labels[0]
            let home = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("real-services-\(UUID().uuidString)", isDirectory: true)
            let plist = home.appendingPathComponent("Library/LaunchAgents/\(label).plist")
            try FileManager.default.createDirectory(
                at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
            try """
                <?xml version="1.0" encoding="UTF-8"?>
                <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
                <!-- # managed by tailscode -->
                <plist version="1.0"><dict>
                <key>Label</key><string>\(label)</string>
                <key>ProgramArguments</key><array><string>/bin/sleep</string><string>600</string></array>
                <key>KeepAlive</key><true/><key>RunAtLoad</key><true/>
                </dict></plist>
                """.write(to: plist, atomically: true, encoding: .utf8)
            defer {
                Shell.run("launchctl", ["bootout", "gui/\(user)/\(label)"])
                Shell.run("launchctl", ["enable", "gui/\(user)/\(label)"])
                try? FileManager.default.removeItem(at: home)
            }
            Shell.run("launchctl", ["enable", "gui/\(user)/\(label)"])
            Shell.run("launchctl", ["bootstrap", "gui/\(user)", plist.path])
            let desk = FormerServerDesk(manager: .launchd(user: user), home: home.path) {
                Shell.run($0, $1, timeout: 20)
            }
            let path = plist.path
            try await body(
                Scratch(
                    desk: desk,
                    isUp: { !Shell.run("launchctl", ["print", "gui/\(user)/\(label)"]).isEmpty },
                    staysOff: {
                        Shell.run("launchctl", ["bootstrap", "gui/\(user)", path])
                        return Shell.run("launchctl", ["print", "gui/\(user)/\(label)"]).isEmpty
                            && Shell.run("launchctl", ["print-disabled", "gui/\(user)"])
                                .contains("\"\(label)\" => disabled")
                    }))
        #else
            let unit = Self.scratch.units[0]
            let file = URL(fileURLWithPath: "\(Self.realHome)/.config/systemd/user/\(unit)")
            try """
                # managed by tailscode
                [Unit]
                Description=A scratch service of the bridge's tests

                [Service]
                ExecStart=/usr/bin/sleep 600

                [Install]
                WantedBy=default.target
                """.write(to: file, atomically: true, encoding: .utf8)
            defer {
                Shell.run("systemctl", ["--user", "disable", "--now", unit])
                try? FileManager.default.removeItem(at: file)
                Shell.run("systemctl", ["--user", "daemon-reload"])
            }
            Shell.run("systemctl", ["--user", "daemon-reload"])
            Shell.run("systemctl", ["--user", "enable", "--now", unit])
            let desk = FormerServerDesk(manager: .systemd, home: Self.realHome) { Shell.run($0, $1, timeout: 20) }
            try await body(
                Scratch(
                    desk: desk,
                    isUp: { Shell.run("systemctl", ["--user", "is-active", unit]).hasPrefix("active") },
                    staysOff: { Shell.run("systemctl", ["--user", "is-enabled", unit]).hasPrefix("disabled") }))
        #endif
    }
}
