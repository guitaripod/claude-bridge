import Crypto
import Foundation

/// The names one install lives under.
struct InstallNames: Sendable, Equatable {
    var program: String
    var label: String
    var unit: String
    var folder: String
    var repository: String

    static let own = InstallNames(
        program: ServerIdentity.program, label: ServerIdentity.label, unit: ServerIdentity.unit,
        folder: ServerIdentity.folder, repository: ServerIdentity.repository)

    static let former = InstallNames(
        program: ServerIdentity.Former.program, label: ServerIdentity.Former.label,
        unit: ServerIdentity.Former.unit, folder: ServerIdentity.Former.folder,
        repository: ServerIdentity.Former.repository)
}

/// What a service manager's command ended with and what it printed.
struct ServiceAnswer: Sendable, Equatable {
    var status: Int32
    var output: String

    var succeeded: Bool { status == 0 }
}

/// Moves an install made under the server's former name to its own: the state folder, the
/// program in it, what the runner and the settings say about either, and the service.
///
/// It runs outside the service it moves, because the first thing it does is stop that service.
/// Every step can be taken back, and a move that does not end with the server answering under
/// its new service takes all of them back in reverse and starts the former service again, so a
/// machine is left either moved or exactly as it was. The former folder stays behind as a link to
/// the new one: a chat that names an attached file by its old path, a key the settings point at,
/// and whatever a person wrote themselves keep working.
///
/// A step that is already done is skipped, so a move a power cut ended half way is finished by
/// the next one. The new service is in place before the former one is taken away, so no moment
/// leaves the machine with nothing to start the server.
struct InstallMove: Sendable {
    enum Manager: Sendable, Equatable {
        case systemd
        /// With the id of the user whose agents these are.
        case launchd(user: String)
    }

    enum Outcome: Sendable, Equatable {
        case moved
        /// Nothing was changed, or everything was put back; with the reason.
        case failed(String)
    }

    struct Failure: Error {
        var reason: String
    }

    var home: String
    var manager: Manager
    var from = InstallNames.former
    var to = InstallNames.own
    /// Runs a service manager's command.
    var run: @Sendable (_ executable: String, _ arguments: [String]) -> ServiceAnswer
    /// Whether the server came up under its new service, asked once after that service started.
    var comesUp: @Sendable (InstallMove) async -> Bool

    static func machine(home: String) -> InstallMove {
        #if os(macOS)
            let manager = Manager.launchd(user: String(getuid()))
        #else
            let manager = Manager.systemd
        #endif
        return InstallMove(
            home: home, manager: manager, run: { Shell.answer($0, $1, timeout: 40) },
            comesUp: { await InstallHealth.machine.comesUp($0) })
    }

    var formerFolder: String { "\(home)/\(from.folder)" }
    var ownFolder: String { "\(home)/\(to.folder)" }

    /// Whether anything of the former names is left for this move to do. An install whose service
    /// is somebody's own arrangement, one that does not start the installer's runner, is never
    /// this move's to touch.
    var isOwed: Bool { serviceIsOwed }

    func move() async -> Outcome {
        guard isOwed else { return .moved }
        var undo: [@Sendable () -> Void] = []
        do {
            try stopFormerService(&undo)
            try moveFolder(&undo)
            try placeProgram(&undo)
            try rewriteFiles(&undo)
            try installService(&undo)
            guard await comesUp(self) else {
                throw Failure(reason: "the server did not come up under \(serviceName(to))")
            }
            retireFormerService()
            linkFormerProgram()
            return .moved
        } catch {
            for step in undo.reversed() { step() }
            return .failed((error as? Failure)?.reason ?? "\(error)")
        }
    }

    /// Takes away a former service that a finished move left behind: one that was still enabled
    /// when the machine went down between the new service starting and the former one going.
    func sweepFormerService() {
        guard folderIsMoved, exists(serviceFile(to)), exists(serviceFile(from)), startsOurRunner(from) else {
            return
        }
        retireFormerService()
    }

    func serviceName(_ names: InstallNames) -> String {
        switch manager {
        case .systemd: return names.unit
        case .launchd: return names.label
        }
    }

    func serviceFile(_ names: InstallNames) -> String {
        switch manager {
        case .systemd: return "\(home)/.config/systemd/user/\(names.unit)"
        case .launchd: return "\(home)/Library/LaunchAgents/\(names.label).plist"
        }
    }

