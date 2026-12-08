import Darwin
import Foundation
import Network
import Testing

@testable import spacesdevicecore

/// The forwarder against real loopback sockets, with the daemon tunnel replaced by a dial that connects
/// to a local echo service: what is under test is the listener, the relay and the connection count.
@Suite(.serialized) struct SpacesLoopbackPortForwarderTests {
    /// A TCP service that answers every byte string with `reply(bytes)`.
    private final class EchoService: @unchecked Sendable {
        let listener: NWListener
        let port: Int

        init(reply: @escaping @Sendable (Data) -> Data = { $0 }) async throws {
            let queue = DispatchQueue(label: "test.echo")
            let listener = try NWListener(using: .tcp, on: .any)
            listener.newConnectionHandler = { connection in
                connection.start(queue: queue)
                Self.serve(connection, reply: reply)
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let once = OnceBox(continuation)
                listener.stateUpdateHandler = { state in if case .ready = state { once.fire() } }
                listener.start(queue: queue)
            }
            self.listener = listener
            port = Int(listener.port!.rawValue)
        }

        private static func serve(_ connection: NWConnection, reply: @escaping @Sendable (Data) -> Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { content, _, isComplete, error in
                if let content, !content.isEmpty { connection.send(content: reply(content), completion: .contentProcessed { _ in }) }
                if error == nil, !isComplete { serve(connection, reply: reply) } else { connection.cancel() }
            }
        }

        func stop() { listener.cancel() }
    }

