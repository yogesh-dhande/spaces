import Foundation

#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

/// The statusline command Spaces installs in Claude Code's settings, and the relay it runs.
/// (`spaces agent statusline` is the CLI entry point.)
///
/// Claude Code allows one `statusLine` command and hands it the session's `rate_limits` on stdin, which
/// is the only passive source of the weekly limit. Spaces therefore takes the slot and runs the user's
/// own command from inside it: the command Spaces replaced is carried in the Spaces command itself
/// (base64, after `--chain`), so a reinstall finds it again and no second place has to stay in step with
/// the settings file. The relay feeds the chained command the same stdin and lets it write straight to
/// the statusline's stdout, so what the user sees is whatever their command prints.
public enum AgentStatuslineRelay {
    /// `<spaces> agent statusline [--chain <base64>] # spaces-agent-hook v<N>`. The trailing marker makes
    /// it Spaces-owned exactly as a hook command is (see `AgentHookCommand.marker`). Unlike a hook
    /// command, output is not discarded: it is the status line.
    public static func command(spacesExecutablePath: String, chainedCommand: String?) -> String {
        let chain = chainedCommand.map { " --chain \(Data($0.utf8).base64EncodedString())" } ?? ""
        return "\(AgentHookCommand.shellQuoted(spacesExecutablePath)) agent statusline\(chain) # \(AgentHookCommand.versionedMarker())"
    }

    /// The command a Spaces statusline command chains to, or nil when it chains to none.
    static func chainedCommand(in command: String) -> String? {
        guard let range = command.range(of: " --chain ") else { return nil }
        return decodedChain(String(command[range.upperBound...].prefix { $0 != " " }))
    }

    /// The command a `--chain` argument carries.
    public static func decodedChain(_ encoded: String) -> String? { Data(base64Encoded: encoded).flatMap { String(data: $0, encoding: .utf8) } }

    /// Records what the statusline input reports, then runs `chainedCommand` with the same input and
    /// returns its exit status. Recording is the only part that may fail quietly: the status line the user
    /// sees comes from their own command, so a recording problem must never reach it. Unavailable on iOS,
    /// which has no subprocesses and never runs the statusline.
    #if os(macOS) || os(Linux)
        public static func relay(input: Data, chainedCommand: String?, record: (Data) throws -> Void, standardOutput: FileHandle = .standardOutput)
            throws -> Int32
        {
            try? record(input)
            guard let chainedCommand else { return 0 }
            // The chained command may exit without reading its stdin; the write must fail with EPIPE, not kill the relay.
            signal(SIGPIPE, SIG_IGN)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", chainedCommand]
            let stdin = Pipe()
            process.standardInput = stdin
            process.standardOutput = standardOutput
            try process.run()
            try? stdin.fileHandleForWriting.write(contentsOf: input)
            try? stdin.fileHandleForWriting.close()
            process.waitUntilExit()
            return process.terminationStatus
        }
    #endif
}