    private var folderIsOwed: Bool {
        isRealDirectory(formerFolder) && !exists(ownFolder) && exists("\(formerFolder)/run.sh")
    }

    /// The folder is where it belongs and the former one is no folder of its own any more.
    private var folderIsMoved: Bool {
        exists("\(ownFolder)/run.sh") && !isRealDirectory(formerFolder)
    }

    private var serviceIsOwed: Bool {
        exists(serviceFile(from)) && startsOurRunner(from) && (folderIsOwed || folderIsMoved)
    }

    /// Whether that service starts the runner of this install, under either name of its folder.
    private func startsOurRunner(_ names: InstallNames) -> Bool {
        guard let text = read(serviceFile(names)) else { return false }
        return text.contains("\(formerFolder)/run.sh") || text.contains("\(ownFolder)/run.sh")
    }

    private func stopFormerService(_ undo: inout [@Sendable () -> Void]) throws {
        guard exists(serviceFile(from)) else { return }
        let file = serviceFile(from)
        switch manager {
        case .systemd:
            _ = run("systemctl", ["--user", "stop", from.unit])
            undo.append { _ = run("systemctl", ["--user", "start", from.unit]) }
        case .launchd(let user):
            _ = run("launchctl", ["bootout", "gui/\(user)/\(from.label)"])
            waitUntilGone(from.label, user: user)
            undo.append { load(file, user: user) }
        }
    }

    private func moveFolder(_ undo: inout [@Sendable () -> Void]) throws {
        guard folderIsOwed else { return }
        let files = FileManager.default
        do {
            try files.moveItem(atPath: formerFolder, toPath: ownFolder)
        } catch {
            throw Failure(reason: "\(formerFolder) could not be moved to \(ownFolder): \(error.localizedDescription)")
        }
        undo.append { try? FileManager.default.moveItem(atPath: ownFolder, toPath: formerFolder) }
        do {
            try files.createSymbolicLink(atPath: formerFolder, withDestinationPath: ownFolder)
        } catch {
            throw Failure(reason: "no link could be left at \(formerFolder): \(error.localizedDescription)")
        }
        undo.append { try? FileManager.default.removeItem(atPath: formerFolder) }
    }

    /// Puts the program under its own name beside the one under the former name, which stays
    /// until the server has come up, and on a Mac signs it under the new service's name. A program
    /// built from a checkout carries its own name already and is only signed.
    private func placeProgram(_ undo: inout [@Sendable () -> Void]) throws {
        let former = "\(ownFolder)/bin/\(from.program)"
        let own = "\(ownFolder)/bin/\(to.program)"
        if exists(former), !exists(own) {
            try copy(former, to: own)
            undo.append { try? FileManager.default.removeItem(atPath: own) }
        }
        let built = "\(ownFolder)/src/.build/release/\(to.program)"
        if manager != .systemd, exists(built) { try? copy(built, to: built) }
    }

    /// The program's former name stays, as a link to the program, once the server runs without
    /// the file: `~/.claude-bridge/bin/claude-bridge pair` is the line every installer before
    /// the rename printed, and it goes on working through the folder's link and this one. A
    /// runner that still starts the former program, written by somebody in a way this move could
    /// not follow, keeps the file itself, and the installer keeps putting the program there.
    private func linkFormerProgram() {
        let former = "\(ownFolder)/bin/\(from.program)"
        guard exists("\(ownFolder)/bin/\(to.program)"), !isLink(former),
            let runner = read("\(ownFolder)/run.sh"), !runner.contains("bin/\(from.program)")
        else { return }
        try? FileManager.default.removeItem(atPath: former)
        try? FileManager.default.createSymbolicLink(atPath: former, withDestinationPath: to.program)
    }

    /// Gives an install that 1.52.0 moved the link that version did not leave.
    func keepFormerProgramPath() {
        guard folderIsMoved, isLink(formerFolder) else { return }
        linkFormerProgram()
    }

    /// Writes a copy of a program in one step, signed on a Mac before it appears. The copy is a
    /// new file even where it takes the place of the one it was made from, which is what makes it
    /// safe for the process doing this to be running that very program: a signature written into
    /// a file that is being executed ends the process.
    private func copy(_ program: String, to place: String) throws {
        let files = FileManager.default
        let staged = "\((place as NSString).deletingLastPathComponent)/.\((place as NSString).lastPathComponent).new"
        try? files.removeItem(atPath: staged)
        do {
            try files.copyItem(atPath: program, toPath: staged)
            sign(staged)
            guard rename(staged, place) == 0 else { throw Failure(reason: String(cString: strerror(errno))) }
        } catch {
            try? files.removeItem(atPath: staged)
            throw Failure(
                reason: "the program could not be put at \(place): \((error as? Failure)?.reason ?? error.localizedDescription)")
        }
    }

