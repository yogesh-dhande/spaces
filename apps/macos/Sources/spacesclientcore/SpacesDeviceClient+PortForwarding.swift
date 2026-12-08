import Foundation
import spacesdevicecore

extension SpacesDeviceClient {
    /// The TCP ports a process on the device listens on through its loopback. Blocking: callers run it
    /// off the main actor.
    public static func listListeningPorts(context: DeviceRequestContext) throws -> [SpacesDeviceListeningPort] {
        let response = try request(.init(command: .listListeningPorts), context: context)
        guard let result = response.listeningPorts else {
            throw SpacesDeviceClientError.requestRejected(message: response.message, code: response.errorCode)
        }
        return result.ports
    }

    #if canImport(Network) && canImport(Security)
        /// Opens a raw byte tunnel to a loopback port on the device's host.
        ///
        /// The device's candidate addresses are tried in the order the shared endpoint resolver prefers
        /// (the proven address first). Only a failure to reach an address moves on to the next; an
        /// answer from the daemon, including "nothing is listening there", ends the attempt.
        public static func openPortTunnel(remotePort: Int, context: DeviceRequestContext) async throws -> SpacesOpenedTunnel {
            let (certificateFingerprint, authToken) = try credentialsEnsuringLocalRecovery(context: context)
            guard let authToken else { throw SpacesTunnelError(code: .unauthorized, message: "\(context.device.name) is not paired anymore.") }
            let resolver = SpacesDeviceEndpointRegistry.resolver(for: context.device, certificateFingerprint: certificateFingerprint)
            var hosts = resolver.candidateHosts
            if let proven = resolver.currentCachedHost(), let index = hosts.firstIndex(of: proven) { hosts.insert(hosts.remove(at: index), at: 0) }
            var lastError = SpacesTunnelError(code: nil, message: "\(context.device.name) is unreachable.")
            for host in hosts {
                let endpoint = SpacesTunnelEndpoint(
                    host: host, port: resolver.port, certificateFingerprint: certificateFingerprint, authToken: authToken,
                    clientApp: context.clientApp)
                do {
                    return try await SpacesTunnelOpener.open(
                        .openPortTunnel(.init(port: remotePort)), endpoint: endpoint, connectTimeout: .seconds(5))
                } catch let error as SpacesTunnelError {
                    if error.code != nil { throw error }
                    lastError = error
                }
            }
            throw lastError
        }
    #endif
}
