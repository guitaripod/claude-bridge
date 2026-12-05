import Foundation

/// The server under the name it had until 1.52.0.
///
/// An installer from before the rename builds this checkout, checks that `claude-bridge` in the
/// build folder starts, and has its runner start that file. This is that file: it hands over to
/// `tailscode-server`, built beside it, with the arguments and the environment it was given. The
/// server then finds itself in an install that carries the former names and moves it to its own.
enum FormerName {
    static func handOver() -> Never {
        let own = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let server = own.resolvingSymlinksInPath().deletingLastPathComponent()
            .appendingPathComponent("tailscode-server").path
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup(server)]
        arguments += CommandLine.arguments.dropFirst().map { strdup($0) }
        arguments.append(nil)
        execv(server, arguments)
        FileHandle.standardError.write(
            Data("claude-bridge: tailscode-server is not beside this program (\(server)).\n".utf8))
        exit(127)
    }
}

FormerName.handOver()
