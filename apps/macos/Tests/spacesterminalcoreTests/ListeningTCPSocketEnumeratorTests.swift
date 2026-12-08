import Foundation
import Testing

@testable import spacesterminalcore

#if canImport(Glibc)
    import Glibc
#endif

@Suite struct ListeningTCPSocketEnumeratorTests {
    @Test func testIPv4LoopbackListenerIsListedWithThisProcess() throws {
        let listener = try TestTCPListener(ipv4: "127.0.0.1")
        defer { listener.close() }
        #expect(entry(forPort: listener.port)?.processID == getpid())
    }

    @Test func testWildcardListenerIsListed() throws {
        let listener = try TestTCPListener(ipv4: "0.0.0.0")
        defer { listener.close() }
        #expect(entry(forPort: listener.port)?.processID == getpid())
    }

    @Test func testIPv6LoopbackListenerIsListedWithThisProcess() throws {
        let listener = try TestTCPListener(ipv6Loopback: ())
        defer { listener.close() }
        #expect(entry(forPort: listener.port)?.processID == getpid())
    }

    @Test func testListenerBoundToANonLoopbackAddressIsNotListed() throws {
        guard let lanAddress = Self.nonLoopbackIPv4Address() else { return }  // no non-loopback IPv4 address on this machine: nothing to assert
        let listener = try TestTCPListener(ipv4: lanAddress)
        defer { listener.close() }
        #expect(entry(forPort: listener.port) == nil, "A listener on \(lanAddress) does not accept loopback connections.")
    }

    @Test func testConnectedSocketIsNotListed() throws {
        let listener = try TestTCPListener(ipv4: "127.0.0.1")
        defer { listener.close() }
        let client = try listener.connectClient()
        defer { Self.closeDescriptor(client) }
        let ports = ListeningTCPSocketEnumerator.listeningSockets().filter { $0.processID == getpid() }.map(\.port)
        #expect(ports.filter { $0 == listener.port }.count == 1, "Only the listening socket counts, not the accepted or client side.")
    }

    @Test func testLoopbackReachabilityOfBoundAddresses() {
        #expect(ListeningTCPSocket.isLoopbackReachable(address: [127, 0, 0, 1]))
        #expect(ListeningTCPSocket.isLoopbackReachable(address: [0, 0, 0, 0]))
        #expect(ListeningTCPSocket.isLoopbackReachable(address: [UInt8](repeating: 0, count: 16)))
        #expect(ListeningTCPSocket.isLoopbackReachable(address: [UInt8](repeating: 0, count: 15) + [1]))
        #expect(!(ListeningTCPSocket.isLoopbackReachable(address: [192, 168, 1, 20])))
        #expect(!(ListeningTCPSocket.isLoopbackReachable(address: [127, 0, 0, 2])))
        #expect(!(ListeningTCPSocket.isLoopbackReachable(address: [0xFE, 0x80] + [UInt8](repeating: 0, count: 13) + [1])))
        #expect(!(ListeningTCPSocket.isLoopbackReachable(address: [1, 2, 3])))
    }

    @Test func testProcNetTCPListenersKeepOnlyListeningRowsWithNetworkOrderAddresses() {
        let tcp = """
              sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
               0: 0100007F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 11111 1 0000000000000000 100 0 0 10 0
               1: 0100007F:9C40 0100007F:1F90 01 00000000:00000000 00:00000000 00000000  1000        0 22222 1 0000000000000000 100 0 0 10 0
               2: 1401A8C0:0050 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 33333 1 0000000000000000 100 0 0 10 0
            """
        let listeners = ProcNetTCPTable.listeners(in: tcp)
        #expect(listeners.map(\.port) == [8080, 80])
        #expect(listeners.map(\.inode) == ["11111", "33333"])
        #expect(listeners.map(\.address) == [[127, 0, 0, 1], [192, 168, 1, 20]])
        #expect(listeners.map { ListeningTCPSocket.isLoopbackReachable(address: $0.address) } == [true, false])
    }

    @Test func testProcNetTCP6ListenersDecodeLoopbackAndWildcard() {
        let tcp6 = """
              sl  local_address                         remote_address                        st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
               0: 00000000000000000000000001000000:0BB8 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 44444 1 0000000000000000 100 0 0 10 0
               1: 00000000000000000000000000000000:1F90 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 55555 1 0000000000000000 100 0 0 10 0
               2: 000080FE00000000FF0F5E3A08F9AF11:1F91 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 66666 1 0000000000000000 100 0 0 10 0
            """
        let listeners = ProcNetTCPTable.listeners(in: tcp6)
        #expect(listeners.map(\.port) == [3000, 8080, 8081])
        #expect(listeners.map { ListeningTCPSocket.isLoopbackReachable(address: $0.address) } == [true, true, false])
    }

