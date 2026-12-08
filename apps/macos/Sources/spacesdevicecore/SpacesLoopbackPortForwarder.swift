#if canImport(Network)
    import Foundation
    import Network

    public enum SpacesLoopbackPortForwarderError: Error, Equatable {
        /// Another process (or another forward) already holds the loopback port.
        case localPortInUse(Int)
        case listenerFailed(String)
    }

    /// One same-port forward: a listener on this device's loopback `localPort` that relays every accepted
    /// connection to `remotePort` on a paired daemon's host, through a tunnel the injected dial opens.
    ///
    /// The forward binds the IPv4 and the IPv6 loopback address at the same port, so a browser that
    /// resolves `localhost` to either family reaches it, no other service on one family answers in its
    /// place, and a forward is never reachable from the network. If either bind fails the forward is
    /// "in use" and nothing stays bound. Each accepted connection dials its own tunnel, so one forward serves a browser's
    /// parallel connections and a dev server's websocket alike. A failed dial closes just that client
    /// connection and leaves the forward up: the port may start listening again on the host.
    public final class SpacesLoopbackPortForwarder: @unchecked Sendable {
        public typealias Dial = @Sendable (_ remotePort: Int) async throws -> SpacesOpenedTunnel

        public let localPort: Int
        public let remotePort: Int

        private let dial: Dial
        private let onConnectionCountChange: @Sendable (Int) -> Void
        private let queue = DispatchQueue(label: "spaces.loopback.forwarder")
        private let lock = NSLock()
        private var listeners: [NWListener] = []
        private var isStopped = false
        private var live: [UUID: [NWConnection]] = [:]

        /// - Parameter onConnectionCountChange: called with the number of open relayed connections after
        ///   each change, from an arbitrary queue.
        public init(localPort: Int, remotePort: Int, dial: @escaping Dial, onConnectionCountChange: @escaping @Sendable (Int) -> Void = { _ in }) {
            self.localPort = localPort
            self.remotePort = remotePort
            self.dial = dial
            self.onConnectionCountChange = onConnectionCountChange
        }

        public var activeConnectionCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return live.count
        }

        /// Binds the loopback listener. Throws `localPortInUse` when the port is taken.
        public func start() async throws {
            // The listeners below bind with address reuse, because Network.framework refuses to bind the
            // same port on the second loopback family without it. Reuse would also let them bind beside
            // another process's wildcard or single-family listener, so "in use" is decided here by a
            // plain bind probe on both families instead.
            guard SpacesLoopbackPortAvailability.isFree(localPort) else { throw SpacesLoopbackPortForwarderError.localPortInUse(localPort) }
            do {
                for host in [NWEndpoint.Host.ipv4(.loopback), NWEndpoint.Host.ipv6(.loopback)] {
                    try await startListener(try makeListener(host: host))
                }
            } catch {
                stop()
                throw error
            }
        }

        private func startListener(_ newListener: NWListener) async throws {
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    let resume = SpacesOneShotContinuation(continuation)
                    newListener.stateUpdateHandler = { state in
                        switch state {
                        case .ready: resume.resume(returning: ())
                        // A bind conflict surfaces as `.waiting` (Network.framework treats it as retryable) or
                        // as `.failed` with EADDRINUSE, depending on which socket holds the port; for a
                        // forward both are a final "in use".
                        case .waiting: resume.resume(throwing: SpacesLoopbackPortForwarderError.localPortInUse(self.localPort))
                        case .failed(let error):
                            if case .posix(.EADDRINUSE) = error {
                                resume.resume(throwing: SpacesLoopbackPortForwarderError.localPortInUse(self.localPort))
                            } else {
                                resume.resume(throwing: SpacesLoopbackPortForwarderError.listenerFailed(error.localizedDescription))
                            }
                        case .cancelled: resume.resume(throwing: SpacesNWConnectionIO.IOError.cancelled)
                        default: break
                        }
                    }
                    newListener.start(queue: queue)
                }
            } catch {
                newListener.cancel()
                throw error
            }
        }

        /// Closes the listener and every relayed connection.
        public func stop() {
            lock.lock()
            isStopped = true
            let currentListeners = listeners
            listeners = []
            let connections = live.values.flatMap { $0 }
            live.removeAll()
            lock.unlock()
            for listener in currentListeners { listener.cancel() }
            for connection in connections { connection.cancel() }
            onConnectionCountChange(0)
        }

        private func makeListener(host: NWEndpoint.Host) throws -> NWListener {
            guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: localPort)), localPort > 0 else {
                throw SpacesLoopbackPortForwarderError.listenerFailed("Invalid port \(localPort).")
            }
            let parameters = NWParameters.tcp
            // The endpoint constrains the listener to one loopback family; `on:` owns the fixed-port bind.
            // Accepted limitation: NWListener cannot bind a port that has TIME_WAIT sockets, even with
            // endpoint reuse. That happens only when this forwarder closed a relayed connection first, and it
            // clears in about 15 to 30 seconds. Until then a reopen reports "in use" and the clash flow
            // offers the next free port, which is why a BSD-socket listener is not worth its cost.
            parameters.allowLocalEndpointReuse = true
            parameters.requiredLocalEndpoint = .hostPort(host: host, port: .any)
            let newListener: NWListener
            do { newListener = try NWListener(using: parameters, on: nwPort) } catch {
                throw SpacesLoopbackPortForwarderError.listenerFailed(error.localizedDescription)
            }
            newListener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
            lock.lock()
            let stopped = isStopped
            if !stopped { listeners.append(newListener) }
            lock.unlock()
            if stopped { throw SpacesNWConnectionIO.IOError.cancelled }
            return newListener
        }

        private func accept(_ client: NWConnection) {
            let id = UUID()
            lock.lock()
            guard !isStopped else {
                lock.unlock()
                client.cancel()
                return
            }
            live[id] = [client]
            let count = live.count
            lock.unlock()
            onConnectionCountChange(count)
            client.start(queue: queue)
            Task { await self.relay(client, id: id) }
        }

        private func relay(_ client: NWConnection, id: UUID) async {
            let opened: SpacesOpenedTunnel
            do { opened = try await dial(remotePort) } catch {
                finish(id)
                return
            }
            guard attach(opened.connection, to: id, client: client) else {
                opened.connection.cancel()
                return
            }
            do { if !opened.residual.isEmpty { try await SpacesNWConnectionIO.send(opened.residual, on: client) } } catch {
                finish(id)
                return
            }
            SpacesConnectionRelay.splice(client, opened.connection) { [weak self] in self?.finish(id) }
        }

        /// Records the dialed tunnel beside its client; false when the forward stopped meanwhile.
        private func attach(_ tunnel: NWConnection, to id: UUID, client: NWConnection) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard live[id] != nil else { return false }
            live[id] = [client, tunnel]
            return true
        }

        private func finish(_ id: UUID) {
            lock.lock()
            let connections = live.removeValue(forKey: id)
            let count = live.count
            lock.unlock()
            guard let connections else { return }
            for connection in connections { connection.cancel() }
            onConnectionCountChange(count)
        }
    }
#endif
