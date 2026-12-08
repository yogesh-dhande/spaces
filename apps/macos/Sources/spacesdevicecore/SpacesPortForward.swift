#if canImport(Network)
    import Foundation

    /// Identity of a forward: one remote port on one paired device. A device has at most one forward per
    /// remote port, whatever local port it landed on.
    public struct SpacesPortForwardKey: Hashable, Sendable {
        public let deviceID: String
        public let remotePort: Int

        public init(deviceID: String, remotePort: Int) {
            self.deviceID = deviceID
            self.remotePort = remotePort
        }
    }

    /// An open forward as the Ports screens show it.
    public struct SpacesPortForward: Identifiable, Equatable, Sendable {
        public let key: SpacesPortForwardKey
        public let deviceName: String
        public let localPort: Int
        /// Open relayed connections; zero is "idle".
        public var connectionCount: Int

        public var id: SpacesPortForwardKey { key }
        /// Whether the forward sits on a different local port than the remote one, so opened URLs are rewritten.
        public var isMoved: Bool { localPort != key.remotePort }

        public init(key: SpacesPortForwardKey, deviceName: String, localPort: Int, connectionCount: Int = 0) {
            self.key = key
            self.deviceName = deviceName
            self.localPort = localPort
            self.connectionCount = connectionCount
        }

        /// The URL rewritten onto this forward's local port; unchanged when the forward is same-port.
        public func rewritten(_ url: URL) -> URL {
            guard isMoved, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
            components.port = localPort
            return components.url ?? url
        }
    }

    /// What holds a local port a forward needs.
    public enum SpacesLocalPortHolder: Equatable, Sendable {
        /// Another Spaces forward, named by the device and remote port it forwards.
        case forward(deviceName: String, remotePort: Int)
        /// A process on this device, described for the user (`node (spaces / main / web)`).
        case process(String)
        case unknown
    }

    /// A forward that could not bind its local port because something already holds it.
    public struct SpacesPortForwardClash: Equatable, Sendable {
        public let key: SpacesPortForwardKey
        public let deviceName: String
        public let localPort: Int
        public let holder: SpacesLocalPortHolder
        /// The next local port above `localPort` that is free, nil when none is within reach.
        public let suggestedLocalPort: Int?

        public init(key: SpacesPortForwardKey, deviceName: String, localPort: Int, holder: SpacesLocalPortHolder, suggestedLocalPort: Int?) {
            self.key = key
            self.deviceName = deviceName
            self.localPort = localPort
            self.holder = holder
            self.suggestedLocalPort = suggestedLocalPort
        }

        /// The sentence both clients show, with `thisDevice` as the viewing device's name ("this Mac").
        public func message(thisDevice: String) -> String {
            let blocked = "\(deviceName)'s \(key.remotePort) can't open here"
            switch holder {
            case .forward(let otherDevice, let otherPort):
                return "Port \(localPort) on \(thisDevice) already shows \(otherDevice)'s \(otherPort), so \(blocked)."
            case .process(let description): return "Port \(localPort) is already in use on \(thisDevice) by \(description), so \(blocked)."
            case .unknown: return "Port \(localPort) is already in use on \(thisDevice), so \(blocked)."
            }
        }
    }

    public enum SpacesPortForwardOutcome: Equatable, Sendable {
        case forwarded(SpacesPortForward)
        case nothingListening(deviceName: String, remotePort: Int)
        case localPortInUse(SpacesPortForwardClash)
        case failed(String)

        /// The sentence for a port nothing listens on.
        public static func nothingListeningMessage(deviceName: String, remotePort: Int) -> String {
            "Nothing is listening on port \(remotePort) on \(deviceName)."
        }
    }

    /// The part of a loopback forwarder the manager drives; a fake stands in for it in tests.
    public protocol SpacesPortForwarding: AnyObject, Sendable {
        var activeConnectionCount: Int { get }
        func start() async throws
        func stop()
    }

    extension SpacesLoopbackPortForwarder: SpacesPortForwarding {}
#endif
