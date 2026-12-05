import Foundation

/// Which build of itself the bridge is running.
///
/// A bridge built from source is a git checkout plus `swift build`, so the honest answer there
/// comes from git rather than a constant baked in at compile time: a tag when the checkout sits on
/// one, otherwise the tag it descends from and the commit. The constant is the fallback for an
/// install that shipped without its `.git` directory, and the answer to `--version` for the
/// prebuilt binary a release carries, which has no checkout to ask.
///
/// It is the single source of the version a release is packaged under: it must equal the newest
/// numbered heading of CHANGELOG.md (an `Unreleased` section above it does not count), and
/// `VersionTests` fails the build of any release that forgot to move it.
enum BridgeVersion {
    static let fallback = "1.52.2"

    /// Whether the command line only asks which build this is. Answered before anything else
    /// starts, so a script can ask an installed binary what it is without a port being bound or a
    /// store being opened.
    static func isVersionRequest(_ arguments: [String]) -> Bool {
        arguments.dropFirst().first.map { $0 == "--version" || $0 == "version" } ?? false
    }

    static func versionLine() -> String { "\(ServerIdentity.spoken()) \(fallback)" }

    /// The first word on the command line that this bridge does not know, if any.
    ///
    /// The bridge started with no arguments is the service, so an argument it silently ignored
    /// would turn a mistyped command, or a command only a newer bridge understands, into a second
    /// server on the same state. The installer asks the bridge things such as `pair`, and a bridge
    /// too old for the question must refuse it rather than answer by starting.
    static func unknownCommand(_ arguments: [String]) -> String? {
        guard let first = arguments.dropFirst().first, !isVersionRequest(arguments),
            first != "pair", first != InstallMoveCommand.word
        else {
            return nil
        }
        return first
    }

    static func describe(source: String?) -> String {
        guard let source,
            let described = Shell.run("git", ["describe", "--tags", "--always", "--dirty"], cwd: source)
                .trimmedOrNil()
        else { return fallback }
        return described
    }

    static func commit(source: String?) -> String? {
        guard let source else { return nil }
        return Shell.run("git", ["rev-parse", "--short", "HEAD"], cwd: source).trimmedOrNil()
    }

    /// The checkout this binary was built from: what an update has to pull into.
    ///
    /// Set `BRIDGE_SRC` when the binary has been copied away from its checkout. Otherwise it is
    /// derived from the running executable, which lives at `<checkout>/.build/release/tailscode-server`
    /// for every install the script produces.
    static func sourceDirectory() -> String? {
        if let configured = ProcessInfo.processInfo.environment["BRIDGE_SRC"], !configured.isEmpty {
            return isCheckout(configured) ? configured : nil
        }
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            return nil
        }
        var directory = executable.deletingLastPathComponent()
        for _ in 0..<6 {
            if isCheckout(directory.path) { return directory.path }
            let parent = directory.deletingLastPathComponent()
            guard parent.path != directory.path else { break }
            directory = parent
        }
        return nil
    }

    private static func isCheckout(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: "\(path)/Package.swift")
            && FileManager.default.fileExists(atPath: "\(path)/.git")
    }

    /// What this *process* is, as opposed to what the directory it came from currently says.
    ///
    /// The installer writes the stamp immediately after the build that produced this binary, and
    /// it is read exactly once, at startup — which is what makes it true by construction. A client
    /// comparing this against ``describe(source:)`` learns the one thing the old contract could
    /// never tell it: that a build has landed and nothing has restarted onto it yet, which under a
    /// `manual` service manager is a permanent state rather than a passing one.
    struct Stamp: Decodable {
        let version: String
        let commit: String?
        let builtAt: Date?
        let source: String?
    }

    static let running: Stamp? = {
        guard let stamp = onDisk() else { return nil }
        return describesThisBinary(stamp) ? stamp : nil
    }()

    /// The stamp as the installer last wrote it — which, between a build and a restart, describes
    /// the binary waiting on disk rather than the one running.
    static func onDisk() -> Stamp? {
        onDisk(in: URL(fileURLWithPath: ServerIdentity.stateDirectory()))
    }

    static func onDisk(in directory: URL) -> Stamp? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("build.json"))
        else { return nil }
        return try? JSONCoding.decoder.decode(Stamp.self, from: data)
    }

    /// Whether the stamp is about the binary that is actually running.
    ///
    /// The installer writes it immediately after the build it describes, so a binary newer than
    /// its own stamp was produced by some other hand — a plain `swift build` in the checkout — and
    /// the stamp is now describing a build nobody is running. That is not a cosmetic wrong number:
    /// the stamp is read once, at startup, and a commit in it that will never match HEAD makes
    /// `restartRequired` permanently true, so every restart taken to clear it re-reads the same
    /// lie and lands in the same state. A machine that keeps itself current then restarts on a
    /// loop, forever, over work no restart can do.
    ///
    /// Disowning it costs only the one thing the stamp was for — noticing a build that has landed
    /// and not started — and leaves the checkout's own `describe` answering for the version, which
    /// is what the contract said before the stamp existed.
    private static func describesThisBinary(_ stamp: Stamp) -> Bool {
        let executable = Bundle.main.executableURL?.resolvingSymlinksInPath()
        let modified = executable.flatMap {
            try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date
        }
        return stampDescribes(builtAt: stamp.builtAt, executableModified: modified ?? nil)
    }

    /// The comparison itself, where it can be read and tested.
    ///
    /// The slack is not fuzziness about which build this is: the installer stamps seconds after
    /// the link, and it writes whole seconds, so a binary modified at 11:49:15.8 against a stamp
    /// reading 11:49:15 would fail a strict comparison on every correct install there has ever
    /// been. What it is separating is builds seconds apart from builds days apart, and a stamp
    /// left behind by a hand-built binary is never within a minute of it.
    ///
    /// A stamp with nothing to compare against is believed: a bridge too old to date itself, or a
    /// filesystem that will not answer, is not evidence of a lie.
    static let stampSlack: TimeInterval = 60

    static func stampDescribes(builtAt: Date?, executableModified: Date?) -> Bool {
        guard let builtAt, let executableModified else { return true }
        return executableModified <= builtAt.addingTimeInterval(stampSlack)
    }
}

/// Runs a command and collects its output, bounded by a timeout: every caller here talks to the
/// network (`git fetch`) or to a service manager, and a bridge must not wedge on either.
enum Shell {
    private final class Output: @unchecked Sendable {
        var data = Data()
    }

    @discardableResult
    static func run(
        _ executable: String, _ arguments: [String], cwd: String? = nil, timeout: TimeInterval = 30
    ) -> String {
        String(
            data: data(executable, arguments, cwd: cwd, timeout: timeout), encoding: .utf8) ?? ""
    }

