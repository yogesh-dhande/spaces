import Foundation
import spacesdevicecore

/// What the Ports pane shows, derived from the open forwards and what each device reports listening.
/// Kept apart from the views so the rules (which action a port gets, what a forward's detail says,
/// what is left out of the listing) are unit-testable.
struct PortsPaneContent: Equatable {
    struct ForwardRow: Equatable, Identifiable {
        let key: SpacesPortForwardKey
        let localhost: String
        /// `device:remotePort · process · workspace path`, with whatever the device still reports.
        let detail: String
        /// Set when the forward sits on another local port than its remote one.
        let movedNote: String?
        let connections: String
        var id: SpacesPortForwardKey { key }
    }

    typealias ListingAction = SpacesDevicePortRow.ListingAction

    struct ListingRow: Equatable, Identifiable {
        let id: String
        let deviceID: String
        let deviceName: String
        let isLocalDevice: Bool
        let port: Int
        let process: String
        let workspace: String
        let isConfigured: Bool
        let action: ListingAction
    }

    /// One connected device's latest listing; `rows` is nil until the device has answered.
    struct DeviceListing: Equatable {
        let deviceID: String
        let name: String
        let isLocal: Bool
        let rows: [SpacesDevicePortRow]?
    }

    let forwards: [ForwardRow]
    let listing: [ListingRow]
    /// Devices that have not answered yet, so the pane can say it is still looking rather than show an empty list.
    let pendingDeviceNames: [String]

    static let notInWorkspace = "not in a workspace"

    static func make(forwards: [SpacesPortForward], devices: [DeviceListing], thisDevice: String) -> Self {
        let rowsByKey: [SpacesPortForwardKey: SpacesDevicePortRow] = Dictionary(
            devices.flatMap { device in (device.rows ?? []).map { (SpacesPortForwardKey(deviceID: device.deviceID, remotePort: $0.port), $0) } },
            uniquingKeysWith: { first, _ in first })
        let forwardRows = forwards.map { forward in
            let row = rowsByKey[forward.key]
            let detail = ["\(forward.deviceName):\(forward.key.remotePort)", row?.processName, row?.workspacePath].compactMap { $0 }.joined(
                separator: " · ")
            return ForwardRow(
                key: forward.key, localhost: "localhost:\(forward.localPort)", detail: detail,
                movedNote: forward.isMoved ? "\(forward.key.remotePort) is in use on \(thisDevice)" : nil,
                connections: connectionsText(forward.connectionCount))
        }
        let forwardedLocalPorts = Set(forwards.map(\.localPort))
        let forwardedKeys = Set(forwards.map(\.key))
        // This Mac's own list includes the listeners the app opened for its forwards; those are
        // shown above, not as ports this Mac serves.
        let ordered = devices.filter { !$0.isLocal } + devices.filter(\.isLocal)
        let listingRows = ordered.flatMap { device in
            (device.rows ?? []).filter { !(device.isLocal && forwardedLocalPorts.contains($0.port)) }.map { row in
                let isForwarded = forwardedKeys.contains(SpacesPortForwardKey(deviceID: device.deviceID, remotePort: row.port))
                return ListingRow(
                    id: row.id, deviceID: device.deviceID, deviceName: device.isLocal ? thisDevice : device.name, isLocalDevice: device.isLocal,
                    port: row.port, process: row.processName, workspace: row.workspacePath ?? notInWorkspace, isConfigured: row.isConfigured,
                    action: row.listingAction(isForwarded: isForwarded, isOnViewingDevice: device.isLocal))
            }
        }
        return Self(forwards: forwardRows, listing: listingRows, pendingDeviceNames: ordered.filter { $0.rows == nil }.map(\.name))
    }

    static func connectionsText(_ count: Int) -> String {
        switch count {
        case 0: "idle"
        case 1: "1 connection"
        default: "\(count) connections"
        }
    }
}
