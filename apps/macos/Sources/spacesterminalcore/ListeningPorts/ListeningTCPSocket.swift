import Foundation

/// A TCP socket in the LISTEN state that a client on the same machine can reach through loopback.
///
/// The process is nil when the daemon cannot inspect the owning process (another user's, or a root-owned
/// proxy): the socket still accepts connections, so it is listed, just unattributed.
public struct ListeningTCPSocket: Equatable, Sendable {
    public let port: Int
    public let processID: Int32?
    public let processName: String?

    public init(port: Int, processID: Int32?, processName: String?) {
        self.port = port
        self.processID = processID
        self.processName = processName
    }

    /// Whether a connection to `127.0.0.1` or `::1` reaches a listener bound to this local address.
    /// `address` is the 4 (IPv4) or 16 (IPv6) bytes in network order. Only the wildcard and the exact
    /// loopback address count: a listener bound to a LAN or other specific address does not accept a
    /// loopback connection, so forwarding it through the daemon's loopback dial would fail.
    public static func isLoopbackReachable(address: [UInt8]) -> Bool {
        switch address.count {
        case 4: return address.allSatisfy { $0 == 0 } || address == [127, 0, 0, 1]
        case 16: return address.allSatisfy { $0 == 0 } || (address.dropLast().allSatisfy { $0 == 0 } && address.last == 1)
        default: return false
        }
    }
}
