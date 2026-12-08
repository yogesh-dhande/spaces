import Foundation
import Network
import spacesdevicecore
import spacesterminalcore

/// Opens an authenticated raw-byte tunnel to a workspace service on the owning daemon. Abstracted so
/// the proxy can be driven by a fake in tests without a live daemon.
protocol BrowserTunnelDialing: Sendable { func openTunnel(to target: BrowserProxyRouteTarget) async throws -> SpacesOpenedTunnel }

/// The production dialer: opens a pinned-TLS connection to the daemon, sends an `openServiceTunnel`
/// request authenticated with the device's Keychain auth token, reads the one `ok` response line, and
/// hands the now-raw connection back for splicing.
struct SpacesMobileBrowserTunnelDialer: BrowserTunnelDialing {
    private let installationID: String
    /// This device's display name, captured once by the caller and stored rather than read here on
    /// demand: `UIDevice.current.name` is main-actor-isolated, but tunnel dialing is not.
    private let deviceName: String
    private let connectTimeout: Duration
    private let responseTimeout: Duration

    init(installationID: String, deviceName: String = "iOS Device", connectTimeout: Duration = .seconds(10), responseTimeout: Duration = .seconds(10))
    {
        self.installationID = installationID
        self.deviceName = deviceName
        self.connectTimeout = connectTimeout
        self.responseTimeout = responseTimeout
    }

    func openTunnel(to target: BrowserProxyRouteTarget) async throws -> SpacesOpenedTunnel {
        guard let authToken = SpacesMobileDeviceStore.authToken(deviceID: target.deviceID) else {
            throw SpacesTunnelError(code: .unauthorized, message: "This device is not paired anymore. Re-pair it in Spaces settings.")
        }
        let endpoint = SpacesTunnelEndpoint(
            host: target.host, port: target.port, certificateFingerprint: target.certificateFingerprint, authToken: authToken,
            clientApp: SpacesMobileTunnelClientApp.make(installationID: installationID, deviceName: deviceName))
        return try await SpacesTunnelOpener.open(
            .openServiceTunnel(.init(workspaceID: target.workspaceID, serviceName: target.serviceName)), endpoint: endpoint,
            connectTimeout: connectTimeout, responseTimeout: responseTimeout)
    }
}

enum SpacesMobileTunnelClientApp {
    static func make(installationID: String, deviceName: String) -> SpacesDeviceClientApp {
        SpacesDeviceClientApp(
            installationID: installationID, bundleID: Bundle.main.bundleIdentifier ?? SpacesDeviceFirstPartyPolicy.allowedBundleID, platform: "ios",
            deviceName: deviceName, appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
    }
}