    private final class OnceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
        func fire() {
            lock.lock()
            let continuation = continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume()
        }
    }

    /// A free loopback port, found by binding port 0 and reading back what the kernel chose.
    private static func freePort() -> Int {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) } }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    private static func dial(to servicePort: Int) -> SpacesLoopbackPortForwarder.Dial {
        { _ in
            let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(servicePort))!, using: .tcp)
            try await SpacesNWConnectionIO.withTimeout(.seconds(5)) {
                try await SpacesNWConnectionIO.waitUntilReady(connection, queue: DispatchQueue(label: "test.dial"))
            }
            return SpacesOpenedTunnel(connection: connection, residual: Data())
        }
    }

    private static func connect(toLocalPort port: Int) async throws -> NWConnection {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port))!, using: .tcp)
        try await SpacesNWConnectionIO.withTimeout(.seconds(5)) {
            try await SpacesNWConnectionIO.waitUntilReady(connection, queue: DispatchQueue(label: "test.client"))
        }
        return connection
    }

    private static func eventually(_ condition: @escaping () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    @Test func relaysBytesBothWaysThroughTheDialedTunnel() async throws {
        let service = try await EchoService { Data("echo:".utf8) + $0 }
        defer { service.stop() }
        let localPort = Self.freePort()
        let forwarder = SpacesLoopbackPortForwarder(localPort: localPort, remotePort: 4321, dial: Self.dial(to: service.port))
        try await forwarder.start()
        defer { forwarder.stop() }

        let client = try await Self.connect(toLocalPort: localPort)
        defer { client.cancel() }
        try await SpacesNWConnectionIO.send(Data("hello".utf8), on: client)
        let reply = try await SpacesNWConnectionIO.withTimeout(.seconds(5)) { try await SpacesNWConnectionIO.receiveChunk(from: client) }
        #expect(String(decoding: reply.data, as: UTF8.self) == "echo:hello")
    }

    @Test func dialsTheRemotePortForEveryAcceptedConnection() async throws {
        let service = try await EchoService()
        defer { service.stop() }
        let requested = LockedValue<[Int]>([])
        let inner = Self.dial(to: service.port)
        let localPort = Self.freePort()
        let forwarder = SpacesLoopbackPortForwarder(
            localPort: localPort, remotePort: 4321,
            dial: { port in
                requested.mutate { $0.append(port) }
                return try await inner(port)
            })
        try await forwarder.start()
        defer { forwarder.stop() }

        let first = try await Self.connect(toLocalPort: localPort)
        let second = try await Self.connect(toLocalPort: localPort)
        defer {
            first.cancel()
            second.cancel()
        }
        try await SpacesNWConnectionIO.send(Data("a".utf8), on: first)
        try await SpacesNWConnectionIO.send(Data("b".utf8), on: second)
        #expect(await Self.eventually { requested.value == [4321, 4321] })
    }

    @Test func countsOpenConnectionsAndReturnsToIdle() async throws {
        let service = try await EchoService()
        defer { service.stop() }
        let counts = LockedValue<[Int]>([])
        let localPort = Self.freePort()
        let forwarder = SpacesLoopbackPortForwarder(
            localPort: localPort, remotePort: 4321, dial: Self.dial(to: service.port),
            onConnectionCountChange: { count in counts.mutate { $0.append(count) } })
        try await forwarder.start()
        defer { forwarder.stop() }

        let client = try await Self.connect(toLocalPort: localPort)
        try await SpacesNWConnectionIO.send(Data("x".utf8), on: client)
        #expect(await Self.eventually { forwarder.activeConnectionCount == 1 })
        client.cancel()
        #expect(await Self.eventually { forwarder.activeConnectionCount == 0 })
        #expect(counts.value.contains(1))
        #expect(counts.value.last == 0)
    }

    @Test func aFailedDialClosesTheClientButKeepsTheForwardUp() async throws {
        let localPort = Self.freePort()
        let attempts = LockedValue(0)
        let forwarder = SpacesLoopbackPortForwarder(
            localPort: localPort, remotePort: 4321,
            dial: { _ in
                attempts.mutate { $0 += 1 }
                throw SpacesTunnelError(code: .serviceNotRunning, message: "Nothing is listening on port 4321.")
            })
        try await forwarder.start()
        defer { forwarder.stop() }

        let client = try await Self.connect(toLocalPort: localPort)
        defer { client.cancel() }
        let closed = try await SpacesNWConnectionIO.withTimeout(.seconds(5)) {
            do { return try await SpacesNWConnectionIO.receiveChunk(from: client).isComplete } catch { return true }
        }
        #expect(closed)
        #expect(attempts.value == 1)
        #expect(await Self.eventually { forwarder.activeConnectionCount == 0 })
        let again = try await Self.connect(toLocalPort: localPort)
        again.cancel()
    }

    @Test func reportsAPortHeldByAnotherForwarderAsInUse() async throws {
        let localPort = Self.freePort()
        let first = SpacesLoopbackPortForwarder(
            localPort: localPort, remotePort: 1, dial: { _ in throw SpacesTunnelError(code: nil, message: "unused") })
        try await first.start()
        defer { first.stop() }

        let second = SpacesLoopbackPortForwarder(
            localPort: localPort, remotePort: 2, dial: { _ in throw SpacesTunnelError(code: nil, message: "unused") })
        await #expect(throws: SpacesLoopbackPortForwarderError.localPortInUse(localPort)) { try await second.start() }
    }

    @Test func reportsAPortHeldByAWildcardListenerAsInUse() async throws {
        let holder = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(holder) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_ANY
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(holder, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        _ = listen(holder, 1)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(holder, $0, &length) } }
        let port = Int(UInt16(bigEndian: address.sin_port))

        let forwarder = SpacesLoopbackPortForwarder(
            localPort: port, remotePort: 1, dial: { _ in throw SpacesTunnelError(code: nil, message: "unused") })
        await #expect(throws: SpacesLoopbackPortForwarderError.localPortInUse(port)) { try await forwarder.start() }
        #expect(!SpacesLoopbackPortAvailability.isFree(port))
    }

    /// Binds `::1` only, standing in for a Node dev server that listens on the IPv6 loopback alone.
    private static func holdIPv6Loopback(port: Int = 0) -> (descriptor: Int32, port: Int) {
        let descriptor = socket(AF_INET6, SOCK_STREAM, 0)
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = UInt16(port).bigEndian
        address.sin6_addr = in6addr_loopback
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        _ = listen(descriptor, 1)
        var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) } }
        return (descriptor, Int(UInt16(bigEndian: address.sin6_port)))
    }

    @Test func aPortHeldOnTheIPv6LoopbackOnlyIsInUseAndNothingStaysBound() async throws {
        let holder = Self.holdIPv6Loopback()
        defer { close(holder.descriptor) }

        let forwarder = SpacesLoopbackPortForwarder(
            localPort: holder.port, remotePort: 1, dial: { _ in throw SpacesTunnelError(code: nil, message: "unused") })
        await #expect(throws: SpacesLoopbackPortForwarderError.localPortInUse(holder.port)) { try await forwarder.start() }
        #expect(!SpacesLoopbackPortAvailability.isFree(holder.port))
        // The IPv4 side the failed forward may have bound is released again.
        close(holder.descriptor)
        #expect(await Self.eventually { SpacesLoopbackPortAvailability.isFree(holder.port) })
    }

    @Test func relaysConnectionsMadeThroughTheIPv6Loopback() async throws {
        let service = try await EchoService { Data("echo:".utf8) + $0 }
        defer { service.stop() }
        let localPort = Self.freePort()
        let forwarder = SpacesLoopbackPortForwarder(localPort: localPort, remotePort: 4321, dial: Self.dial(to: service.port))
        try await forwarder.start()
        defer { forwarder.stop() }

        let client = NWConnection(host: "::1", port: NWEndpoint.Port(rawValue: UInt16(localPort))!, using: .tcp)
        try await SpacesNWConnectionIO.withTimeout(.seconds(5)) {
            try await SpacesNWConnectionIO.waitUntilReady(client, queue: DispatchQueue(label: "test.client6"))
        }
        defer { client.cancel() }
        try await SpacesNWConnectionIO.send(Data("hi".utf8), on: client)
        let reply = try await SpacesNWConnectionIO.withTimeout(.seconds(5)) { try await SpacesNWConnectionIO.receiveChunk(from: client) }
        #expect(String(decoding: reply.data, as: UTF8.self) == "echo:hi")
    }

    /// The server side closes first, which leaves the port's connection in TIME_WAIT. The port has no
    /// listener, so the probe reports it free. (Network.framework's own listener cannot bind over
    /// TIME_WAIT even with endpoint reuse, so the forwarder is not asserted here.)
    @Test func aPortLeftInTimeWaitAfterACleanCloseIsFree() {
        let server = socket(AF_INET, SOCK_STREAM, 0)
        var reuse: Int32 = 1
        setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        _ = listen(server, 1)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(server, $0, &length) } }
        let port = Int(UInt16(bigEndian: address.sin_port))

        let client = socket(AF_INET, SOCK_STREAM, 0)
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        let accepted = accept(server, nil, nil)
        close(accepted)  // active close on the server side: TIME_WAIT on `port`
        close(client)
        close(server)

        #expect(SpacesLoopbackPortAvailability.isFree(port))
    }

    @Test func stopReleasesThePortAndClosesRelayedConnections() async throws {
        let service = try await EchoService()
        defer { service.stop() }
        let localPort = Self.freePort()
        let forwarder = SpacesLoopbackPortForwarder(localPort: localPort, remotePort: 4321, dial: Self.dial(to: service.port))
        try await forwarder.start()
        let client = try await Self.connect(toLocalPort: localPort)
        defer { client.cancel() }
        try await SpacesNWConnectionIO.send(Data("x".utf8), on: client)
        #expect(await Self.eventually { forwarder.activeConnectionCount == 1 })

        forwarder.stop()
        #expect(forwarder.activeConnectionCount == 0)
        #expect(await Self.eventually { SpacesLoopbackPortAvailability.isFree(localPort) })
    }
}

final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
    func mutate(_ body: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&stored)
    }
}
