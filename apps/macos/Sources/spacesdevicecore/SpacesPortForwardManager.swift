#if canImport(Network)
    import Foundation
    import Observation

    /// Owns the open forwards of one app: this device's loopback ports that show a paired device's
    /// loopback ports. One forward per (device, remote port); a second request for the same pair reuses it.
    ///
    /// A forward is created only when the device actually has a listener on the port, so a link to a
    /// dead port reports "nothing is listening" instead of opening a page that cannot load. Lifetimes
    /// are the caller's policy: the Mac stops a device's forwards when it disconnects, the iPhone stops
    /// all of them when the app leaves the foreground.
    @MainActor @Observable public final class SpacesPortForwardManager {
        public typealias ForwarderFactory =
            @Sendable (_ key: SpacesPortForwardKey, _ localPort: Int, _ onConnectionCount: @escaping @Sendable (Int) -> Void) ->
            any SpacesPortForwarding

        /// Open forwards, ordered by local port.
        public private(set) var forwards: [SpacesPortForward] = []

        @ObservationIgnored private var running: [SpacesPortForwardKey: any SpacesPortForwarding] = [:]
        /// A creation in flight. Stopping invalidates the token, so a creation that finishes afterwards
        /// cancels its listener instead of registering and occupying the port.
        private final class CreationToken { var isInvalidated = false }
        private struct Creation {
            let token: CreationToken
            let task: Task<SpacesPortForwardOutcome, Never>
        }
        /// Local ports claimed by creations in flight, so two creations for different devices cannot both
        /// pass the availability check and then both bind the same port. Released when the creation ends,
        /// whether it became a forward, failed, or was invalidated.
        @ObservationIgnored private var reservedPorts: [Int: (key: SpacesPortForwardKey, deviceName: String)] = [:]
        @ObservationIgnored private var creations: [SpacesPortForwardKey: Creation] = [:]
        @ObservationIgnored private let listListeningPorts: @Sendable (String) async throws -> [SpacesDeviceListeningPort]
        @ObservationIgnored private let makeForwarder: ForwarderFactory
        @ObservationIgnored private let isLocalPortFree: @Sendable (Int) -> Bool
        @ObservationIgnored private let describeLocalProcess: @Sendable (Int) async -> String?

        /// How many local ports above a clashing one are tried when suggesting a free one.
        static let suggestionSearchWidth = 50
        static let stoppedMessage = "The forward was stopped before it opened."

        /// - Parameters:
        ///   - listListeningPorts: the listening ports on a paired device.
        ///   - makeForwarder: builds the forwarder that binds `localPort` and relays to the key's remote port.
        ///   - isLocalPortFree: whether nothing on this device holds the loopback port.
        ///   - describeLocalProcess: names the process holding a local port, nil when unknown. The Mac
        ///     reads it from its own daemon; the iPhone cannot see other apps' sockets.
        public init(
            listListeningPorts: @escaping @Sendable (String) async throws -> [SpacesDeviceListeningPort], makeForwarder: @escaping ForwarderFactory,
            isLocalPortFree: @escaping @Sendable (Int) -> Bool = { SpacesLoopbackPortAvailability.isFree($0) },
            describeLocalProcess: @escaping @Sendable (Int) async -> String? = { _ in nil }
        ) {
            self.listListeningPorts = listListeningPorts
            self.makeForwarder = makeForwarder
            self.isLocalPortFree = isLocalPortFree
            self.describeLocalProcess = describeLocalProcess
        }

        public func forward(for key: SpacesPortForwardKey) -> SpacesPortForward? { forwards.first { $0.key == key } }

        /// Forwards `key`'s remote port to the same local port, or to `localPort` when the caller picked
        /// one. An existing forward is reused when it already sits where the caller wants it.
        public func forward(key: SpacesPortForwardKey, deviceName: String, localPort: Int? = nil) async -> SpacesPortForwardOutcome {
            if let existing = forward(for: key), localPort == nil || localPort == existing.localPort { return .forwarded(existing) }
            if let pending = creations[key] { return await pending.task.value }
            let token = CreationToken()
            let task = Task { await create(key: key, deviceName: deviceName, localPort: localPort ?? key.remotePort, token: token) }
            creations[key] = Creation(token: token, task: task)
            let outcome = await task.value
            if creations[key]?.token === token { creations[key] = nil }
            return outcome
        }

        /// Stops the forward for `key` and abandons a creation of it still in flight.
        public func stop(_ key: SpacesPortForwardKey) {
            creations[key]?.token.isInvalidated = true
            removeForward(key)
        }

        public func stopAll() {
            for creation in creations.values { creation.token.isInvalidated = true }
            for forward in forwards { removeForward(forward.key) }
        }

        public func stopForwards(ofDevice deviceID: String) { stopForwards(matching: { $0 == deviceID }) }

        /// Stops the forwards of every device not in `deviceIDs` (disconnected or unpaired).
        public func stopForwards(exceptDevices deviceIDs: Set<String>) { stopForwards(matching: { !deviceIDs.contains($0) }) }

        private func stopForwards(matching deviceID: (String) -> Bool) {
            for (key, creation) in creations where deviceID(key.deviceID) { creation.token.isInvalidated = true }
            for forward in forwards where deviceID(forward.key.deviceID) { removeForward(forward.key) }
        }

        private func removeForward(_ key: SpacesPortForwardKey) {
            running.removeValue(forKey: key)?.stop()
            forwards.removeAll { $0.key == key }
        }

        private func create(key: SpacesPortForwardKey, deviceName: String, localPort: Int, token: CreationToken) async -> SpacesPortForwardOutcome {
            do {
                let ports = try await listListeningPorts(key.deviceID)
                guard ports.contains(where: { $0.port == key.remotePort }) else {
                    return .nothingListening(deviceName: deviceName, remotePort: key.remotePort)
                }
            } catch { return .failed(error.localizedDescription) }
            if token.isInvalidated { return .failed(Self.stoppedMessage) }

            if let holder = forwards.first(where: { $0.localPort == localPort && $0.key != key }) {
                return await clash(
                    key: key, deviceName: deviceName, localPort: localPort,
                    holder: .forward(deviceName: holder.deviceName, remotePort: holder.key.remotePort))
            }
            // No suspension point between this check and the reservation, so exactly one creation wins.
            if let pending = reservedPorts[localPort], pending.key != key {
                return await clash(
                    key: key, deviceName: deviceName, localPort: localPort,
                    holder: .forward(deviceName: pending.deviceName, remotePort: pending.key.remotePort))
            }
            reservedPorts[localPort] = (key, deviceName)
            defer { if reservedPorts[localPort]?.key == key { reservedPorts[localPort] = nil } }
            let forwarder = makeForwarder(key, localPort) { [weak self] count in Task { @MainActor in self?.setConnectionCount(count, for: key) } }
            do { try await forwarder.start() } catch let error as SpacesLoopbackPortForwarderError {
                switch error {
                case .localPortInUse: return await clash(key: key, deviceName: deviceName, localPort: localPort, holder: nil)
                case .listenerFailed(let message): return .failed(message)
                }
            } catch { return .failed(error.localizedDescription) }

            if token.isInvalidated {
                forwarder.stop()
                return .failed(Self.stoppedMessage)
            }
            // A move replaces the old forward only now that the new one is bound, so a clash on the
            // new port leaves the working one in place.
            removeForward(key)
            running[key] = forwarder
            let forward = SpacesPortForward(key: key, deviceName: deviceName, localPort: localPort)
            forwards.append(forward)
            forwards.sort { $0.localPort < $1.localPort }
            return .forwarded(forward)
        }

        private func clash(key: SpacesPortForwardKey, deviceName: String, localPort: Int, holder: SpacesLocalPortHolder?) async
            -> SpacesPortForwardOutcome
        {
            let resolved: SpacesLocalPortHolder
            if let holder {
                resolved = holder
            } else if let process = await describeLocalProcess(localPort) {
                resolved = .process(process)
            } else {
                resolved = .unknown
            }
            return .localPortInUse(
                SpacesPortForwardClash(
                    key: key, deviceName: deviceName, localPort: localPort, holder: resolved, suggestedLocalPort: nextFreeLocalPort(after: localPort))
            )
        }

        /// The next local port above `port` that neither another forward nor any process holds.
        func nextFreeLocalPort(after port: Int) -> Int? {
            let upper = min(port + Self.suggestionSearchWidth, 65_535)
            guard port < upper else { return nil }
            let taken = Set(forwards.map(\.localPort)).union(reservedPorts.keys)
            return ((port + 1)...upper).first { !taken.contains($0) && isLocalPortFree($0) }
        }

        private func setConnectionCount(_ count: Int, for key: SpacesPortForwardKey) {
            guard let index = forwards.firstIndex(where: { $0.key == key }), forwards[index].connectionCount != count else { return }
            forwards[index].connectionCount = count
        }
    }
#endif