    /// What the command complained about. A `git fetch` that cannot reach its remote writes the
    /// reason to stderr and nowhere else, and a client told only "no update available" would read
    /// a dead network as good news.
    static func runCapturingErrors(
        _ executable: String, _ arguments: [String], cwd: String? = nil, timeout: TimeInterval = 30
    ) -> String {
        guard let url = which(executable) else { return "\(executable) is not on the PATH" }
        let process = Process()
        process.executableURL = url
        process.arguments = arguments
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        process.standardOutput = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        let launched = try? Spawning.serialized {
            let pipe = Pipe()
            process.standardError = pipe
            try process.runAllowingBusyExecutable()
            return pipe
        }
        guard let pipe = launched else { return "could not run \(executable)" }
        let output = Output()
        let handle = pipe.fileHandleForReading
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            output.data = handle.readDataToEndOfFile()
            finished.signal()
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            end(process, finished: finished)
            return "timed out after \(Int(timeout))s"
        }
        process.waitUntilExit()
        guard process.terminationStatus != 0 else { return "" }
        return String(data: output.data, encoding: .utf8) ?? ""
    }

    /// The bytes as the command wrote them. A path is bytes, and git's `-z` formats separate
    /// records with a NUL — both survive a `Data` and neither survives a lossy decode.
    static func data(
        _ executable: String, _ arguments: [String], cwd: String? = nil, timeout: TimeInterval = 30
    ) -> Data {
        guard let url = which(executable) else { return Data() }
        let process = Process()
        process.executableURL = url
        process.arguments = arguments
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        process.standardError = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        let launched = try? Spawning.serialized {
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.runAllowingBusyExecutable()
            return pipe
        }
        guard let pipe = launched else { return Data() }
        let output = Output()
        let handle = pipe.fileHandleForReading
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            output.data = handle.readDataToEndOfFile()
            finished.signal()
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            end(process, finished: finished)
        } else {
            process.waitUntilExit()
        }
        return output.data
    }

    /// Ends a child that outran its deadline and reaps it: SIGTERM first, SIGKILL for one still
    /// there five seconds later, so the wait that lets Foundation release it is bounded even for a
    /// child that ignores the polite signal.
    private static func end(_ process: Process, finished: DispatchSemaphore) {
        process.terminate()
        if finished.wait(timeout: .now() + 5) == .timedOut, process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        process.waitUntilExit()
    }

    /// How a command ended and what it printed on either stream. A command that is not there
    /// answers 127 and one that outran its time 124, as a shell would say it.
    static func answer(_ executable: String, _ arguments: [String], timeout: TimeInterval = 30) -> ServiceAnswer {
        guard let url = which(executable) else {
            return ServiceAnswer(status: 127, output: "\(executable) is not on the PATH")
        }
        let process = Process()
        process.executableURL = url
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let launched = try? Spawning.serialized {
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.runAllowingBusyExecutable()
            return pipe
        }
        guard let pipe = launched else {
            return ServiceAnswer(status: 127, output: "could not run \(executable)")
        }
        let output = Output()
        let handle = pipe.fileHandleForReading
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            output.data = handle.readDataToEndOfFile()
            finished.signal()
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            end(process, finished: finished)
            return ServiceAnswer(status: 124, output: "timed out after \(Int(timeout))s")
        }
        process.waitUntilExit()
        return ServiceAnswer(
            status: process.terminationStatus, output: String(data: output.data, encoding: .utf8) ?? "")
    }

    /// Starts a command and walks away: no pipe to read, no exit to wait for. Backgrounding
    /// through a shell instead leaves this process holding the child's output, which turns a
    /// hand-off into a wait for the whole job.
    static func spawn(_ executable: String, _ arguments: [String], environment: [String: String]) {
        guard let url = which(executable) else { return }
        let process = Process()
        process.executableURL = url
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        var merged = ProcessInfo.processInfo.environment
        for (key, value) in environment { merged[key] = value }
        process.environment = merged
        process.terminationHandler = { $0.releaseFinished() }
        try? process.runAllowingBusyExecutable()
    }

    static func which(_ executable: String) -> URL? {
        if executable.hasPrefix("/") {
            return FileManager.default.isExecutableFile(atPath: executable)
                ? URL(fileURLWithPath: executable) : nil
        }
        let path =
            ProcessInfo.processInfo.environment["PATH"]
            ?? "/usr/local/bin:/usr/bin:/bin"
        for directory in path.split(separator: ":") {
            let candidate = "\(directory)/\(executable)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        return nil
    }
}

extension String {
    func trimmedOrNil() -> String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

/// Where a Swift toolchain lives when it is not on the PATH.
///
/// The bridge answers "can this machine rebuild me" and the installer then has to actually do it,
/// so the two have to look in the same places. Rather than keep two lists in step, the bridge
/// resolves it once and hands the answer to the script as `BRIDGE_SWIFT` — a promise the build
/// cannot fail on a technicality the status never saw. A bridge started outside its own runner has
/// a bare PATH, which is how a machine with a perfectly good toolchain came to report it had none.
enum BridgeToolchain {
    static let candidates = [
        "\(NSHomeDirectory())/.local/share/swiftly/bin",
        "/usr/local/swift/usr/bin",
        "/opt/swift/usr/bin",
    ]

