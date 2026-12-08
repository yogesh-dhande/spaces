import Foundation

/// One listening port on one device as the Ports screens list it: the process holding it, the
/// workspace it belongs to, and whether a workspace configures it as a service.
public struct SpacesDevicePortRow: Identifiable, Equatable, Sendable {
    public let deviceID: String
    public let deviceName: String
    public let port: Int
    /// The holding process, or `unknownProcessName` when the device cannot inspect it.
    public let processName: String
    public static let unknownProcessName = "unknown process"
    /// `project / workspace / terminal` for a port a workspace's terminal started, or for a configured
    /// service with no terminal behind it `project / workspace / service`; nil when neither applies.
    public let workspacePath: String?
    /// A workspace's service configuration assigns this port.
    public let isConfigured: Bool

    public var id: String { "\(deviceID):\(port)" }

    /// What the list offers for a port. A viewing device's own ports, ports already forwarded here, and
    /// ports a workspace configures as a service all offer Open (a configured remote one is forwarded
    /// first, then opened); every other remote port offers Forward.
    public enum ListingAction: Equatable, Sendable {
        case open
        case forward
    }

    public func listingAction(isForwarded: Bool, isOnViewingDevice: Bool = false) -> ListingAction {
        isOnViewingDevice || isForwarded || isConfigured ? .open : .forward
    }

    public init(deviceID: String, deviceName: String, port: Int, processName: String, workspacePath: String?, isConfigured: Bool) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.port = port
        self.processName = processName
        self.workspacePath = workspacePath
        self.isConfigured = isConfigured
    }

    /// Rows for `ports`, in port order, named from the device's overview (nil while it has not loaded).
    public static func rows(deviceID: String, deviceName: String, ports: [SpacesDeviceListeningPort], overview: SpacesDeviceOverviewPayload?)
        -> [Self]
    {
        let workspacesByID = Dictionary((overview?.workspaces ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var configured: [Int: (workspace: SpacesDeviceWorkspaceSummary, service: String)] = [:]
        for workspace in overview?.workspaces ?? [] {
            for assigned in workspace.assignedPorts where configured[assigned.port] == nil { configured[assigned.port] = (workspace, assigned.name) }
        }
        return ports.sorted { $0.port < $1.port }.map { port in
            var path: String?
            if let workspaceID = port.workspaceID, let workspace = workspacesByID[workspaceID] {
                let terminal = port.terminalSessionID.flatMap { terminalName(sessionID: $0, workspace: workspace, overview: overview) }
                path = [workspace.projectName, workspace.displayName, terminal].compactMap { $0 }.joined(separator: " / ")
            } else if let match = configured[port.port] {
                path = [match.workspace.projectName, match.workspace.displayName, match.service].joined(separator: " / ")
            }
            return Self(
                deviceID: deviceID, deviceName: deviceName, port: port.port, processName: port.processName ?? unknownProcessName, workspacePath: path,
                isConfigured: configured[port.port] != nil)
        }
    }

    /// The name the sidebar shows for a terminal session: its agent, process or terminal row, else its title.
    public static func terminalName(sessionID: String, workspace: SpacesDeviceWorkspaceSummary, overview: SpacesDeviceOverviewPayload?) -> String? {
        let title = overview?.sessions.first { $0.id == sessionID }?.title
        return workspace.codingAgentRows.first { $0.sessionID == sessionID }?.name ?? workspace.processRows.first { $0.sessionID == sessionID }?.name
            ?? workspace.terminalRows.first { $0.sessionID == sessionID }?.title ?? title
    }
}
