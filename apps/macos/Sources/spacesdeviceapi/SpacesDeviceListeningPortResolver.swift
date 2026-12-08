import Foundation
import spacesdevicecore
import spacesterminalcore

/// Turns the raw listening sockets into the `listListeningPorts` answer: drops Spaces' own processes,
/// names the terminal each remaining process runs in, and reduces the list to one entry per port.
enum SpacesDeviceListeningPortResolver {
    /// A live terminal session's shell, the root its descendants are attributed to.
    struct TerminalShell: Equatable {
        let sessionID: String
        let workspaceID: String?
        let shellProcessID: Int32
    }

    /// A process belongs to a terminal when the terminal's shell is its ancestor, the same rule the
    /// resources stream uses to count a terminal's processes. A process that detached from the shell
    /// (a daemonized server) has no terminal. `excludedProcessIDs` are the daemon and its router, which
    /// the resources stream reports as "Spaces itself" rather than as anything the user runs.
    ///
    /// When several sockets share a port (an IPv4 and an IPv6 listener, or `SO_REUSEPORT` workers) the
    /// one inside a terminal wins, then the lowest pid, so the answer does not flicker between calls.
    static func resolve(
        sockets: [ListeningTCPSocket], terminals: [TerminalShell], excludedProcessIDs: Set<Int32>,
        parentPID: (Int32) -> Int32? = ProcessAncestry.parentPID(of:)
    ) -> [SpacesDeviceListeningPort] {
        var best: [Int: SpacesDeviceListeningPort] = [:]
        for socket in sockets where !(socket.processID.map { excludedProcessIDs.contains($0) } ?? false) {
            let terminal = socket.processID.flatMap { processID in
                terminals.first { ProcessAncestry.isDescendant(processID, of: $0.shellProcessID, parentPID: parentPID) }
            }
            let candidate = SpacesDeviceListeningPort(
                port: socket.port, processID: socket.processID, processName: socket.processName, terminalSessionID: terminal?.sessionID,
                workspaceID: terminal?.workspaceID)
            guard let existing = best[socket.port] else {
                best[socket.port] = candidate
                continue
            }
            let candidateHasTerminal = candidate.terminalSessionID != nil
            let existingHasTerminal = existing.terminalSessionID != nil
            // An unattributed listener loses to any attributed one on the same port.
            if candidateHasTerminal != existingHasTerminal ? candidateHasTerminal : (candidate.processID ?? .max) < (existing.processID ?? .max) {
                best[socket.port] = candidate
            }
        }
        return best.values.sorted { $0.port < $1.port }
    }
}
