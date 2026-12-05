import Foundation

/// What this server is called: the program, its service, the folder it keeps its state in and
/// where it is published. Everything that spells one of those names reads it here.
enum ServerIdentity {
    static let program = "tailscode-server"
    /// The launch agent on a Mac, and the name the program is signed under there.
    static let label = "com.guitaripod.tailscode-server"
    /// The systemd user unit on Linux.
    static let unit = "tailscode-server.service"
    /// The state folder, under the home directory.
    static let folder = ".tailscode-server"
    static let repository = "https://github.com/guitaripod/tailscode-server"
    /// How it names itself to the services it asks on a person's behalf.
    static let userAgent = "\(program) (+\(repository))"

    /// What the server was called until 1.52.0. An install from before then carries these names
    /// until it is moved (``RenamedInstall``), and a program put in place by an installer of that
    /// time still answers to the old one.
    enum Former {
        static let program = "claude-bridge"
        static let label = "com.guitaripod.claude-bridge"
        static let unit = "claude-bridge.service"
        static let folder = ".claude-bridge"
        static let repository = "https://github.com/guitaripod/claude-bridge"
    }

    /// The name this process answers to. An installer from before the rename puts the program in
    /// place as `claude-bridge` and keeps it only if it says so, so a program started under that
    /// name says it; every other is the server by its own name.
    static func spoken(arguments: [String] = CommandLine.arguments) -> String {
        let started = arguments.first.map { URL(fileURLWithPath: $0).lastPathComponent }
        return started == Former.program ? Former.program : program
    }

    /// The server's folder under a home directory. A machine that has only the former folder,
    /// because nothing ever moved it, keeps using that one.
    static func homeFolder(
        home: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String {
        let own = "\(home)/\(folder)"
        let former = "\(home)/\(Former.folder)"
        let files = FileManager.default
        return !files.fileExists(atPath: own) && files.fileExists(atPath: former) ? former : own
    }

    /// Where the installer's files are (the build stamp, the install record, the kept installer):
    /// where the environment points, else beside the store, else the folder under the home
    /// directory.
    static func stateDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String {
        if let named = environment["BRIDGE_STATE_DIR"], !named.isEmpty { return named }
        if let store = environment["BRIDGE_STORE"], !store.isEmpty {
            return URL(fileURLWithPath: store).deletingLastPathComponent().path
        }
        return homeFolder(home: home)
    }
}
