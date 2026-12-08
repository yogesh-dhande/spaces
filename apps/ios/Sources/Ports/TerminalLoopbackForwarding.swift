import Foundation
import spacesdevicecore

/// What a tapped `http://localhost:N` link in a terminal needs from the app: a forward from this
/// iPhone's loopback to the session host's, and a way to reach the Ports screen.
struct TerminalLoopbackForwarding: Sendable {
    let forward: @MainActor @Sendable (_ remotePort: Int, _ localPort: Int?) async -> SpacesPortForwardOutcome
    let showPorts: @MainActor @Sendable () -> Void

    /// For a viewer built without an app model (previews and tests that never tap a loopback link).
    static let unavailable = TerminalLoopbackForwarding(forward: { _, _ in .failed("Port forwarding isn't available here.") }, showPorts: {})
}

/// The alert a port clash raises: the link that could not open and what holds its local port.
struct PortForwardClashPrompt: Identifiable, Equatable {
    let clash: SpacesPortForwardClash
    let url: URL

    var id: String { "\(clash.key.deviceID):\(clash.key.remotePort):\(clash.localPort)" }
    var title: String { clash.iPhoneTitle }
    var message: String { clash.iPhoneMessage }
}

extension SpacesPortForwardClash {
    var iPhoneTitle: String { "Port \(localPort) is in use" }

    var iPhoneMessage: String {
        let question = suggestedLocalPort == nil ? "" : " Open \(deviceName)'s \(key.remotePort) at another port?"
        switch holder {
        case .forward(let deviceName, let remotePort): return "\(deviceName)'s \(remotePort) is already open on this iPhone.\(question)"
        case .process, .unknown: return "Port \(localPort) is already in use on this iPhone.\(question)"
        }
    }
}