    /// A macOS privacy grant is kept against the name a program is signed under (see `install.sh`),
    /// so the program is signed under the new service's name before it first runs from its new
    /// place: the Mac asks for its grants again once, for the new place, and not a second time
    /// when the next update signs it under that name.
    private func sign(_ program: String) {
        guard manager != .systemd else { return }
        _ = run(
            "codesign",
            [
                "--force", "--sign", "-", "--identifier", to.label,
                "--requirements", "=designated => identifier \"\(to.label)\"", program,
            ])
    }

    /// Brings what the install's own files say about a name or a place up to date: the runner, its
    /// checksum where the runner was still the installer's own, the settings and the install
    /// record.
    private func rewriteFiles(_ undo: inout [@Sendable () -> Void]) throws {
        let runner = "\(ownFolder)/run.sh"
        let stamp = "\(ownFolder)/run.sh.sha"
        if let text = read(runner) {
            let moved = Self.runner(
                folderRenamed(in: text), from: formerFolder, to: ownFolder, former: from.program, own: to.program
            ) { exists($0) }
            let wasOurs = read(stamp)?.trimmingCharacters(in: .whitespacesAndNewlines) == Self.checksum(text)
            try replace(runner, text, with: moved, &undo)
            if wasOurs, let before = read(stamp) {
                try replace(stamp, before, with: Self.checksum(moved) + "\n", &undo)
            }
        }
        let settings = "\(ownFolder)/config.env"
        if let text = read(settings) {
            let moved = folderRenamed(in: text)
                .replacingOccurrences(of: "# \(from.program) configuration", with: "# \(to.program) configuration")
            try replace(settings, text, with: moved, &undo)
        }
        let record = "\(ownFolder)/install.json"
        if let text = read(record) {
            try replace(record, text, with: text.replacingOccurrences(of: from.repository, with: to.repository), &undo)
        }
    }

    /// A file's text with the folder under its new name, however the home directory is spelled:
    /// in full, as `$HOME` or as `~`.
    private func folderRenamed(in text: String) -> String {
        ["\(home)/", "$HOME/", "${HOME}/", "~/"].reduce(text) { text, prefix in
            text.replacingOccurrences(of: prefix + from.folder, with: prefix + to.folder)
        }
    }

    /// The runner with its folder renamed and its last line starting the program under its own
    /// name, wherever that program is there to be started.
    static func runner(
        _ text: String, from formerFolder: String, to ownFolder: String, former: String, own: String,
        exists: (String) -> Bool
    ) -> String {
        var moved = text.replacingOccurrences(of: formerFolder, with: ownFolder)
        let name = NSRegularExpression.escapedPattern(for: former)
        let pattern = "([^\"'\\s]*(?:/bin/|/\\.build/release/))\(name)(?=[\"'\\s]|$)"
        guard let programs = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else {
            return moved
        }
        let whole = NSRange(moved.startIndex..., in: moved)
        for match in programs.matches(in: moved, range: whole).reversed() {
            guard let found = Range(match.range, in: moved), let folder = Range(match.range(at: 1), in: moved),
                exists(moved[folder] + own)
            else { continue }
            moved.replaceSubrange(found, with: moved[folder] + own)
        }
        return moved
    }

