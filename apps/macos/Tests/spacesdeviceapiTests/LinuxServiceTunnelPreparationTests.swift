#if os(Linux) && canImport(OpenSSL)
    import Foundation
    import Testing

    @testable import spacesdeviceapi
    @testable import spacesdevicecore
    @testable import spacesterminalcore

    @Suite struct LinuxServiceTunnelPreparationTests {
        @Test func testAuthorizationFailureReturnsUnauthorizedRejection() throws {
            let identityRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
                "spaces-linux-tunnel-preparation-tests-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: identityRoot) }
            let identity = try TerminalServiceTLSIdentityStore.loadOrCreate(root: identityRoot)
            let server = SpacesDeviceAPIServer(host: "127.0.0.1", port: 0, identity: identity, pairingStoreProtocol: RejectingPairingStore())
            // An unstarted server refuses admission before it authorizes, which would mask the rejection under test.
            try server.start()
            defer { server.stop() }
            let tunnelRequest = SpacesDeviceServiceTunnelRequest(workspaceID: "workspace-1", serviceName: "web")
            let request = SpacesDeviceAPIRequest(
                command: .openServiceTunnel(tunnelRequest), authToken: "revoked-token",
                clientApp: SpacesDeviceClientApp(
                    installationID: "revoked-installation", bundleID: SpacesDeviceFirstPartyPolicy.allowedBundleID, platform: "ios",
                    deviceName: "iPhone", appVersion: "1.0"))

            let outcome = server.prepareServiceTunnel(request, target: .service(tunnelRequest))

            guard case .reject(let response) = outcome else {
                Issue.record("Authorization failures must return a protocol rejection instead of escaping the tunnel branch.")
                return
            }
            #expect(!(response.ok))
            #expect(response.errorCode == .unauthorized)
            #expect(response.message == SpacesDevicePairingError.invalidAuthToken.localizedDescription)
        }

        @Test func testPortTunnelAuthorizationFailureReturnsUnauthorizedRejection() throws {
            let identityRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
                "spaces-linux-port-tunnel-preparation-tests-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: identityRoot) }
            let identity = try TerminalServiceTLSIdentityStore.loadOrCreate(root: identityRoot)
            let server = SpacesDeviceAPIServer(host: "127.0.0.1", port: 0, identity: identity, pairingStoreProtocol: RejectingPairingStore())
            // An unstarted server refuses admission before it authorizes, which would mask the rejection under test.
            try server.start()
            defer { server.stop() }
            let tunnelRequest = SpacesDevicePortTunnelRequest(port: 3000)
            let request = SpacesDeviceAPIRequest(
                command: .openPortTunnel(tunnelRequest), authToken: "revoked-token",
                clientApp: SpacesDeviceClientApp(
                    installationID: "revoked-installation", bundleID: SpacesDeviceFirstPartyPolicy.allowedBundleID, platform: "ios",
                    deviceName: "iPhone", appVersion: "1.0"))

            guard case .reject(let response) = server.prepareServiceTunnel(request, target: .port(tunnelRequest)) else {
                Issue.record("Authorization failures must return a protocol rejection instead of escaping the tunnel branch.")
                return
            }
            #expect(response.errorCode == .unauthorized)
        }
    }

    private final class RejectingPairingStore: SpacesDevicePairingStoreProtocol, @unchecked Sendable {
        func issueToken(for clientApp: SpacesDeviceClientApp, presentedToken: String?) throws -> String {
            throw SpacesDevicePairingError.invalidAuthToken
        }

        func listDevices() throws -> [SpacesDevicePairedClient] { [] }

        func revoke(installationID: String) throws {}

        func removeAll() throws {}
        func pushRegistrations() throws -> [String: SpacesDevicePushRegistration] { [:] }
        func setPushRegistration(_: SpacesDevicePushRegistration, forInstallationID _: String) throws {}
        func clearPushRegistration(forInstallationID _: String, matchingCapability _: String?) throws -> SpacesDevicePushRegistration? { nil }

        func authorize(clientApp: SpacesDeviceClientApp?, authToken: String?) throws { throw SpacesDevicePairingError.invalidAuthToken }

        func validate(clientApp: SpacesDeviceClientApp) throws {}
    }
#endif
