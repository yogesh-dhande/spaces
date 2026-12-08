#if canImport(Network)
    import Darwin
    import Foundation

    /// Whether a loopback TCP port can be bound right now.
    public enum SpacesLoopbackPortAvailability {
        /// Free when binding the port fails on none of the wildcard and loopback addresses of both
        /// families. The probe sockets set `SO_REUSEADDR` and never `SO_REUSEPORT`:
        ///
        /// - With `SO_REUSEADDR`, a port whose only leftovers are `TIME_WAIT` connections (a forward just
        ///   stopped, a server just closed) counts as free, so stopping and reopening a forward does not
        ///   report a clash. Only an active listener counts as taken.
        /// - Without `SO_REUSEPORT`, a socket that bound with it still makes the probe fail.
        /// - `SO_REUSEADDR` lets a wildcard bind succeed beside a listener on a specific address and the
        ///   reverse, so wildcard and loopback are probed separately: a holder of either is found.
        ///
        /// The sockets are closed before returning, so nothing is held afterwards.
        public static func isFree(_ port: Int) -> Bool {
            guard let port = UInt16(exactly: port), port > 0 else { return false }
            for ipv6 in [false, true] { for loopback in [false, true] where bindFails(port: port, ipv6: ipv6, loopback: loopback) { return false } }
            return true
        }

        /// True only for `EADDRINUSE`: an address the machine cannot bind at all (IPv6 disabled) says
        /// nothing about the port.
        private static func bindFails(port: UInt16, ipv6: Bool, loopback: Bool) -> Bool {
            let descriptor = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
            guard descriptor >= 0 else { return false }
            defer { close(descriptor) }
            var reuseAddress: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuseAddress, socklen_t(MemoryLayout<Int32>.size))
            let result: Int32
            if ipv6 {
                // The IPv4 probes cover IPv4, so this socket must not also claim the v4-mapped space.
                var v6Only: Int32 = 1
                setsockopt(descriptor, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size))
                var address = sockaddr_in6()
                address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                address.sin6_family = sa_family_t(AF_INET6)
                address.sin6_port = port.bigEndian
                address.sin6_addr = loopback ? in6addr_loopback : in6addr_any
                result = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
                }
            } else {
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = port.bigEndian
                address.sin_addr.s_addr = (loopback ? in_addr_t(INADDR_LOOPBACK) : in_addr_t(INADDR_ANY)).bigEndian
                result = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                }
            }
            return result != 0 && errno == EADDRINUSE
        }
    }
#endif
