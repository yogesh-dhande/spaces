import Foundation

/// One TCP port a process on the device is listening on, reachable through the device's loopback.
///
/// `terminalSessionID` and `workspaceID` are set when the process is a descendant of a live terminal
/// session the daemon owns, the same sessions the resources stream reports per terminal. `workspaceID`
/// is nil for a workspace-less session, and both are nil for a process outside every terminal (a
/// daemonized server, a program started from another app).
public struct SpacesDeviceListeningPort: Codable, Sendable, Equatable {
    public let port: Int
    /// The owning process, nil when the daemon cannot inspect it (another user's process, a root-owned
    /// proxy). The port is still reachable through the tunnel.
    public let processID: Int32?
    /// The executable name, as the OS reports it (truncated by the OS on some platforms).
    public let processName: String?
    public let terminalSessionID: String?
    public let workspaceID: String?

    public init(port: Int, processID: Int32?, processName: String?, terminalSessionID: String? = nil, workspaceID: String? = nil) {
        self.port = port
        self.processID = processID
        self.processName = processName
        self.terminalSessionID = terminalSessionID
        self.workspaceID = workspaceID
    }
}

/// Result of `listListeningPorts`: one entry per port, sorted by port number.
public struct SpacesDeviceListeningPortsResult: Codable, Sendable, Equatable {
    public let ports: [SpacesDeviceListeningPort]

    public init(ports: [SpacesDeviceListeningPort]) { self.ports = ports }
}
