#if canImport(Network) && canImport(Security)
    import Foundation
    import Network
    import spacesterminalcore

    /// A daemon connection that has been handed over to a raw byte tunnel: the single `ok` response line
    /// has already been read off `connection`, and `residual` holds any bytes that arrived in the same
    /// read after that line's trailing newline (early service output the caller must forward to its own
    /// peer before it starts splicing).
    public struct SpacesOpenedTunnel: Sendable {
        public let connection: NWConnection
        public let residual: Data

        public init(connection: NWConnection, residual: Data) {
            self.connection = connection
            self.residual = residual
        }
    }

    /// A typed tunnel-open failure carrying the daemon's machine-readable error code (when present) so
    /// callers can tell "nothing is listening there" (`serviceNotRunning`) from every other failure.
    public struct SpacesTunnelError: Error, Equatable {
        public let code: SpacesDeviceErrorCode?
        public let message: String

        public init(code: SpacesDeviceErrorCode?, message: String) {
            self.code = code
            self.message = message
        }
    }

    /// Where and as whom a tunnel request is sent: one candidate address of a paired daemon, its pinned
    /// TLS identity, and the bearer token that authorizes the request.
    public struct SpacesTunnelEndpoint: Sendable, Equatable {
        public let host: String
        public let port: Int
        public let certificateFingerprint: String
        public let authToken: String
        public let clientApp: SpacesDeviceClientApp

        public init(host: String, port: Int, certificateFingerprint: String, authToken: String, clientApp: SpacesDeviceClientApp) {
            self.host = host
            self.port = port
            self.certificateFingerprint = certificateFingerprint
            self.authToken = authToken
            self.clientApp = clientApp
        }
    }

    /// Opens an authenticated raw-byte tunnel on a paired daemon: a pinned-TLS connection, one
    /// `openServiceTunnel` or `openPortTunnel` request, then the single `ok` response line, after which
    /// the connection carries raw bytes to the target.
    public enum SpacesTunnelOpener {
        public static let defaultConnectTimeout: Duration = .seconds(10)
        public static let defaultResponseTimeout: Duration = .seconds(10)

        public static func open(
            _ command: SpacesDeviceAPICommand, endpoint: SpacesTunnelEndpoint, connectTimeout: Duration = defaultConnectTimeout,
            responseTimeout: Duration = defaultResponseTimeout
        ) async throws -> SpacesOpenedTunnel {
            guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: endpoint.port)), endpoint.port > 0 else {
                throw SpacesTunnelError(code: .invalidArgument, message: "The device has an invalid Device API port.")
            }
            let parameters = SpacesPinnedTLSConnector.tlsParameters(certificateFingerprint: endpoint.certificateFingerprint)
            let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: nwPort, using: parameters)
            let queue = DispatchQueue(label: "spaces.device.tunnel")
            do {
                try await SpacesNWConnectionIO.withTimeout(connectTimeout) { try await SpacesNWConnectionIO.waitUntilReady(connection, queue: queue) }
                var line = try SpacesDeviceAPICodec.encodeRequest(
                    SpacesDeviceAPIRequest(command: command, authToken: endpoint.authToken, clientApp: endpoint.clientApp))
                line.append(0x0A)
                try await SpacesNWConnectionIO.send(line, on: connection)
                let (responseLine, residual) = try await SpacesNWConnectionIO.withTimeout(responseTimeout) {
                    try await SpacesNWConnectionIO.readLineWithResidual(from: connection)
                }
                let response = try SpacesDeviceAPICodec.decodeResponse(responseLine)
                guard response.ok else { throw SpacesTunnelError(code: response.errorCode, message: response.message) }
                return SpacesOpenedTunnel(connection: connection, residual: residual)
            } catch let error as SpacesTunnelError {
                connection.cancel()
                throw error
            } catch {
                connection.cancel()
                throw SpacesTunnelError(code: nil, message: "The connection to the device failed.")
            }
        }
    }
#endif