    static func resolve() -> String? {
        if let onPath = Shell.which("swift") { return onPath.path }
        for directory in candidates {
            let candidate = "\(directory)/swift"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    /// What that toolchain says it is, in one line. Two toolchains on one machine is how a module
    /// format error becomes unreadable, so the answer names which one would do the building.
    static func describe(_ path: String) -> String? {
        guard
            let first = Shell.run(path, ["--version"], timeout: 20)
                .split(separator: "\n").first.map(String.init)?.trimmedOrNil()
        else { return path }
        return "\(first) · \(path)"
    }
}

/// What the bridge actually did about looking for a newer build.
///
/// `updateAvailable: false` used to cover four situations a client could not tell apart —
/// genuinely current, asked not to check, nothing to check with, and a fetch that failed silently.
/// Saying which one it was is the difference between "up to date" and "I could not find out", and
/// only this end knows.
struct RemoteCheck: Codable, Sendable {
    var checked: Bool
    var ok: Bool
    var at: Date?
    var error: String?
    var ref: String?
}

/// What stands between this machine and a one-press update, in a shape a client can render.
///
/// The sentence alone was never enough: "the checkout has uncommitted changes" is not actionable
/// without knowing which, and a raw `git status` is thousands of lines going into a field three
/// clients persist. So the obstacle is a stable kind, one sentence, and a capped list of the things
/// themselves — the sentence is what a person acknowledges, the list is what they act on.
struct UpdateObstacle: Codable, Sendable {
    var kind: String
    var summary: String
    var items: [String]
    /// How many more there are than the list carries.
    var more: Int

    static let itemLimit = 8

    init(kind: String, summary: String, items: [String] = []) {
        self.kind = kind
        self.summary = summary
        self.items = Array(items.prefix(Self.itemLimit))
        more = max(0, items.count - Self.itemLimit)
    }
}

/// What this machine does about updates when nobody is asking.
///
/// Off until somebody turns it on, and reported rather than assumed: a client draws its switch from
/// what the machine last answered, never from what that client last sent.
struct UpdateAutomation: Codable, Sendable {
    var enabled: Bool
    var lastTakenAt: Date?
    var lastTarget: String?
    var nextLookAt: Date?
    /// Why nothing is being taken right now, when something could otherwise have been.
    var holdingOff: String?
}

/// What a client needs to decide whether to offer an update, and to follow one it started.
struct UpdateStatus: Codable, Sendable {
    /// What the checkout says. A fact about a directory, which moves under a `git checkout` and
    /// runs ahead of this process between a build and a restart.
    var version: String
    /// What this process is, stamped when it was built. The honest answer to "what are you
    /// running".
    var running: String?
    /// A build has landed that this process is not running. Permanent under `manual`.
    var restartRequired = false
    var builtAt: Date?
    var remote: RemoteCheck?
    /// Commits the checkout has that its upstream does not: an update is a fast-forward, so any of
    /// these means no press can take it.
    var ahead: Int?
    var commit: String?
    var latestVersion: String?
    var latestCommit: String?
    var updateAvailable = false
    var behind: Int?
    var changes: [String] = []
    /// False when this install cannot update itself — no checkout, a dirty one, no toolchain. The
    /// `reason` says which, in words a person can act on.
    var canUpdate = false
    var reason: String?
    var manager: String
    var source: String?
    var phase: String
    var startedAt: Date?
    var finishedAt: Date?
    var log: String?
    /// What stands in the way, in a shape that can be listed rather than only read.
    var obstacle: UpdateObstacle?
    /// Whether anything a restart would destroy is happening right now.
    var busy: MachineQuiet?
    /// A build has landed and this process is waiting for the machine to go quiet before it takes
    /// it. The wait is a state, not a silence.
    var waitingSince: Date?
    /// Whether one press can put this process onto a build already sitting on disk. False without a
    /// supervisor: a bridge that exits with nothing to start it again is a bridge nobody can reach.
    var canRestart = false
    var automation: UpdateAutomation?
    /// Which Swift would do the building, named so a module-format failure is readable.
    var toolchain: String?
    /// The job in flight, or the last one to end, with how it ended.
    var job: UpdateJob?
    /// What the newer build carries, in words a person reads. Only on an answer that consulted
    /// the project.
    var release: UpdateRelease?
}

struct UpdateState: Codable, Sendable {
    var phase: String
    var startedAt: Date?
    var finishedAt: Date?
    /// The installer's own process, so a second one is refused on liveness rather than on a wall
    /// clock — a cold build on a small machine outlives any timeout worth setting.
    var pid: Int32?
    /// The phase a failure happened in, written by the installer beside `failed`.
    var failedIn: String?
    /// The version a prebuilt install found once its download began, which can be a release newer
    /// than the one a client last saw offered.
    var target: String?
}

/// What this machine has decided about updating itself, and what it has learned from trying.
///
/// Persisted beside the state file. The failure memory is the whole difference between an
/// unattended updater and a machine that rebuilds a commit that cannot build, at full load, on the
/// desk somebody is working at, forever.
struct UpdatePolicy: Codable, Sendable {
    var enabled = false
    var lastTakenAt: Date?
    var lastTarget: String?
    /// The commit that refused to land, and how many times it has been tried.
    var failedTarget: String?
    var failures = 0
    /// When the next unattended attempt is allowed. Cleared by a target that is not the failed one.
    var retryAfter: Date?
    /// The build an unattended restart was already taken for.
    var restartedFor: Date?

    static let firstBackoff: TimeInterval = 3600
    static let maximumBackoff: TimeInterval = 24 * 3600

    /// One spelling of a commit. `git rev-parse` answers forty characters and the status reports
    /// seven, and a memory keyed to one of those while every question arrives in the other is a
    /// memory that never recognises anything.
    static func key(_ commit: String) -> String {
        commit.contains(".") ? commit : String(commit.prefix(7))
    }

    mutating func noteFailure(target: String, now: Date = Date()) {
        let target = Self.key(target)
        failures = failedTarget == target ? failures + 1 : 1
        failedTarget = target
        let delay = min(
            Self.maximumBackoff, Self.firstBackoff * pow(2, Double(min(failures - 1, 8))))
        retryAfter = now.addingTimeInterval(delay)
    }

    mutating func noteSuccess(target: String?, now: Date = Date()) {
        lastTakenAt = now
        lastTarget = target.map(Self.key)
        failedTarget = nil
        failures = 0
        retryAfter = nil
    }

    /// The build an unattended restart was last taken for, so the same one is never restarted onto
    /// twice. A restart loads a binary; if the machine still says a build is owed afterwards, the
    /// claim is wrong and repeating it is a restart loop rather than an update.
    mutating func noteRestart(of built: Date?) {
        restartedFor = built
    }

    func allowsRestart(of built: Date?) -> Bool {
        guard let built, let restartedFor else { return true }
        return abs(built.timeIntervalSince(restartedFor)) > 1
    }

    /// Whether an unattended attempt at this commit is allowed yet. A commit that is not the one
    /// that failed is always allowed: the fix for a broken build is usually the next commit.
    func allows(target: String, now: Date = Date()) -> Bool {
        guard failedTarget == Self.key(target), let retryAfter else { return true }
        return now >= retryAfter
    }
}

/// What the updater asks of the world that a test must be able to answer for itself: who
/// supervises this process, which stamp describes it, how it ends, and whose home the installer
/// it starts is told it lives in.
struct UpdateHooks: Sendable {
    var manager: @Sendable () -> String
    var stamp: @Sendable () -> BridgeVersion.Stamp?
    var terminate: @Sendable () -> Void
    var home: String

    static let live = UpdateHooks(
        manager: { UpdateService.serviceManager() }, stamp: { BridgeVersion.running },
        terminate: { exit(0) }, home: FileManager.default.homeDirectoryForCurrentUser.path)
}

/// The bridge updating itself: fetch, rebuild, restart.
///
/// A phone cannot ssh into the machine it is talking to, so a bridge that can only be updated from
/// a terminal is a bridge that never gets updated. The work runs in a detached process and reports
/// through a state file that survives the restart, so a client can follow a job whose server went
/// away mid-answer.
///
/// The restart is this process exiting, and that is the dangerous half: on Linux the supervisor
/// tears down the whole control group, so every `claude` the bridge started dies with it. A check
/// taken when the build *starts* says nothing about the machine minutes later when the build ends,
/// so the quiet test is a barrier at the exit rather than a gate at the door — and while it waits it
/// says so, because a restart that has not happened yet is a state and not a silence.
actor UpdateService {
    private let source: String?
    private let stateDirectory: URL
    private let stateURL: URL
    private let logURL: URL
    private let policyURL: URL
    private let jobURL: URL
    private var policy: UpdatePolicy
    /// The job in flight, or the last one to end. Written through on every change, because the
    /// process that finishes it is not the one that started it.
    private var job: UpdateJob?
    private var releaseCache: (key: String, release: UpdateRelease)?
    private var lastFetch: Date?
    private var cachedRemote: RemoteState?
    private let hooks: UpdateHooks
    private let releaseInstall: ReleaseInstall?
    private var cachedRelease: ReleaseSnapshot?
    private var lookNow = false
    private var waitingSince: Date?
    private var barrier: Task<Void, Never>?
    private var ticker: Task<Void, Never>?

    /// What the machine is doing, asked of the parts that know. Absent until wired, which reads as
    /// not quiet — the safe answer for a question nobody can answer yet.
    private var quiet: (@Sendable () async -> MachineQuiet)?
    /// Everything that has to reach disk before this process ends. `exit(0)` runs no deferred work,
    /// and a restart taken right after a conversation is exactly when the store's debounce is armed.
    private var settle: (@Sendable () async -> Void)?

    private struct RemoteState {
        let commit: String
        let describe: String?
        let changes: [String]
        let release: UpdateRelease
        let behind: Int
        let ahead: Int
        let aheadSubjects: [String]
        let ref: String?
        let at: Date
        /// Why the refs these counts came from may be stale. The counts are still worth reporting —
        /// a machine that was three commits behind an hour ago still is — but a client told the
        /// check succeeded would print "up to date" off week-old refs, which is the one sentence
        /// this whole contract exists to prevent. Nothing unattended may act on them.
        let fetchFailed: String?
    }

    /// Why the last attempt to consult the remote did not produce one, kept so the answer can say
    /// so rather than looking like "nothing newer".
    private var lastRemoteError: String?

    init(
        stateDirectory: URL, source: String? = BridgeVersion.sourceDirectory(),
        hooks: UpdateHooks = .live
    ) {
        self.source = source
        self.hooks = hooks
        releaseInstall = source == nil ? ReleaseInstall.read(stateDirectory: stateDirectory) : nil
        self.stateDirectory = stateDirectory
        stateURL = stateDirectory.appendingPathComponent("update.state.json")
        logURL = stateDirectory.appendingPathComponent("update.log")
        policyURL = stateDirectory.appendingPathComponent("update.policy.json")
        jobURL = stateDirectory.appendingPathComponent("update.job.json")
        try? FileManager.default.createDirectory(
            at: stateDirectory, withIntermediateDirectories: true)
        policy =
            (try? Data(contentsOf: policyURL)).flatMap {
                try? JSONCoding.decoder.decode(UpdatePolicy.self, from: $0)
            } ?? UpdatePolicy()
        job = (try? Data(contentsOf: jobURL)).flatMap {
            try? JSONCoding.decoder.decode(UpdateJob.self, from: $0)
        }
    }

    /// Wires the two things this actor cannot know about itself: whether the machine is busy, and
    /// what has to be written before it may stop.
    func attach(
        quiet: @escaping @Sendable () async -> MachineQuiet,
        settle: @escaping @Sendable () async -> Void
    ) {
        self.quiet = quiet
        self.settle = settle
    }

    /// The whole answer, with the machine's own account of its update policy written last — what
    /// it is holding off for is decided by the same facts that decide whether it could act, so it
    /// cannot be composed before those are known.
    /// - Parameter fetchingNow: somebody pressed Check now, so the project is asked again rather
    ///   than answered from a fetch made inside the last few minutes — a release pushed a minute
    ///   ago is exactly what that press is looking for.
    func status(refreshing: Bool = true, fetchingNow: Bool = false) async -> UpdateStatus {
        if fetchingNow {
            lastFetch = nil
            lookNow = true
        }
        var status = await read(refreshing: refreshing)
        status.automation = automation(
            manager: status.manager, blocked: status.canUpdate ? nil : status.reason,
            owed: status.restartRequired && !status.canRestart)
        if status.phase == "failed", job?.isFinished == false { failJob(nil) }
        status.job = job
        return status
    }

    private func read(refreshing: Bool) async -> UpdateStatus {
        let state = readState()
        let phase = settled(state)
        let checkout = BridgeVersion.describe(source: source)
        let manager = hooks.manager()
        let busy = await quiet?() ?? .unknown
        let owed = restartRequired(source: source)
        var status = UpdateStatus(
            version: checkout,
            running: hooks.stamp()?.version,
            restartRequired: owed,
            builtAt: hooks.stamp()?.builtAt,
            remote: RemoteCheck(checked: false, ok: false),
            commit: BridgeVersion.commit(source: source),
            manager: manager,
            source: source,
            phase: phase,
            startedAt: state?.startedAt,
            finishedAt: state?.finishedAt,
            log: phase == "idle" ? nil : logTail(),
            busy: busy,
            waitingSince: waitingSince,
            canRestart: owed && manager != "manual")
        guard let source else {
            if let releaseInstall {
                return await readRelease(
                    status, install: releaseInstall, refreshing: refreshing)
            }
            status.reason =
                "This bridge was not installed from a git checkout, so it cannot update itself."
            status.obstacle = UpdateObstacle(
                kind: "noCheckout", summary: "There is no checkout on that machine to update from.")
            status.remote = RemoteCheck(
                checked: false, ok: false,
                error: "There is no checkout here to compare against the project.")
            return status
        }
        guard Shell.which("git") != nil else {
            status.reason = "git is needed to update, and it is not on this machine's PATH."
            status.obstacle = UpdateObstacle(
                kind: "noGit", summary: "git is not on that machine's PATH.")
            status.remote = RemoteCheck(
                checked: false, ok: false, error: "git is not on this machine's PATH.")
            return status
        }
        // Whether this machine can rebuild and whether it can find out that it is behind are two
        // separate facts, and answering the second with the first is how a machine twenty commits
        // out of date went missing from the surface entirely.
        if let toolchain = BridgeToolchain.resolve() {
            status.toolchain = BridgeToolchain.describe(toolchain)
            if let obstacle = dirt(source) {
                status.reason = obstacle.summary
                status.obstacle = obstacle
            } else {
                status.canUpdate = true
                if manager == "manual" {
                    status.reason =
                        "No service supervises this bridge, so it will rebuild but you will have "
                        + "to start it again yourself."
                }
            }
        } else {
            status.reason =
                "A Swift toolchain is needed to rebuild, and none was found on that machine."
            status.obstacle = UpdateObstacle(
                kind: "noToolchain",
                summary: "No Swift toolchain on that machine, so nothing there can rebuild.",
                items: BridgeToolchain.candidates)
        }
        guard refreshing else {
            status.remote = RemoteCheck(
                checked: false, ok: false, error: "This answer did not consult the project.")
            return status
        }
        guard let remote = remoteState() else {
            status.remote = RemoteCheck(
                checked: true, ok: false, at: Date(),
                error: lastRemoteError ?? "The project could not be reached.")
            return status
        }
        status.latestCommit = remote.commit
        status.latestVersion = remote.describe
        status.changes = remote.changes
        status.release = remote.release
        status.behind = remote.behind
        status.ahead = remote.ahead
        status.updateAvailable = remote.behind > 0
        status.remote = RemoteCheck(
            checked: true, ok: remote.fetchFailed == nil, at: remote.at,
            error: remote.fetchFailed, ref: remote.ref)
        if remote.ahead > 0 {
            status.canUpdate = false
            let summary =
                "That checkout has \(remote.ahead) commits of its own, so it cannot be "
                + "fast-forwarded onto the project."
            status.reason = summary
            status.obstacle = UpdateObstacle(
                kind: "ahead", summary: summary, items: remote.aheadSubjects)
        }
        return status
    }

    /// The answer for a machine installed from a prebuilt release: the same facts the checkout path
    /// gives, read from the project's published pointer and changelog instead of from git.
    private func readRelease(
        _ base: UpdateStatus, install: ReleaseInstall, refreshing: Bool
    ) async -> UpdateStatus {
        var status = base
        if let obstacle = releaseObstacle() {
            status.reason = obstacle.summary
            status.obstacle = obstacle
        } else {
            status.canUpdate = true
            if status.manager == "manual" {
                status.reason =
                    "No service supervises this bridge, so it will install the new program but "
                    + "you will have to start it again yourself."
            }
        }
        guard refreshing else {
            status.remote = RemoteCheck(
                checked: false, ok: false, error: "This answer did not consult the project.")
            return status
        }
        let feed = ReleaseFeed(install: install, stateDirectory: stateDirectory)
        let force = lookNow
        lookNow = false
        let snapshot = await Task.detached { feed.look(force: force) }.value
        cachedRelease = snapshot
        return Self.applying(snapshot, to: status, running: runningVersion())
    }

    /// What a release look adds to a status: whether the machine is behind, what the newer
    /// release brings, and what the look itself managed to do.
    static func applying(
        _ snapshot: ReleaseSnapshot, to base: UpdateStatus, running: String?
    ) -> UpdateStatus {
        var status = base
        guard let latest = snapshot.latest else {
            status.remote = RemoteCheck(
                checked: true, ok: false, at: snapshot.checkedAt,
                error: snapshot.failure ?? "The project could not be reached.")
            return status
        }
        let installed = running.flatMap(ReleaseVersion.init)
        let offered = ReleaseVersion(latest)
        let behind = installed.flatMap { mine in offered.map { mine.isOlder(than: $0) } } ?? false
        let release = UpdateRelease.assemble(
            changelog: snapshot.changelog, running: running, tag: latest, commitsPastTag: 0,
            untaggedSubjects: [], newSubjects: [])
        status.latestVersion = latest
        status.release = release
        status.changes = Array(release.notes.flatMap(\.items).prefix(20))
        status.updateAvailable = behind
        status.remote = RemoteCheck(
            checked: true, ok: snapshot.failure == nil && installed != nil, at: snapshot.checkedAt,
            error: snapshot.failure
                ?? (installed == nil
                    ? "This build is stamped \(running ?? "unknown"), which cannot be ranked "
                        + "against release \(latest)."
                    : nil),
            ref: "releases/latest")
        return status
    }

    /// What stands between a prebuilt install and a one-press update.
    private func releaseObstacle() -> UpdateObstacle? {
        switch KeptInstaller(stateDirectory: stateDirectory).verdict() {
        case .missing:
            return UpdateObstacle(
                kind: "noInstaller",
                summary:
                    "The installer that came with this program is not on that machine, so it "
                    + "cannot update itself. Run the install command there once.")
        case .changed:
            return UpdateObstacle(
                kind: "installerChanged",
                summary:
                    "The installer kept on that machine no longer matches its checksum, so it "
                    + "will not be run. Run the install command there once.")
        case .verified:
            break
        }
        if Shell.which("curl") == nil {
            return UpdateObstacle(
                kind: "noCurl", summary: "curl is needed to download an update, and it is not on that machine's PATH.")
        }
        if ReleaseInstall.platform == nil {
            return UpdateObstacle(
                kind: "noPrebuilt", summary: "There is no prebuilt program for that kind of machine.")
        }
        return nil
    }

    /// The name a landed update is remembered by: the commit for a checkout, the version for a
    /// release.
    private func landedTarget(running: Bool) -> String? {
        if releaseInstall != nil {
            return running
                ? hooks.stamp()?.version : BridgeVersion.onDisk(in: stateDirectory)?.version
        }
        return running ? hooks.stamp()?.commit : BridgeVersion.commit(source: source)
    }

    /// What the machine will do about updates on its own, and what it has learned from trying.
    private func automation(manager: String, blocked: String?, owed: Bool) -> UpdateAutomation {
        UpdateAutomation(
            enabled: policy.enabled, lastTakenAt: policy.lastTakenAt,
            lastTarget: policy.lastTarget,
            nextLookAt: policy.enabled ? Date().addingTimeInterval(Self.lookEvery) : nil,
            holdingOff: policy.enabled
                ? holdingOff(manager: manager, blocked: blocked, owed: owed) : nil)
    }

    /// The one sentence an unattended machine owes: not that it is idle, but what it is waiting for.
    ///
    /// Every reason a client would be wrong to stop asking a person belongs here, because the
    /// absence of this sentence is exactly what tells the surface nobody has to act.
    private func holdingOff(manager: String, blocked: String?, owed: Bool) -> String? {
        if manager == "manual" {
            return "Nothing supervises this bridge, so it will not replace itself unattended."
        }
        if owed {
            return "A build is waiting on that machine and nothing there would start it again."
        }
        if let blocked { return blocked }
        guard let failed = policy.failedTarget, let retry = policy.retryAfter, retry > Date() else {
            return nil
        }
        return
            "Held off after \(policy.failures) failed attempts at \(failed). A newer commit, or an "
            + "update taken by hand, clears it."
    }

    /// Whether an update is in flight, decided on the installer being alive rather than on a clock.
    ///
    /// The wall clock was the only guard, and a cold `swift build -c release` on a small machine —
    /// or a laptop that sleeps mid-build — outlives any timeout worth setting. A second installer in
    /// the same checkout is two `git merge`s and two builds against one `.build`, which ends as a
    /// truncated binary the supervisor restarts into.
    /// A pid is only evidence while the job it belongs to is one an installer could still be doing.
    /// Terminal phases clear it outright, and the phase is checked as well as the liveness, because
    /// a number the operating system handed to somebody else months later would otherwise refuse
    /// every future update on this machine, silently and forever.
    private func installerAlive() -> Bool {
        guard let state = readState(), Self.installing.contains(state.phase),
            let pid = state.pid, pid > 0
        else { return false }
        return kill(pid, 0) == 0
    }

    private static let installing: Set<String> = ["running", "building"]

    /// The phase to show. A job whose installer is gone is not running, whatever the file says.
    private func settled(_ state: UpdateState?) -> String {
        guard let state else { return "idle" }
        let unfinished = ["running", "building", "restarting", "waiting"].contains(state.phase)
        guard unfinished else { return terminal(state) }
        if state.phase == "waiting" { return waitingSince == nil ? "failed" : "waiting" }
        // A build that got as far as writing `restarting` succeeded; only the loading of it is
        // owed, and `restartRequired` is what reports that. Left alone it would be an installation
        // that never finishes, which is the one thing no state here may become.
        if state.phase == "restarting" { return aged(state) ? "succeeded" : state.phase }
        if installerAlive() { return state.phase }
        // The window between accepting the job and the script stamping its own pid: nothing here is
        // dead, it simply has not started saying so yet.
        guard state.pid != nil || aged(state, over: 120) else { return state.phase }
        return "failed"
    }

    /// Long enough that no build, however cold, is still honestly in it.
    private func aged(_ state: UpdateState, over: TimeInterval = 6 * 3600) -> Bool {
        guard let started = state.startedAt else { return true }
        return Date().timeIntervalSince(started) > over
    }

    /// A failure older than the binary answering the request is not news about that binary.
    ///
    /// Recovering by hand — re-running the installer, fixing a toolchain, freeing a disk — leaves
    /// the old `failed` behind, and a phase read straight off disk would keep a machine that is
    /// genuinely current wearing a corpse from three weeks ago, forever, because nothing but another
    /// in-app update ever clears it.
    private func terminal(_ state: UpdateState) -> String {
        guard state.phase == "failed", let built = hooks.stamp()?.builtAt,
            let finished = state.finishedAt, finished < built
        else { return state.phase }
        return "idle"
    }

    /// Starts an update unless one is already running, and answers with the status a client should
    /// show while it waits.
    func start(automatic: Bool = false) async -> (accepted: Bool, status: UpdateStatus) {
        var current = await status(refreshing: false)
        guard current.canUpdate else { return (false, current) }
        guard !installerAlive(), current.phase != "restarting", current.phase != "waiting" else {
            return (false, current)
        }
        let script: String?
        if let source {
            script = stagedScript(source: source)
            if script == nil {
                current.reason = "install.sh is missing from the checkout, so there is nothing to run."
            }
        } else {
            script = KeptInstaller(stateDirectory: stateDirectory).stage(
                into: stateDirectory.appendingPathComponent("staging"))
            if script == nil {
                current.reason = "The installer kept on that machine is missing or has been changed, so there is nothing safe to run."
            }
        }
        guard let script else { return (false, current) }
        try? Data().write(to: logURL, options: .atomic)
        begin(.update, automatic: automatic, target: cachedRemote?.describe ?? cachedRelease?.latest)
        write(
            UpdateState(phase: "running", startedAt: Date(), finishedAt: nil, pid: nil),
            inheritingInstaller: false)
        detach(script: script, source: source)
        watch()
        lastFetch = nil
        return (true, await status(refreshing: false))
    }

    /// Puts this process onto a build that is already on disk, without rebuilding anything.
    ///
    /// A machine that built and never restarted used to be a dead end wearing the words "restart the
    /// bridge there" — a terminal instruction for the one thing the bridge can do to itself. It
    /// refuses without a supervisor, because a bridge that exits with nothing to start it again is a
    /// machine no phone can reach.
    ///
    /// - Parameter anyway: start over although no newer build is waiting. The job is marked
    ///   `reloadOnly`, so a restart that installed nothing is not remembered as an update taken.
    func restart(anyway: Bool = false) async -> (accepted: Bool, status: UpdateStatus) {
        var current = await status(refreshing: false)
        guard hooks.manager() != "manual" else {
            current.reason =
                "Nothing supervises this bridge, so it would not come back. Start it on that "
                + "machine instead."
            return (false, current)
        }
        let owed = current.restartRequired || current.phase == "restarting"
        guard anyway || owed else {
            current.reason = "This bridge is already running the build in its checkout."
            return (false, current)
        }
        guard barrier == nil else { return (true, current) }
        guard job?.isFinished != false else {
            current.reason = "An update is already under way on that machine."
            return (false, current)
        }
        begin(
            .restart, automatic: false, target: BridgeVersion.onDisk()?.version, reloadOnly: !owed)
        beginRestart()
        return (true, await status(refreshing: false))
    }

    /// Turns unattended updating on or off. It is the machine's setting rather than a device's, so
    /// two clients can never disagree about it and a phone nobody opens again does not stop it.
    /// The answer consults the project like any other check. A client renders the whole row from
    /// what comes back, so answering without it would turn a machine that was up to date into one
    /// that "cannot say" the instant somebody touched the switch — a verdict change with nothing
    /// behind it but the asking.
    func setAutomation(enabled: Bool) async -> UpdateStatus {
        policy.enabled = enabled
        writePolicy()
        return await status(refreshing: true)
    }

    /// Hands the work to a process that keeps running after this one answers, and stops caring
    /// about it: the script builds, and the restart is this process's own job — see ``watch()``.
    private func detach(script: String, source: String?) {
        var environment = ["BRIDGE_STATE_DIR": stateDirectory.path]
        if let source { environment["BRIDGE_SRC"] = source }
        if source == nil, let releaseInstall {
            environment["BRIDGE_RELEASE_BASE"] = releaseInstall.base.absoluteString
        }
        environment["HOME"] = hooks.home
        // The toolchain the status promised, so the build cannot fail on a PATH the client never saw.
        if source != nil, let toolchain = BridgeToolchain.resolve() {
            environment["BRIDGE_SWIFT"] = toolchain
        }
        Shell.spawn("/bin/bash", [script, "--update", "--managed"], environment: environment)
    }

    /// Reconciles a process that just started with the update that may have been running when it
    /// did: a phase of `restarting` means this process *is* that restart, and a build still in
    /// flight has to be watched again, because the binary it produces still needs loading.
    func resume() {
        let state = readState()
        switch state?.phase {
        case "restarting", "waiting":
            if !restartsOnly {
                policy.noteSuccess(target: landedTarget(running: true))
                writePolicy()
            }
            write(
                UpdateState(
                    phase: "succeeded", startedAt: state?.startedAt, finishedAt: Date(), pid: nil))
            concludeJob()
        case "running", "building":
            watch()
        case "failed":
            failJob(InstallerLog.failure(in: logTail(lines: 40, characters: 6000)))
        default:
            concludeJob()
        }
    }

    /// The job that was in flight when the last process stopped, judged by the process that came
    /// back: did it come back on the build the job made.
    private func concludeJob() {
        guard var current = job, !current.isFinished else { return }
        let (outcome, reason) = UpdateJob.conclusion(
            of: current, runningBuiltAt: hooks.stamp()?.builtAt ?? Self.executableModified(),
            processStarted: Self.processStarted, restartStillOwed: restartOwed())
        current.finish(outcome, reason: reason, landed: runningVersion())
        job = current
        writeJob()
    }

    /// Restarting is the bridge's own move, not the script's.
    ///
    /// Every way of asking a supervisor to restart a service kills the process group the asking
    /// script lives in — and a launchd job that keeps being respawned will happily rebuild and
    /// restart forever. So the script stops at `restarting`, and the bridge exits: `Restart=always`
    /// and `KeepAlive` bring it straight back, now running the binary that was just built.
    ///
    /// The poll is bounded by the installer's life rather than by a count of iterations: a build
    /// that outlived a twenty-minute cap used to land on disk with nothing left watching for it,
    /// and the machine then stopped taking updates forever while reporting a failure that never
    /// happened.
    private func watch() {
        Task { [weak self] in
            guard let self else { return }
            while true {
                try? await Task.sleep(for: .seconds(2))
                let phase = await self.phaseOnDisk()
                await self.follow(installerPhase: phase)
                if phase == "restarting" {
                    await self.beginRestart()
                    return
                }
                if phase == "failed" {
                    await self.noteFailedAttempt()
                    await self.failJob(nil)
                    return
                }
                if phase == "succeeded" || phase == nil { return }
                if await self.installerAlive() == false {
                    // A dead installer that got as far as writing the build is a restart owed, not a
                    // failure: the binary is on disk and only the loading of it is missing.
                    if await self.restartOwed() {
                        await self.beginRestart()
                    } else {
                        await self.markFailed()
                    }
                    return
                }
            }
        }
    }

    private func phaseOnDisk() -> String? { readState()?.phase }

    /// The job's step, moved to wherever the installer says the build has got to.
    ///
    /// Once the download is done the checkout sits on exactly what is being built, so the job's
    /// target is read from it then: the version a client last saw offered can be a push behind the
    /// one the installer's own fetch found.
    private func follow(installerPhase phase: String?) {
        guard let phase, let step = UpdateJob.Step(installerPhase: phase),
            step != .waitForIdle, step != .restart, var current = job, !current.isFinished
        else { return }
        let before = current.step
        current.advance(to: step)
        guard current.step != before else { return }
        if before == .download, current.kind == .update {
            if let source {
                current.target = BridgeVersion.describe(source: source)
            } else if let target = readState()?.target {
                current.target = target
            }
        }
        job = current
        writeJob()
    }

    /// Starts a job, replacing whatever finished one was on record.
    private func begin(
        _ kind: UpdateJob.Kind, automatic: Bool, target: String?, reloadOnly: Bool = false
    ) {
        job = UpdateJob.begin(
            kind, automatic: automatic, from: runningVersion(), target: target,
            reloadOnly: reloadOnly)
        writeJob()
    }

    /// Ends the job as failed, on the step the installer says it failed in — a refusal in the first
    /// second of a build is the build's, whatever step the last poll happened to see.
    private func failJob(_ reason: String?) {
        guard var current = job, !current.isFinished else { return }
        if let failedIn = readState()?.failedIn, let step = UpdateJob.Step(installerPhase: failedIn) {
            if current.step == .download, step != .download, let source {
                current.target = BridgeVersion.describe(source: source)
            }
            current.advance(to: step)
        }
        let named =
            reason ?? InstallerLog.failure(in: logTail(lines: 40, characters: 6000))
            ?? "The update stopped without saying why — the log on that machine has the rest."
        current.finish(.failed, reason: named, landed: runningVersion())
        job = current
        writeJob()
    }

    private func deferJob(_ reason: String) {
        guard var current = job, !current.isFinished else { return }
        current.finish(.deferred, reason: reason, landed: runningVersion())
        job = current
        writeJob()
    }

    private func advanceJob(to step: UpdateJob.Step) {
        guard var current = job, !current.isFinished else { return }
        current.advance(to: step)
        job = current
        writeJob()
    }

    /// What this process is running, as the job records it at either end.
    private func runningVersion() -> String? {
        hooks.stamp()?.version ?? source.map { BridgeVersion.describe(source: $0) }
            ?? (releaseInstall == nil ? nil : BridgeVersion.fallback)
    }

    private func writeJob() {
        guard let job, let data = try? JSONCoding.encoder.encode(job) else { return }
        try? data.write(to: jobURL, options: .atomic)
    }

    private func restartOwed() -> Bool { restartRequired(source: source) }

    /// A restart taken with no build waiting is not an update: it neither counts as one taken nor
    /// forgives the build that last refused to land.
    private var restartsOnly: Bool { job?.reloadOnly == true }

    private func markFailed() {
        write(
            UpdateState(
                phase: "failed", startedAt: readState()?.startedAt, finishedAt: Date(), pid: nil))
        noteFailedAttempt()
        failJob(
            InstallerLog.failure(in: logTail(lines: 40, characters: 6000))
                ?? "The installer stopped before it finished, without saying why.")
    }

    /// A failure is recorded against a name the next attempt will ask about. The two ends read the
    /// commit from different places — one abbreviates, one does not — and a backoff keyed to a
    /// string nothing ever matches is a backoff that never holds anything off.
    private func noteFailedAttempt() {
        let target =
            cachedRemote?.commit ?? cachedRelease?.latest ?? remoteHead(source ?? "") ?? "unknown"
        policy.noteFailure(target: UpdatePolicy.key(target))
        writePolicy()
    }

    /// The restart, held behind the one question that matters: is anything running that this would
    /// destroy. The wait is reported rather than silent, and it is abandoned rather than held
    /// forever — a machine that never goes quiet keeps its build on disk and its offer to load it.
    private func beginRestart() {
        guard barrier == nil else { return }
        guard hooks.manager() != "manual" else {
            // Nothing here would start the bridge again, so the job is over with the build on disk:
            // `restartRequired` is what says the loading is still owed. Leaving the phase at
            // `restarting` would wear an installation that never ends and refuse every future
            // press, on the one kind of machine nobody can reach to clear it.
            write(
                UpdateState(
                    phase: "succeeded", startedAt: readState()?.startedAt, finishedAt: Date(),
                    pid: nil))
            deferJob(
                "Built. Nothing on that machine would start the bridge again, so it keeps running "
                    + "the old build until somebody starts it there.")
            return
        }
        advanceJob(to: .waitForIdle)
        waitingSince = Date()
        write(
            UpdateState(
                phase: "waiting", startedAt: readState()?.startedAt, finishedAt: nil, pid: nil))
        barrier = Task { [weak self] in
            guard let self else { return }
            let deadline = Date().addingTimeInterval(Self.quietDeadline)
            while Date() < deadline {
                if await self.machineIsQuiet() {
                    await self.finishAndExit()
                    return
                }
                try? await Task.sleep(for: .seconds(5))
            }
            await self.abandonRestart()
        }
    }

    /// Asked twice, a second apart. The gap between deciding to stop and stopping is the whole
    /// window in which a turn can start, and asking once leaves it as wide as the code between.
    private func machineIsQuiet() async -> Bool {
        guard let quiet else { return false }
        guard await quiet().quiet else { return false }
        try? await Task.sleep(for: .seconds(1))
        return await quiet().quiet
    }

    private func abandonRestart() {
        barrier = nil
        waitingSince = nil
        write(
            UpdateState(
                phase: "succeeded", startedAt: readState()?.startedAt, finishedAt: Date(), pid: nil))
        guard !restartsOnly else {
            failJob("That machine was never idle long enough to restart, so nothing changed.")
            return
        }
        deferJob(
            "Built, but the machine was never idle long enough to restart. The new build loads the "
                + "next time the bridge restarts.")
    }

    private func finishAndExit() async {
        advanceJob(to: .restart)
        write(
            UpdateState(
                phase: "restarting", startedAt: readState()?.startedAt, finishedAt: Date(),
                pid: nil))
        if !restartsOnly {
            policy.noteSuccess(target: landedTarget(running: false))
            writePolicy()
        }
        await settle?()
        try? await Task.sleep(for: .milliseconds(300))
        hooks.terminate()
    }

    /// The machine looking for its own updates, on its own, and taking them when it can finish the
    /// job. Every gate here is a refusal to act on something a person would want to be asked about:
    /// counts read off refs a failed fetch left behind, a commit that has already refused to build,
    /// an installer still running, and a machine with nothing to bring it back.
    func startAutomation() {
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            while !Task.isCancelled {
                await self?.considerUpdating()
                try? await Task.sleep(for: .seconds(Self.lookEvery))
            }
        }
    }

    func considerUpdating() async {
        guard policy.enabled, hooks.manager() != "manual", !installerAlive(),
            barrier == nil
        else { return }
        let current = await status(refreshing: true)
        // A build this machine already made and never loaded is the job it is furthest through, and
        // the checkout is level with the project by then — so the offer that would have driven this
        // is gone and only the loading is left. Missing it means running the old binary until
        // somebody opens the app, which is the thing automation exists to stop needing.
        if current.restartRequired, current.canRestart {
            // A restart that has already been taken for this exact binary and did not settle the
            // claim is a restart that cannot settle it. Taking it again is the loop, not the fix.
            guard policy.allowsRestart(of: Self.executableModified()) else { return }
            policy.noteRestart(of: Self.executableModified())
            writePolicy()
            if job?.isFinished != false {
                begin(.restart, automatic: true, target: BridgeVersion.onDisk()?.version)
            }
            beginRestart()
            return
        }
        guard current.canUpdate, current.updateAvailable, current.remote?.ok == true,
            let target = current.latestCommit ?? current.latestVersion, policy.allows(target: target)
        else { return }
        _ = await start(automatic: true)
    }

    /// The script is copied out of the checkout before it runs: bash reads a script as it executes,
    /// and the update rewrites that file underneath it.
    ///
    /// The project's own copy wins over the local one wherever the fetch reached it. An installer
    /// bug can only be fixed by the installer that replaces it, and the machines carrying a broken
    /// one are exactly the machines nobody opens a terminal on. The staging directory is this user's
    /// alone: a fixed path in a shared `/tmp` is a script somebody else can write between the copy
    /// and the run, and an unattended loop turns that window from "when somebody presses" into
    /// "every half hour, forever".
    private func stagedScript(source: String) -> String? {
        let directory = stateDirectory.appendingPathComponent("staging")
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let staged = directory.appendingPathComponent("install.sh").path
        if let head = remoteHead(source) {
            let script = Shell.run("git", ["show", "\(head):install.sh"], cwd: source)
            if script.contains("#!"), write(script, to: staged) { return staged }
        }
        let local = "\(source)/install.sh"
        guard let script = try? String(contentsOfFile: local, encoding: .utf8),
            write(script, to: staged)
        else { return nil }
        return staged
    }

    private func write(_ script: String, to path: String) -> Bool {
        guard (try? script.write(toFile: path, atomically: true, encoding: .utf8)) != nil else {
            return false
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return true
    }

    /// Only the fetch is rate-limited — it is the part that costs a network round trip. How far
    /// behind this checkout is gets recomputed every time: it is a local question, and the answer
    /// changes the moment the checkout moves.
    private func remoteState() -> RemoteState? {
        guard let source else {
            lastRemoteError = "There is no checkout here to compare against the project."
            return nil
        }
        if lastFetch.map({ Date().timeIntervalSince($0) >= 300 }) ?? true {
            let complaint = Shell.runCapturingErrors(
                "git", ["fetch", "--quiet", "--tags", "origin"], cwd: source, timeout: 25)
            lastFetch = Date()
            lastRemoteError = complaint.trimmedOrNil().map {
                "Could not reach the project: \(String($0.prefix(200)))"
            }
        }
        guard let upstream = remoteRef(source), let head = remoteHead(source) else {
            lastRemoteError =
                lastRemoteError ?? "This checkout tracks nothing that could be compared against."
            return nil
        }
        let behind =
            Int(
                Shell.run("git", ["rev-list", "--count", "HEAD..\(head)"], cwd: source)
                    .trimmedOrNil() ?? "")
        let ahead =
            Int(
                Shell.run("git", ["rev-list", "--count", "\(head)..HEAD"], cwd: source)
                    .trimmedOrNil() ?? "")
        guard let behind, let ahead else {
            lastRemoteError = "git could not count how far this checkout is from the project."
            return nil
        }
        let changes = Shell.run(
            "git", ["log", "--pretty=format:%s", "-20", "HEAD..\(head)"], cwd: source
        ).split(separator: "\n").map(String.init)
        let mine =
            ahead > 0
            ? Shell.run(
                "git", ["log", "--pretty=format:%s", "-20", "\(head)..HEAD"], cwd: source
            ).split(separator: "\n").map(String.init) : []
        let describe = Shell.run("git", ["describe", "--tags", "--always", head], cwd: source)
            .trimmedOrNil()
        let state = RemoteState(
            commit: String(head.prefix(7)), describe: describe, changes: changes,
            release: release(source: source, head: head, changes: changes), behind: behind,
            ahead: ahead, aheadSubjects: mine, ref: upstream, at: Date(),
            fetchFailed: lastRemoteError)
        cachedRemote = state
        return state
    }

    /// What the project's head would bring, in the changelog's own words: the releases newer than
    /// what this process runs, and the headlines of anything past the newest tag. Read once per
    /// head — the answer only changes when the head does or this process is replaced.
    private func release(source: String, head: String, changes: [String]) -> UpdateRelease {
        let running = runningVersion()
        let key = "\(head)|\(running ?? "-")"
        if let releaseCache, releaseCache.key == key { return releaseCache.release }
        let tag = Shell.run("git", ["describe", "--tags", "--abbrev=0", head], cwd: source)
            .trimmedOrNil()
        let past = tag.flatMap {
            Int(
                Shell.run("git", ["rev-list", "--count", "\($0)..\(head)"], cwd: source)
                    .trimmedOrNil() ?? "")
        }
        let untagged =
            (past ?? 0) > 0 && tag != nil
            ? Shell.run(
                "git", ["log", "--pretty=format:%s", "-20", "\(tag!)..\(head)", "^HEAD"],
                cwd: source
            ).split(separator: "\n").map(String.init) : []
        let changelog = Shell.run("git", ["show", "\(head):CHANGELOG.md"], cwd: source)
        let release = UpdateRelease.assemble(
            changelog: changelog, running: running, tag: tag, commitsPastTag: past,
            untaggedSubjects: untagged, newSubjects: changes)
        releaseCache = (key, release)
        return release
    }

    /// The name of the line this checkout is measured against, so a machine deliberately on a
    /// feature branch is not silently counted as behind everyone else's master.
    private func remoteRef(_ source: String) -> String? {
        if let upstream = Shell.run(
            "git", ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"], cwd: source
        ).trimmedOrNil() {
            return upstream
        }
        for candidate in ["origin/HEAD", "origin/master", "origin/main"]
        where Shell.run("git", ["rev-parse", candidate], cwd: source).trimmedOrNil() != nil {
            return candidate
        }
        return nil
    }

    /// The branch this checkout tracks, falling back to the remote's default branch: an install
    /// that was cloned normally tracks one, but a checkout moved between machines may not.
    private func remoteHead(_ source: String) -> String? {
        guard !source.isEmpty else { return nil }
        if let upstream = Shell.run(
            "git", ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"], cwd: source
        ).trimmedOrNil() {
            return Shell.run("git", ["rev-parse", upstream], cwd: source).trimmedOrNil()
        }
        for candidate in ["origin/HEAD", "origin/master", "origin/main"] {
            if let resolved = Shell.run("git", ["rev-parse", candidate], cwd: source).trimmedOrNil()
            {
                return resolved
            }
        }
        return nil
    }

    /// What the checkout is carrying that a fast-forward would have to survive, named rather than
    /// merely counted: "it has uncommitted changes" is not something anybody can act on.
    private func dirt(_ source: String) -> UpdateObstacle? {
        let porcelain = Shell.run("git", ["status", "--porcelain"], cwd: source)
            .split(separator: "\n").map(String.init)
        guard !porcelain.isEmpty else { return nil }
        let untracked = porcelain.filter { $0.hasPrefix("??") }
        let changed = porcelain.filter { !$0.hasPrefix("??") }
        let summary =
            changed.isEmpty
            ? "The checkout at \(source) has \(untracked.count) untracked files, and the installer "
                + "refuses to build a tree it did not expect."
            : "The checkout at \(source) has \(changed.count) uncommitted changes"
                + (untracked.isEmpty ? "." : " and \(untracked.count) untracked files.")
        return UpdateObstacle(
            kind: "dirty", summary: summary,
            items: (changed + untracked).map { String($0.dropFirst(3)) })
    }

    /// A build that landed while this process kept running. Under a service manager it lasts
    /// seconds; under `manual` it lasts until somebody starts the bridge again, and for that whole
    /// time the checkout is not what is answering the request.
    ///
    /// A build has landed that this process is not running.
    ///
    /// The question is about a *binary*, so it is asked of the binary: the file this process was
    /// launched from is newer than the launch. Nothing else can be true of a build that landed
    /// while this one was running, and nothing else stays false once it has been loaded.
    ///
    /// It used to be asked of the checkout — the stamped commit against `HEAD` — which is a
    /// different question with the same answer only when a build follows every checkout move. A
    /// `git pull` on its own moves HEAD and builds nothing, and the bridge then reported a landed
    /// build forever: a machine that keeps itself current restarted every two minutes onto the same
    /// binary, all night, tearing down every client's stream and every turn's cgroup with it, over
    /// work no restart could do. A restart loads a build; it cannot make one.
    private func restartRequired(source: String?) -> Bool {
        guard let built = Self.executableModified() else { return false }
        return built > Self.processStarted.addingTimeInterval(BridgeVersion.stampSlack)
    }

    /// When the file this process is running was last written.
    static func executableModified() -> Date? {
        guard let path = Bundle.main.executableURL?.resolvingSymlinksInPath().path,
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        else { return nil }
        return attributes[.modificationDate] as? Date
    }

    /// When this process began. `main` reads it at launch; a static is only set when first read.
    static let processStarted = Date()

    private func readState() -> UpdateState? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONCoding.decoder.decode(UpdateState.self, from: data)
    }

    /// The installer writes its own pid over this the moment it starts, so a phase written from
    /// here carries the one already on disk rather than erasing the liveness fact — but only while
    /// the phase is one an installer could still be inside. A pid outliving its job is a number the
    /// operating system will hand to somebody else.
    ///
    /// A new job inherits nothing: the pid on disk after a failed build is that build's installer,
    /// dead, and carried into the next job's first phase it would have that job judged failed
    /// before its own installer had written a line.
    private func write(_ state: UpdateState, inheritingInstaller: Bool = true) {
        var state = state
        if inheritingInstaller, state.pid == nil, Self.installing.contains(state.phase) {
            state.pid = readState()?.pid
        }
        guard let data = try? JSONCoding.encoder.encode(state) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }

    private func writePolicy() {
        guard let data = try? JSONCoding.encoder.encode(policy) else { return }
        try? data.write(to: policyURL, options: .atomic)
    }

    /// A tail, not a transcript: a Swift build prints thousands of lines of warnings, and this
    /// rides in every poll a client makes while the update runs.
    private func logTail(lines: Int = 12, characters: Int = 2000) -> String? {
        guard let contents = try? String(contentsOf: logURL, encoding: .utf8) else { return nil }
        let tail = contents.split(separator: "\n").suffix(lines).joined(separator: "\n")
        return String(tail.suffix(characters)).trimmedOrNil()
    }

    /// How often an unattended machine looks, and how long a restart may wait for the machine to go
    /// quiet before it gives the build back to the person.
    private static let lookEvery: TimeInterval = 30 * 60
    private static let quietDeadline: TimeInterval = 12 * 3600

    /// Whether something will start this process again if it exits — the whole restart strategy
    /// rests on it, so the question is asked of the supervisor this process actually runs under,
    /// not of a unit name someone hoped for. On Linux that is our own cgroup and its `Restart=`;
    /// on macOS, the launch agent the installer writes, whose `KeepAlive` we know.
    ///
    /// Asked every time rather than once: a service installed after this process started would
    /// otherwise be reported as `manual` for the life of the process, and `manual` is exactly what
    /// changes what the button on the other end promises.
    static func serviceManager() -> String {
        #if os(macOS)
            let listed = Shell.run("launchctl", ["list"], timeout: 10)
            return [ServerIdentity.label, ServerIdentity.Former.label].contains(where: listed.contains)
                ? "launchd" : "manual"
        #else
            guard let unit = systemdUnit() else { return "manual" }
            let restart = Shell.run(
                "systemctl", ["--user", "show", unit, "-p", "Restart", "--value"], timeout: 10
            ).trimmedOrNil()
            return restart == "always" || restart == "on-success" ? "systemd" : "manual"
        #endif
    }

    /// The systemd unit this process belongs to, read off its own cgroup: the last path component
    /// that names a service, since the user manager itself (`user@1000.service`) is one too.
    static func systemdUnit() -> String? {
        guard let cgroup = ProcessProbe.readProcText("/proc/self/cgroup") else {
            return nil
        }
        for line in cgroup.split(separator: "\n") {
            let units = line.split(separator: "/").filter { $0.hasSuffix(".service") }
            if let unit = units.last, !unit.hasPrefix("user@") { return String(unit) }
        }
        return nil
    }
}
