import Foundation

/// Lists the TCP sockets in the LISTEN state that are reachable through loopback, with the process
/// holding each.
///
/// macOS walks every process's descriptors through libproc; Linux joins `/proc/net/tcp{,6}` with the
/// `socket:[inode]` descriptor links under `/proc/<pid>/fd`. Both see only processes the caller may
/// inspect: the daemon runs as the user, so another user's listeners are absent. There is no fallback
/// to `lsof` or `ss`. A port can appear more than once (an IPv4 and an IPv6 socket, or several processes
/// sharing one with `SO_REUSEPORT`); deduplication is the caller's job.
public enum ListeningTCPSocketEnumerator {
    public static func listeningSockets() -> [ListeningTCPSocket] {
        #if os(macOS)
            return darwinListeningSockets(includeBoundNotListening: false)
        #elseif os(Linux)
            return linuxListeningSockets()
        #else
            return []
        #endif
    }

    /// A process holding `port` through a listening socket or, on macOS, one that is bound but not yet
    /// listening (another profile's port placeholder is such a socket; Linux does not list it in
    /// `/proc/net/tcp`). Names the process in the notice a workspace start raises for a held port.
    public static func holder(ofPort port: Int) -> ListeningTCPSocket? {
        guard (1...Int(UInt16.max)).contains(port) else { return nil }
        #if os(macOS)
            return darwinListeningSockets(includeBoundNotListening: true).first { $0.port == port }
        #elseif os(Linux)
            return linuxListeningSockets().first { $0.port == port }
        #else
            return nil
        #endif
    }
}
