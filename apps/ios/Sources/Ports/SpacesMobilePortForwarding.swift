import Foundation
import UIKit
import spacesdevicecore

/// The iPhone's port forwards: its own loopback ports that show a paired device's loopback ports.
///
/// The manager comes from the shared core; this wires it to the app model's device connections. The
/// model attaches itself after it is fully initialized, since the connections live on it.
@MainActor final class SpacesMobilePortForwarding {
    private let link = ModelLink()
    let manager: SpacesPortForwardManager

    init() {
        // Built from a holder both closures share, so the forwarder's dial and the listing reach the
        // model once it is attached without the manager owning it.
        let link = link
        manager = SpacesPortForwardManager(
            listListeningPorts: { deviceID in
                guard let model = await link.model else { throw SpacesTunnelError(code: nil, message: "This device is not reachable.") }
                return try await model.listListeningPorts(deviceID: deviceID)
            },
            makeForwarder: { key, localPort, onConnectionCount in
                SpacesLoopbackPortForwarder(
                    localPort: localPort, remotePort: key.remotePort,
                    dial: { remotePort in
                        guard let model = await link.model else { throw SpacesTunnelError(code: nil, message: "This device is not reachable.") }
                        return try await model.openPortTunnel(deviceID: key.deviceID, remotePort: remotePort)
                    }, onConnectionCountChange: onConnectionCount)
            })
    }

    func attach(_ model: SpacesMobileAppModel) { link.model = model }

    /// Holds the model weakly, so the manager's closures never retain it.
    @MainActor private final class ModelLink: Sendable { weak var model: SpacesMobileAppModel? }
}

extension SpacesMobileAppModel {
    /// Forwards `deviceID`'s loopback `remotePort` to this iPhone's loopback (the same port, or `localPort`
    /// when the user picked one), for a tapped terminal link or the Ports screen.
    func forwardPort(deviceID: String, remotePort: Int, localPort: Int? = nil) async -> SpacesPortForwardOutcome {
        await portForwarding.manager.forward(
            key: SpacesPortForwardKey(deviceID: deviceID, remotePort: remotePort), deviceName: pairedDeviceName(deviceID), localPort: localPort)
    }

    func pairedDeviceName(_ deviceID: String) -> String { pairedDevices.first { $0.id == deviceID }?.name ?? "That device" }

    /// Raises Settings > Ports, for a clash alert's "Show Ports".
    func showPorts() {
        isShowingPorts = true
        selectedTab = .settings
    }
}