    static func checksum(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Writes the service under its new name beside the former one, starts it, and leaves the
    /// former one in place: it is taken away only once the server answers.
    private func installService(_ undo: inout [@Sendable () -> Void]) throws {
        guard let former = read(serviceFile(from)) else {
            throw Failure(reason: "\(serviceFile(from)) could not be read")
        }
        let file = serviceFile(to)
        if !exists(file) {
            do {
                try service(former).write(toFile: file, atomically: true, encoding: .utf8)
            } catch {
                throw Failure(reason: "\(file) could not be written: \(error.localizedDescription)")
            }
            undo.append {
                try? FileManager.default.removeItem(atPath: file)
                if manager == .systemd { _ = run("systemctl", ["--user", "daemon-reload"]) }
            }
        }
        try carryDropIns(&undo)
        switch manager {
        case .systemd:
            _ = run("systemctl", ["--user", "daemon-reload"])
            undo.append { _ = run("systemctl", ["--user", "disable", "--now", to.unit]) }
            let enabled = run("systemctl", ["--user", "enable", to.unit])
            guard enabled.succeeded else { throw Failure(reason: "\(to.unit) could not be enabled: \(enabled.output)") }
            let started = run("systemctl", ["--user", "start", to.unit])
            guard started.succeeded else { throw Failure(reason: "\(to.unit) could not be started: \(started.output)") }
        case .launchd(let user):
            undo.append {
                _ = run("launchctl", ["bootout", "gui/\(user)/\(to.label)"])
                waitUntilGone(to.label, user: user)
            }
            guard load(file, user: user) else { throw Failure(reason: "\(to.label) could not be loaded") }
        }
    }

    /// Where systemd reads what a person added to a unit without touching its file.
    private func dropIns(_ names: InstallNames) -> String {
        serviceFile(names) + ".d"
    }

    /// Gives the new unit each of the former one's drop-ins it does not already have, as they
    /// are, so a limit or a restart rule somebody set from outside the unit still holds under
    /// the new name.
    private func carryDropIns(_ undo: inout [@Sendable () -> Void]) throws {
        guard manager == .systemd, let names = try? FileManager.default.contentsOfDirectory(atPath: dropIns(from))
        else { return }
        let folder = dropIns(to)
        do {
            if !exists(folder) {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                undo.append { try? FileManager.default.removeItem(atPath: folder) }
            }
            for name in names where !exists("\(folder)/\(name)") {
                try FileManager.default.copyItem(atPath: "\(dropIns(from))/\(name)", toPath: "\(folder)/\(name)")
                undo.append { try? FileManager.default.removeItem(atPath: "\(folder)/\(name)") }
            }
        } catch {
            throw Failure(reason: "\(folder) could not be written: \(error.localizedDescription)")
        }
    }

    /// The former service's file as the new service's: the folder, the service's own name and
    /// what it calls itself, and nothing else in it.
    func service(_ former: String) -> String {
        former
            .replacingOccurrences(of: formerFolder, with: ownFolder)
            .replacingOccurrences(of: from.label, with: to.label)
            .replacingOccurrences(of: from.unit, with: to.unit)
            .replacingOccurrences(of: "Description=\(from.program)", with: "Description=\(to.program)")
    }

    private func retireFormerService() {
        let file = serviceFile(from)
        guard exists(file) else { return }
        switch manager {
        case .systemd:
            _ = run("systemctl", ["--user", "disable", "--now", from.unit])
            try? FileManager.default.removeItem(atPath: file)
            if exists(dropIns(to)) { try? FileManager.default.removeItem(atPath: dropIns(from)) }
            _ = run("systemctl", ["--user", "daemon-reload"])
        case .launchd(let user):
            _ = run("launchctl", ["bootout", "gui/\(user)/\(from.label)"])
            try? FileManager.default.removeItem(atPath: file)
        }
    }

    /// launchd answers a bootout before the job is gone and refuses a bootstrap while it settles,
    /// so loading asks again for a while.
    @discardableResult
    private func load(_ plist: String, user: String) -> Bool {
        for _ in 0..<15 {
            if run("launchctl", ["bootstrap", "gui/\(user)", plist]).succeeded { return true }
            Thread.sleep(forTimeInterval: 1)
        }
        return false
    }

    private func waitUntilGone(_ label: String, user: String) {
        for _ in 0..<30 where run("launchctl", ["print", "gui/\(user)/\(label)"]).succeeded {
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    private func replace(
        _ path: String, _ before: String, with after: String, _ undo: inout [@Sendable () -> Void]
    ) throws {
        guard before != after else { return }
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        do {
            try after.write(toFile: path, atomically: true, encoding: .utf8)
        } catch {
            throw Failure(reason: "\(path) could not be rewritten: \(error.localizedDescription)")
        }
        let permissions = attributes?[.posixPermissions] as? NSNumber
        if let permissions {
            try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)
        }
        undo.append {
            try? before.write(toFile: path, atomically: true, encoding: .utf8)
            if let permissions {
                try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)
            }
        }
    }

    private func read(_ path: String) -> String? {
        try? String(contentsOfFile: path, encoding: .utf8)
    }

    private func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    private func isLink(_ path: String) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
    }

    private func isRealDirectory(_ path: String) -> Bool {
        let type = (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
        return type == .typeDirectory
    }
}