    @Test func testAListeningInodeNoReadableProcessOwnsStaysListedWithoutAProcess() {
        let sockets = ProcNetTCPTable.sockets(
            portsByInode: ["11111": 8080, "22222": 5432], owners: [ProcNetTCPTable.SocketOwner(inode: "11111", processID: 700, processName: "node")])
        #expect(
            sockets == [
                ListeningTCPSocket(port: 8080, processID: 700, processName: "node"), ListeningTCPSocket(port: 5432, processID: nil, processName: nil),
            ])
    }

    @Test func testKernelListenerSetIncludesAListenerOnThisMachine() throws {
        #if os(macOS)
            let listener = try TestTCPListener(ipv4: "127.0.0.1")
            defer { listener.close() }
            #expect(ListeningTCPSocketEnumerator.darwinKernelListenerPorts(includeBoundNotListening: false).contains(listener.port))
            let v6 = try TestTCPListener(ipv6Loopback: ())
            defer { v6.close() }
            #expect(ListeningTCPSocketEnumerator.darwinKernelListenerPorts(includeBoundNotListening: false).contains(v6.port))
        #endif
    }

    private func entry(forPort port: Int) -> ListeningTCPSocket? { ListeningTCPSocketEnumerator.listeningSockets().first { $0.port == port } }

    private static func closeDescriptor(_ descriptor: Int32) {
        #if canImport(Glibc)
            _ = Glibc.close(descriptor)
        #else
            _ = Darwin.close(descriptor)
        #endif
    }

    private static func nonLoopbackIPv4Address() -> String? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard flags & Int32(IFF_UP) != 0, flags & Int32(IFF_LOOPBACK) == 0, let address = current.pointee.ifa_addr,
                address.pointee.sa_family == sa_family_t(AF_INET)
            else { continue }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var inAddress = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            guard inet_ntop(AF_INET, &inAddress, &buffer, socklen_t(buffer.count)) != nil else { continue }
            return String(cString: buffer)
        }
        return nil
    }
}

/// A real listening TCP socket on an ephemeral port, owned by the test process.
private final class TestTCPListener {
    private(set) var descriptor: Int32
    let port: Int

    init(ipv4 address: String) throws {
        let fd = socket(AF_INET, Self.streamType, 0)
        descriptor = fd
        var local = sockaddr_in()
        local.sin_family = sa_family_t(AF_INET)
        #if canImport(Darwin)
            local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        guard inet_pton(AF_INET, address, &local.sin_addr) == 1 else { throw Self.failure("inet_pton") }
        port = try withUnsafePointer(to: &local) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try Self.bindAndListen(fd, $0, MemoryLayout<sockaddr_in>.size) }
        }
    }

    init(ipv6Loopback: Void) throws {
        let fd = socket(AF_INET6, Self.streamType, 0)
        descriptor = fd
        var local = sockaddr_in6()
        local.sin6_family = sa_family_t(AF_INET6)
        #if canImport(Darwin)
            local.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        #endif
        local.sin6_addr = in6addr_loopback
        port = try withUnsafePointer(to: &local) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try Self.bindAndListen(fd, $0, MemoryLayout<sockaddr_in6>.size) }
        }
    }

    func connectClient() throws -> Int32 {
        let client = socket(AF_INET, Self.streamType, 0)
        var remote = sockaddr_in()
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = UInt16(port).bigEndian
        remote.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        let result = withUnsafePointer(to: &remote) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else { throw Self.failure("connect") }
        return client
    }

    func close() {
        guard descriptor >= 0 else { return }
        #if canImport(Glibc)
            _ = Glibc.close(descriptor)
        #else
            _ = Darwin.close(descriptor)
        #endif
        descriptor = -1
    }

    private static var streamType: Int32 {
        #if canImport(Glibc)
            return Int32(SOCK_STREAM.rawValue)
        #else
            return SOCK_STREAM
        #endif
    }

    private static func failure(_ call: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "\(call) failed"])
    }

    private static func bindAndListen(_ descriptor: Int32, _ address: UnsafePointer<sockaddr>, _ length: Int) throws -> Int {
        guard bind(descriptor, address, socklen_t(length)) == 0, listen(descriptor, 4) == 0 else { throw failure("bind/listen") }
        var bound = sockaddr_storage()
        var boundLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let named = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &boundLength) }
        }
        guard named == 0 else { throw failure("getsockname") }
        return withUnsafePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { Int(UInt16(bigEndian: $0.pointee.sin_port)) }
        }
    }
}
