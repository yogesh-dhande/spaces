import Dispatch
import Foundation
import spacesdevicecore
import spacesruntimecore
import spacessessionindex
import spacesterminalcore
import workspacecore

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif
#if canImport(Network)
    import Network
#endif
#if canImport(OpenSSL)
    import OpenSSL
#endif
#if canImport(Security)
    @preconcurrency import Security
#endif

/// A pairing store also holds each phone's push registration, so a server cannot be built without push
/// support: the registration lives and dies with the pairing record.
protocol SpacesDevicePairingStoreProtocol: SpacesDevicePushRegistrationStore {
    func issueToken(for clientApp: SpacesDeviceClientApp, presentedToken: String?) throws -> String
    func listDevices() throws -> [SpacesDevicePairedClient]
    func revoke(installationID: String) throws
    func removeAll() throws
    func authorize(clientApp: SpacesDeviceClientApp?, authToken: String?) throws
    func validate(clientApp: SpacesDeviceClientApp) throws
}

extension SpacesDevicePairingStore: SpacesDevicePairingStoreProtocol {}

/// Performance-logging attributes describing a terminal state-stream relay payload.
/// Shared by the Linux and Network device-API server relay paths.
private func deviceAPIStreamRelayAttributes(for data: Data) -> [String: String] {
    var attributes: [String: String] = [
        "payload_bytes": String(data.count), "payload_count": String(data.split(separator: 0x0A, omittingEmptySubsequences: true).count),
    ]
    guard let firstLine = data.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: true).first,
        let payload = try? GhosttyRemoteSessionStateCodec.decodeLine(Data(firstLine))
    else {
        attributes["render_update"] = "unknown"
        return attributes
    }
    attributes["reason"] = payload.reason
    attributes["render_update"] = payload.renderUpdate == nil ? "0" : "1"
    attributes["render_update_bytes"] = String(payload.renderUpdate?.count ?? 0)
    if let update = payload.decodedRenderUpdate {
        attributes["frame_kind"] = update.frameKindMetricValue
        attributes["operation_count"] = String(update.operationCount)
        attributes["changed_cell_count"] = String(update.changedCellCount)
        attributes["scroll_operation_count"] = String(update.scrollOperationCount)
        attributes["base_revision"] = update.baseRevision.map(String.init) ?? "nil"
        attributes["full_frame_fallback_reason"] = update.fallbackReason ?? "none"
    }
    attributes["target_revision"] = payload.screenStateRevision.map(String.init) ?? "nil"
    return attributes
}

extension SpacesDeviceAPICommand {
    /// `.ping` is the corroboration probe a pane sends after a keystroke's control request missed its
    /// deadline, to ask whether the link is alive before it tears a stream down and shows the
    /// connection-lost banner (`DeviceTerminalSessionStateModel.startLinkCorroborationProbe`). Both
    /// transports answer it without ever entering the shared `spaces.device.api` queue, because the
    /// daemon busy enough to make a keystroke late is exactly the daemon whose shared queue has a backlog
    /// of inline work (`.overview` is a SQLite read plus a per-session filesystem walk, polled several
    /// times a second) — a probe that queues behind that backlog measures the backlog, not the link, and
    /// fails precisely when it is most needed. This is a connection-handling special case, decided before
    /// either transport's dispatch chain is consulted, so it stays here rather than joining
    /// `SpacesDeviceAPICommandDescriptor`: `.ping` never actually reaches `descriptor.lane`.
    fileprivate var isPingCommand: Bool {
        if case .ping = self { return true }
        return false
    }
}

/// Per-session serial lanes for the engine-blocking terminal commands (whose descriptor lane is
/// `.terminalControl`; see `SpacesDeviceAPICommandDescriptor`).
///
/// One session's controls stay ordered among themselves — the client's input sequencer builds its
/// delivery guarantees on top of that order — while different sessions stop serializing behind each
/// other's engine round trips and grid-sized `.state` exports. That cross-session serialization was the
/// entire cost of the single shared control queue it replaces: each queued item can hold a lane for the
/// client's full 5s control deadline, so with N busy sessions a keystroke waited behind up to N other
/// sessions' work, which is why the freeze showed up at roughly five streaming agents and not at one.
///
/// A lane exists only while requests are outstanding on it: it is retained on enqueue and released on
/// completion, and dropped once the count reaches zero. That needs no session-teardown hook and no
/// sweeper — a session that ends without the daemon being told, which is the common case, still leaves
/// nothing behind — and it cannot lose ordering, because a lane is dropped only when there is nothing
/// left to order against, so the next request for that session opens a fresh lane with an empty history.
///
/// What a lane isolates is the Device API's dispatch stage, and only that. Every lane still converges on
/// the process-wide `TerminalEngineActor` (`SpacesdMain`'s `.state` export, `GhosttyEmbeddedSessionHost`'s
/// control sockets), so one session's grid export can still hold another session's request once it is
/// inside the engine. That is a separate, pre-existing property of the engine, tracked by issue #563, and
/// removing the API-layer serialization is worth its own fix regardless: it is what the before/after
/// lane-wait numbers and the ping test that goes red on the unfixed daemon measure.
final class TerminalControlLaneRegistry: @unchecked Sendable {
    /// Where the session-less review-comment upsert/delete mutations run. They deliberately share this
    /// lane while `reviewCommentQueue` serializes them with a send; a send itself carries its target
    /// session id and therefore uses that session's lane.
    private static let unkeyedLaneKey = ""

    private let lock = NSLock()
    private var lanes: [String: (queue: DispatchQueue, outstanding: Int)] = [:]

    /// Returns the lane for `sessionID`, creating it if needed, and counts one outstanding request
    /// against it. Every call must be paired with `release(forSessionID:)`.
    func retain(forSessionID sessionID: String?) -> DispatchQueue {
        let key = sessionID ?? Self.unkeyedLaneKey
        lock.lock()
        defer { lock.unlock() }
        if var lane = lanes[key] {
            lane.outstanding += 1
            lanes[key] = lane
            return lane.queue
        }
        let queue = DispatchQueue(label: "spaces.device.api.terminal-control.\(key)", qos: .userInitiated)
        lanes[key] = (queue: queue, outstanding: 1)
        return queue
    }

    func release(forSessionID sessionID: String?) {
        let key = sessionID ?? Self.unkeyedLaneKey
        lock.lock()
        defer { lock.unlock() }
        guard var lane = lanes[key] else { return }
        lane.outstanding -= 1
        if lane.outstanding <= 0 { lanes.removeValue(forKey: key) } else { lanes[key] = lane }
    }

    var laneCountForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return lanes.count
    }
}

public final class SpacesDeviceAPIServer: @unchecked Sendable {
    typealias AgentHookStatusLoader = @Sendable () -> [AgentHookStatus]
    typealias AgentUsageLoader = @Sendable () -> [AgentUsageReading]
    typealias AgentHookInstallHandler = @Sendable ([CodingAgent]) throws -> AgentHookInstallOutcome
    typealias AgentHookTrustHandler = @Sendable (CodingAgent) throws -> AgentHookInstallOutcome
    typealias CodexSharedServerStopHandler = @Sendable () -> AgentHookInstallOutcome
    /// Exports the current state of a session this daemon hosts live, or nil when it hosts no live core for
    /// that session id (the reader then falls through to the persisted/socket read).
    /// Answers a one-shot state read for a session this process hosts. `TerminalOneShotStateRead` is what
    /// the reader asked for: whether it wants the screen at all, and the frame it already displays when it
    /// does, both of which let the core skip exporting bytes the reader would only drop.
    public typealias LiveTerminalSessionStateProvider = @Sendable (String, TerminalOneShotStateRead) -> GhosttyRemoteSessionStatePayload?

    static let pongResponse = SpacesDeviceAPIResponse(ok: true, message: "pong")
    private static let streamRelayReadBufferSize = 256 * 1024
    private static let defaultTerminalLinkTransferAuthorizationTTL: TimeInterval = 10 * 60
    static let terminalPasteImageMaxBytes = 10 * 1024 * 1024
    private static let terminalPasteImageExtensions: Set<String> = [
        "avif", "bmp", "gif", "heic", "heif", "jpg", "jpeg", "png", "tif", "tiff", "webp",
    ]

    #if canImport(Network) && canImport(Security)
        private struct NetworkShaper: Sendable {
            static let profileEnvironmentKey = "SPACES_DEVICE_API_NETWORK_PROFILE"
            static let rttEnvironmentKey = "SPACES_DEVICE_API_NETWORK_RTT_MS"
            static let bandwidthEnvironmentKey = "SPACES_DEVICE_API_NETWORK_BANDWIDTH_BPS"
            static let chunkEnvironmentKey = "SPACES_DEVICE_API_NETWORK_CHUNK_BYTES"

            let profile: String
            let rttMS: Int
            let bandwidthBPS: Int
            let chunkBytes: Int

            var isEnabled: Bool { profile != "local" && (rttMS > 0 || bandwidthBPS > 0 || chunkBytes > 0) }

            private final class SendChain: @unchecked Sendable {
                private let chunks: [Data]
                private let connection: NWConnection
                private let queue: DispatchQueue
                private let isComplete: Bool
                private let interChunkDelayMicroseconds: @Sendable (Int) -> Int
                private let onSendBegin: @Sendable () -> Void
                private let completion: @Sendable (Error?) -> Void

                init(
                    chunks: [Data], connection: NWConnection, queue: DispatchQueue, isComplete: Bool,
                    interChunkDelayMicroseconds: @escaping @Sendable (Int) -> Int, onSendBegin: @escaping @Sendable () -> Void,
                    completion: @escaping @Sendable (Error?) -> Void
                ) {
                    self.chunks = chunks
                    self.connection = connection
                    self.queue = queue
                    self.isComplete = isComplete
                    self.interChunkDelayMicroseconds = interChunkDelayMicroseconds
                    self.onSendBegin = onSendBegin
                    self.completion = completion
                }

                func send(index: Int) {
                    guard index < chunks.count else {
                        completion(nil)
                        return
                    }
                    let chunk = chunks[index]
                    if index == 0 { onSendBegin() }
                    connection.send(
                        content: chunk, contentContext: .defaultMessage, isComplete: isComplete && index == chunks.count - 1,
                        completion: .contentProcessed { [self] error in
                            if let error {
                                self.completion(error)
                                return
                            }
                            let delayMicroseconds = self.interChunkDelayMicroseconds(chunk.count)
                            if delayMicroseconds <= 0 {
                                self.queue.async { self.send(index: index + 1) }
                            } else {
                                self.queue.asyncAfter(deadline: .now() + .microseconds(delayMicroseconds)) { self.send(index: index + 1) }
                            }
                        })
                }
            }

            init(environment: [String: String] = ProcessInfo.processInfo.environment) {
                let resolvedProfile = environment[Self.profileEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "local"
                profile = resolvedProfile.isEmpty ? "local" : resolvedProfile
                let constrained = profile == "ios-constrained"
                rttMS = Self.intValue(environment[Self.rttEnvironmentKey], fallback: constrained ? 80 : 0)
                bandwidthBPS = Self.intValue(environment[Self.bandwidthEnvironmentKey], fallback: constrained ? 8_000_000 : 0)
                chunkBytes = Self.intValue(environment[Self.chunkEnvironmentKey], fallback: constrained ? 16 * 1024 : 0)
            }

            func send(
                content data: Data, to connection: NWConnection, on queue: DispatchQueue, onSendBegin: @escaping @Sendable () -> Void = {},
                isComplete: Bool = false, applyInitialDelay: Bool = true, applyBandwidthDelay: Bool = true,
                completion: @escaping @Sendable (Error?) -> Void
            ) {
                guard isEnabled, !data.isEmpty else {
                    onSendBegin()
                    connection.send(content: data, contentContext: .defaultMessage, isComplete: isComplete, completion: .contentProcessed(completion))
                    return
                }

                let chunks = chunked(data)
                let initialDelay = DispatchTimeInterval.milliseconds(applyInitialDelay ? max(rttMS / 2, 0) : 0)
                let bandwidthBPS = applyBandwidthDelay ? bandwidthBPS : 0
                let chain = SendChain(
                    chunks: chunks, connection: connection, queue: queue, isComplete: isComplete,
                    interChunkDelayMicroseconds: { byteCount in Self.interChunkDelayMicroseconds(forByteCount: byteCount, bandwidthBPS: bandwidthBPS)
                    }, onSendBegin: onSendBegin, completion: completion)
                queue.asyncAfter(deadline: .now() + initialDelay) { chain.send(index: 0) }
            }

            private func chunked(_ data: Data) -> [Data] {
                let size = chunkBytes > 0 ? chunkBytes : data.count
                guard data.count > size else { return [data] }
                var chunks: [Data] = []
                chunks.reserveCapacity(Int(ceil(Double(data.count) / Double(size))))
                var offset = data.startIndex
                while offset < data.endIndex {
                    let end = data.index(offset, offsetBy: size, limitedBy: data.endIndex) ?? data.endIndex
                    chunks.append(data[offset..<end])
                    offset = end
                }
                return chunks
            }

            private static func interChunkDelayMicroseconds(forByteCount byteCount: Int, bandwidthBPS: Int) -> Int {
                guard bandwidthBPS > 0, byteCount > 0 else { return 0 }
                let bytesPerSecond = Double(bandwidthBPS) / 8.0
                let seconds = Double(byteCount) / max(bytesPerSecond, 1)
                return max(Int((seconds * 1_000_000).rounded()), 0)
            }

            private static func intValue(_ rawValue: String?, fallback: Int) -> Int {
                guard let rawValue = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines), !rawValue.isEmpty else { return fallback }
                return max(Int(rawValue) ?? fallback, 0)
            }
        }

        /// Uptime of the last payload a terminal relay wrote to its connection, held by reference because
        /// `StreamRelay` is a struct that every reader copies out of `streamRelays`: a value field would
        /// leave the keepalive timer comparing against the timestamp captured when it copied the relay,
        /// not against the frames sent since. Only read and written on the Device API `queue`.
        private final class StreamRelayWriteClock: @unchecked Sendable {
            var lastWriteUptimeNanoseconds: UInt64
            init(lastWriteUptimeNanoseconds: UInt64) { self.lastWriteUptimeNanoseconds = lastWriteUptimeNanoseconds }
        }

        private struct StreamRelay {
            let sessionID: String
            let installationID: String
            let relaySocketFD: Int32
            let relayQueue: DispatchQueue
            let relaySource: DispatchSourceRead
            let heartbeatTimer: DispatchSourceTimer?
            let connection: NWConnection
            let sendSequencer: StreamSendSequencer
            /// Set for a terminal `subscribe` relay and the device-overview relay: the timer that writes the
            /// empty-line keepalive when this relay has gone `TerminalStreamLiveness.keepaliveIntervalSeconds`
            /// without writing. `nil` for the diff-signature and file-signature relays, whose producers
            /// already broadcast on their own timer. Cancelled everywhere `heartbeatTimer` is.
            var keepaliveTimer: DispatchSourceTimer? = nil
            /// Set alongside `keepaliveTimer`.
            var writeClock: StreamRelayWriteClock? = nil
            /// Set only for a `subscribeWorkspaceDiffSignature` relay; `closeStreamRelay` uses it to
            /// release that scope's poll-subscriber slot when this relay's connection closes.
            var diffSignatureScope: WorkspaceDiffScope? = nil
            /// Set only for a `subscribeWorkspaceFileSignature` relay; `closeStreamRelay` uses it to
            /// release that scope's poll-subscriber slot when this relay's connection closes. A separate
            /// field from `diffSignatureScope` since the scope types differ (workspace+ref vs. workspace+path).
            var fileSignatureScope: WorkspaceFileScope? = nil
            /// Set only for a `subscribeWorkspaceFileListSignature` relay; `closeStreamRelay` uses it to
            /// release that workspace's poll-subscriber slot when this relay's connection closes.
            var fileListSignatureWorkspaceID: String? = nil
            /// True only for a `subscribeDeviceResources` relay; `closeStreamRelay` uses it to release the
            /// resources subscriber slot when this relay's connection closes.
            var holdsDeviceResourcesSubscriber: Bool = false
        }

        private final class StreamSendSequencer: @unchecked Sendable {
            typealias Operation = @Sendable (@escaping @Sendable (Error?) -> Void) -> Void

            private let queueKey: DispatchSpecificKey<Void>
            private var pendingOperations: [Operation] = []
            private var isRunning = false

            init(queueKey: DispatchSpecificKey<Void>) { self.queueKey = queueKey }

            func enqueue(_ operation: @escaping Operation) {
                assertOnOwningQueue()
                pendingOperations.append(operation)
                startNextIfNeeded()
            }

            private func startNextIfNeeded() {
                assertOnOwningQueue()
                guard !isRunning, !pendingOperations.isEmpty else { return }
                isRunning = true
                let operation = pendingOperations.removeFirst()
                operation { [weak self] _ in self?.finishCurrent() }
            }

            private func finishCurrent() {
                assertOnOwningQueue()
                isRunning = false
                startNextIfNeeded()
            }

            private func assertOnOwningQueue() {
                precondition(DispatchQueue.getSpecific(key: queueKey) != nil, "StreamSendSequencer must be used on its owning queue.")
            }
        }

        private final class RequestConnection: @unchecked Sendable {
            fileprivate let connection: NWConnection
            private let server: SpacesDeviceAPIServer
            private let peerID: String
            /// This connection's own serial queue. Its `NWConnection` runs on it, so the receive
            /// callbacks, the newline framing, the decode, and the three fields below are confined here
            /// rather than to the shared `spaces.device.api` queue.
            ///
            /// This is what makes `.ping` independent of the daemon's inline request backlog (see
            /// `isPingCommand`). The shared queue is serial and answers `.overview` inline, so while it is
            /// busy a connection started on it cannot even read its bytes off the socket, let alone decide
            /// where to dispatch them; diverting `.ping` to a lane of its own would not have helped,
            /// because the divert decision was itself made on the blocked queue. Everything other than
            /// `.ping` still hops to the shared queue to be authorized and dispatched exactly as before,
            /// so nothing else changes about which queue runs which handler.
            private let connectionQueue: DispatchQueue
            private var buffer = Data()
            /// Set once a subscription or service tunnel takes the connection over, stopping the
            /// newline-delimited JSON read loop so the hijacking path owns all further bytes.
            private var didHijackConnection = false
            private var didReceiveEOF = false
            /// Set when this connection's teardown has run, and read when the listener's accept handler
            /// registers it. Confined to the Device API queue, which is what makes registration and
            /// removal commute: the accept handler starts the connection before enqueueing the
            /// registration (so an accept never waits on the shared queue's inline work), and a
            /// connection that fails or is closed by the client in that window enqueues its teardown
            /// first. That teardown removes nothing — the entry is not there yet — so without this flag
            /// the registration that follows would insert an already-dead connection that nothing ever
            /// removes, and a long-lived daemon would accumulate them along with their retain cycles.
            fileprivate var didTearDownOnDeviceAPIQueue = false

            init(connection: NWConnection, server: SpacesDeviceAPIServer) {
                self.connection = connection
                self.server = server
                peerID = String(describing: connection.endpoint)
                connectionQueue = DispatchQueue(label: "spaces.device.api.connection.\(ObjectIdentifier(connection).hashValue)", qos: .userInitiated)
            }

            func start() {
                connection.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.server.trace("request_connection_ready peer=\(self.peerID)")
                        self.receiveNext()
                    case .failed(let error):
                        self.server.trace("request_connection_failed peer=\(self.peerID) error=\(error)")
                        self.tearDown(cancelNetworkConnection: true)
                    case .cancelled:
                        self.server.trace("request_connection_cancelled peer=\(self.peerID)")
                        self.tearDown(cancelNetworkConnection: false)
                    default: break
                    }
                }
                connection.start(queue: connectionQueue)
            }

            /// Marks this connection torn down and runs the server's cleanup, both in one hop onto the
            /// Device API queue so the mark can never land after a registration enqueued behind it.
            /// Idempotent: `.failed` followed by `.cancelled` runs it twice and the second pass finds
            /// nothing left to remove.
            private func tearDown(cancelNetworkConnection: Bool) {
                server.performOnQueue {
                    self.didTearDownOnDeviceAPIQueue = true
                    self.server.closeRequestConnectionAfterNetworkUpdate(
                        connection: self.connection, cancelNetworkConnection: cancelNetworkConnection)
                }
            }

            private func receiveNext() {
                guard !didHijackConnection else { return }
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
                    guard let self else { return }
                    if let content, !content.isEmpty { self.buffer.append(content) }
                    if let error {
                        self.server.trace("request_receive_error peer=\(self.peerID) error=\(error)")
                        self.connection.cancel()
                        return
                    }
                    if isComplete { self.didReceiveEOF = true }
                    if !self.buffer.isEmpty || self.didReceiveEOF {
                        self.processBufferedLines()
                        return
                    }
                    self.receiveNext()
                }
            }

            private func processBufferedLines() {
                guard !didHijackConnection else { return }
                guard server.acceptingRequests else {
                    connection.cancel()
                    return
                }
                guard let newlineIndex = buffer.firstIndex(of: 0x0A) else {
                    if didReceiveEOF {
                        if !buffer.isEmpty { server.trace("request_incomplete peer=\(peerID) bytes=\(buffer.count)") }
                        connection.cancel()
                    } else {
                        receiveNext()
                    }
                    return
                }

                let line = Data(buffer.prefix(upTo: newlineIndex))
                buffer.removeSubrange(...newlineIndex)
                guard !line.isEmpty else {
                    processBufferedLines()
                    return
                }

                do {
                    let request = try SpacesDeviceAPICodec.decodeRequest(line)
                    server.trace(
                        "request_received peer=\(peerID) command=\(request.commandName) session=\(request.sessionID ?? "-") client=\(request.clientID ?? request.clientApp?.installationID ?? "-")"
                    )
                    // The corroboration probe's contract is that a pong proves this daemon decoded the
                    // request and composed an answer, not that TCP connected. It still does: the line is
                    // framed, decoded, and authorized against the pairing store here exactly as it was on
                    // the shared queue, and a rejection is still an answer this daemon wrote. All that
                    // changed is which queue those steps run on.
                    guard !request.command.isPingCommand else {
                        finishRequest(
                            Result {
                                try server.authorize(request)
                                return SpacesDeviceAPIServer.pongResponse
                            })
                        return
                    }
                    // Everything else is authorized and dispatched on the shared Device API queue, which
                    // is where the request handlers and the server state they touch live.
                    if request.command.hijacksConnection { didHijackConnection = true }
                    let residual = request.command.isTunnelCommand ? buffer : Data()
                    server.queue.async { [weak self] in self?.dispatchOnDeviceAPIQueue(request, residual: residual) }
                } catch {
                    // A line that fails to decode ends the connection on both transports: `LinuxServer.handleClient`
                    // returns on this same failure rather than trying to keep reading.
                    server.trace("request_error peer=\(peerID) error=\(String(describing: error).replacingOccurrences(of: "\n", with: "\\n"))")
                    let response = SpacesDeviceAPIServer.failureResponse(for: error)
                    server.sendResponse(response, to: connection, on: connectionQueue) { [weak self] _ in self?.connection.cancel() }
                }
            }

            /// Authorizes and routes one request. Runs on the shared Device API queue; the connection's
            /// own queue reads and decodes the request and continues its read loop from `finishRequest`.
            ///
            /// Admission is rechecked here rather than relying on the check the read loop already made:
            /// that one ran on this connection's own queue, and `stop()` / `resetPairingsAndStop()`
            /// publish `acceptingRequests = false` on THIS queue, so a teardown can land in between and
            /// the request would then be served after it. This queue is where that flag is published and
            /// it serializes against the teardown itself, so the check and the work it guards are one
            /// critical section. `.pair` makes the consequence concrete: it skips authorization by
            /// design, so without this it could mint a token into a pairings file a reset had just
            /// emptied.
            private func dispatchOnDeviceAPIQueue(_ request: SpacesDeviceAPIRequest, residual: Data) {
                do {
                    try server.admitOnQueue()
                    try server.authorize(request)
                    guard !request.command.hijacksConnection else {
                        if request.command.isTunnelCommand {
                            // Whatever remains buffered after the request line is pipelined tunnel data;
                            // hand it to the tunnel so those bytes reach the service.
                            server.handleTunnelRequest(request, connection: connection, residual: residual)
                        } else {
                            try server.handleSubscribeRequest(request, connection: connection)
                        }
                        return
                    }
                    // Diverting a command to a worker queue lets a later request from another connection
                    // finish first. That reorders nothing a client can observe: this connection reads one
                    // response before it sends its next request, so its own commands stay ordered, and
                    // requests racing in on separate connections have no ordering guarantee to begin with.
                    // `request.command.descriptor.lane` is the single source of truth for which of these
                    // a command takes; the Linux transport below switches over the same lane.
                    switch request.command.descriptor.lane {
                    case .agentHook: server.handleAgentHookRequestAsync(request) { [weak self] result in self?.finishRequest(result) }
                    case .workspaceTeardown: server.handleWorkspaceTeardownRequestAsync(request) { [weak self] result in self?.finishRequest(result) }
                    case .workspaceStop: server.handleWorkspaceStopRequestAsync(request) { [weak self] result in self?.finishRequest(result) }
                    case .workspaceSetup: server.handleWorkspaceSetupRequestAsync(request) { [weak self] result in self?.finishRequest(result) }
                    case .workspaceTerminalLaunch:
                        server.handleStartWorkspaceCommandSessionAsync(request) { [weak self] result in self?.finishRequest(result) }
                    case .workspaceCreate: server.handleWorkspaceCreateRequestAsync(request) { [weak self] result in self?.finishRequest(result) }
                    case .projectClone: server.handleProjectCloneRequestAsync(request) { [weak self] result in self?.finishRequest(result) }
                    case .projectConfigFile: server.handleProjectConfigFileRequestAsync(request) { [weak self] result in self?.finishRequest(result) }
                    case .terminalControl: server.handleTerminalControlRequestAsync(request) { [weak self] result in self?.finishRequest(result) }
                    case .terminalTranscript:
                        server.handleTerminalTranscriptRequestAsync(request) { [weak self] result in self?.finishRequest(result) }
                    case .listeningPorts: server.handleListeningPortsRequestAsync(request) { [weak self] result in self?.finishRequest(result) }
                    case .workspaceGit: server.handleWorkspaceGitRequestAsync(request) { [weak self] result in self?.finishRequest(result) }
                    case .mainQueue: finishRequest(Result { try server.handleRequest(request, peerID: peerID) })
                    }
                } catch { finishRequest(.failure(error)) }
            }

            /// Sends one request result, then either resumes the read loop or closes the connection.
            /// Called from whichever queue produced the result: this connection's own queue for `.ping`,
            /// the Device API queue for everything else, including completions handed back from the
            /// worker queues. Only touches the connection, so it needs no particular queue itself; the
            /// send is issued on `connectionQueue` so its completion, which resumes the read loop, lands
            /// back where the connection's state lives, `didHijackConnection` included.
            private func finishRequest(_ result: Result<SpacesDeviceAPIResponse, any Error>) {
                switch result {
                case .success(let response):
                    server.sendResponse(response, to: connection, on: connectionQueue) { [weak self] error in
                        guard let self else { return }
                        if let error {
                            self.server.trace("request_response_error peer=\(self.peerID) error=\(error)")
                            self.connection.cancel()
                            return
                        }
                        self.processBufferedLines()
                    }
                case .failure(let error):
                    server.trace("request_error peer=\(peerID) error=\(String(describing: error).replacingOccurrences(of: "\n", with: "\\n"))")
                    let response = SpacesDeviceAPIServer.failureResponse(for: error)
                    let endsConnection = SpacesDeviceAPIServer.closesConnectionOnFailure(error)
                    server.sendResponse(response, to: connection, on: connectionQueue) { [weak self] sendError in
                        guard let self else { return }
                        // A failed hijacking request never started its stream, and its read loop already
                        // stopped, so it closes rather than leaking open. A failed send closes too, as on
                        // the success path above.
                        guard !endsConnection, sendError == nil, !self.didHijackConnection else {
                            self.connection.cancel()
                            return
                        }
                        self.processBufferedLines()
                    }
                }
            }
        }
    #endif

    private struct TerminalLinkTransferAuthorization: Sendable {
        let sessionID: String
        let resolvedPath: String
        let expiresAt: Date
    }

    #if os(Linux) && canImport(OpenSSL)
        private struct LinuxSubscription: Sendable {
            let sessionID: String
            let installationID: String
            let subscriptionSocketPath: String
            let controlSocketPath: String
            let clientID: String?
            /// True for a terminal session's `subscribe` relay and the device-overview relay, the two
            /// relays whose producer can stay silent indefinitely and therefore need the empty-line
            /// keepalive. The diff-signature and file-signature relays below already broadcast on their own
            /// timers, so their producers can never go silent this way.
            var needsEmptyLineKeepalive: Bool = false
            /// Set only for a `subscribeWorkspaceDiffSignature` relay; `relayLinuxSubscription` uses it to
            /// release that scope's poll-subscriber slot once the relay loop returns.
            var diffSignatureScope: WorkspaceDiffScope? = nil
            /// Set only for a `subscribeWorkspaceFileSignature` relay; `relayLinuxSubscription` uses it to
            /// release that scope's poll-subscriber slot once the relay loop returns.
            var fileSignatureScope: WorkspaceFileScope? = nil
            /// Set only for a `subscribeWorkspaceFileListSignature` relay; `relayLinuxSubscription` uses it
            /// to release that workspace's poll-subscriber slot once the relay loop returns.
            var fileListSignatureWorkspaceID: String? = nil
            /// True only for a `subscribeDeviceResources` relay; `relayLinuxSubscription` uses it to release
            /// the resources subscriber slot once the relay loop returns.
            var holdsDeviceResourcesSubscriber: Bool = false
        }

        /// Serializes the terminal keepalive timer's writes against the relay thread's writes on the same
        /// `SSL` object (OpenSSL forbids concurrent writes to one connection) and, more importantly, bounds
        /// the timer's lifetime: `DispatchSourceTimer.cancel()` does not wait for a handler that is already
        /// running, so cancelling alone would leave a keepalive write racing the `SSL_free` that
        /// `handleClient` performs once `relayLinuxSubscription` returns. `finish()` blocks until any
        /// in-flight keepalive write completes and refuses every later one, which is what makes that free
        /// safe.
        private final class LinuxStreamRelayWriteGate: @unchecked Sendable {
            private let lock = NSLock()
            private var isFinished = false
            private var lastWriteUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds

            /// The relay thread's write of a real frame. Resets the keepalive cadence.
            func write(_ body: () throws -> Void) rethrows {
                lock.lock()
                defer { lock.unlock() }
                lastWriteUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
                try body()
            }

            /// The timer's write. Skipped outright when the relay thread already holds the lock: that
            /// thread is mid-write, which is the same proof of life a keepalive would carry, and blocking a
            /// pooled timer thread behind a `SSL_write` to a stalled client would be worse than skipping.
            func writeKeepaliveIfDue(intervalNanoseconds: UInt64, _ body: () -> Void) {
                guard lock.`try`() else { return }
                defer { lock.unlock() }
                guard !isFinished else { return }
                let now = DispatchTime.now().uptimeNanoseconds
                guard
                    SpacesDeviceAPIServer.terminalStreamKeepaliveIsDue(
                        nowUptimeNanoseconds: now, lastWriteUptimeNanoseconds: lastWriteUptimeNanoseconds, intervalNanoseconds: intervalNanoseconds)
                else { return }
                lastWriteUptimeNanoseconds = now
                body()
            }

            func finish() {
                lock.lock()
                isFinished = true
                lock.unlock()
            }
        }

        private enum LinuxSubscribeAction: Sendable {
            case response(SpacesDeviceAPIResponse)
            case finalPayload(GhosttyRemoteSessionStatePayload)
            case relay(LinuxSubscription)
        }

        private final class LinuxServer: @unchecked Sendable {
            private let host: String
            private let port: Int
            private let identity: TerminalServiceTLSIdentity
            private let server: SpacesDeviceAPIServer
            private let queue: DispatchQueue
            private var acceptSource: DispatchSourceRead?
            private var sslContext: OpaquePointer?
            private let activeConnectionLock = NSLock()
            private var activeConnectionsByFD: [Int32: String] = [:]

            private(set) var listeningPort: Int = 0

            init(host: String, port: Int, identity: TerminalServiceTLSIdentity, server: SpacesDeviceAPIServer, queue: DispatchQueue) {
                self.host = host
                self.port = port
                self.identity = identity
                self.server = server
                self.queue = queue
            }

            func start(timeout: TimeInterval = 5) throws {
                guard (0...Int(UInt16.max)).contains(port) else { throw POSIXError(.EINVAL) }
                let context = try Self.makeSSLContext(identity: identity)
                let socketFD = try Self.makeListenSocket(host: host, port: port)
                try Self.setCloseOnExec(socketFD)
                try Self.setNonBlocking(socketFD)
                sslContext = context
                listeningPort = try Self.resolveListeningPort(socketFD: socketFD)

                let startup = DispatchSemaphore(value: 0)
                let source = DispatchSource.makeReadSource(fileDescriptor: socketFD, queue: queue)
                source.setEventHandler { [weak self] in self?.acceptReadyConnections(listenSocketFD: socketFD) }
                // Both the descriptor and the TLS context belong to the dispatch source, not to this
                // object: a cancel handler that reached back through `self` would find it deallocated on a
                // dropped owner and release neither, leaking the descriptor and the `SSL_CTX` heap
                // allocation for the process's lifetime. `context` is captured by value so `SSL_CTX_free`
                // runs unconditionally; `self?.sslContext = nil` afterward is best-effort hygiene for a
                // caller that is still alive.
                //
                // This listener binds a TCP host:port, not a filesystem path, so there is no socket file to
                // remove here.
                source.setCancelHandler { [weak self] in
                    close(socketFD)
                    SSL_CTX_free(context)
                    self?.sslContext = nil
                }
                acceptSource = source
                source.resume()
                startup.signal()
                guard startup.wait(timeout: .now() + timeout) == .success else { throw POSIXError(.ETIMEDOUT) }
            }

            func stop() {
                acceptSource?.cancel()
                acceptSource = nil
                closeActiveConnections(where: { _ in true })
            }

            func closeConnections(forInstallationID installationID: String) { closeActiveConnections { $0 == installationID } }

            private func acceptReadyConnections(listenSocketFD: Int32) {
                while true {
                    let clientFD = accept(listenSocketFD, nil, nil)
                    if clientFD < 0 {
                        if errno == EWOULDBLOCK || errno == EAGAIN { return }
                        return
                    }
                    do {
                        try Self.setCloseOnExec(clientFD)
                        try Self.setBlocking(clientFD)
                        Self.setSocketTimeout(clientFD, seconds: 120)
                        SpacesTCPKeepalive.apply(to: clientFD)
                        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                            guard let self else {
                                close(clientFD)
                                return
                            }
                            do { try self.handleClient(fileDescriptor: clientFD) } catch { self.server.trace("linux_request_error \(error)") }
                        }
                    } catch { close(clientFD) }
                }
            }

            private func handleClient(fileDescriptor: Int32) throws {
                guard let sslContext else {
                    close(fileDescriptor)
                    return
                }
                guard let ssl = SSL_new(sslContext) else {
                    close(fileDescriptor)
                    throw POSIXError(.EIO)
                }
                defer {
                    unregisterActiveConnection(fileDescriptor)
                    SSL_shutdown(ssl)
                    SSL_free(ssl)
                    close(fileDescriptor)
                }

                SSL_set_fd(ssl, fileDescriptor)
                guard SSL_accept(ssl) == 1 else { throw POSIXError(.EACCES) }
                var requestBuffer = Data()
                while true {
                    guard let requestData = try Self.readTLSRequestLine(ssl: ssl, buffer: &requestBuffer) else { return }
                    let requestReceivedUptime = DispatchTime.now().uptimeNanoseconds
                    let request: SpacesDeviceAPIRequest
                    do { request = try SpacesDeviceAPICodec.decodeRequest(requestData) } catch {
                        try Self.writeTLSResponse(
                            try SpacesDeviceAPICodec.encodeResponseLine(
                                .init(ok: false, message: String(describing: error), errorCode: SpacesDeviceAPIServer.errorCode(for: error))),
                            ssl: ssl)
                        return
                    }
                    logRequestPerformance(
                        name: "request_line_received", request: request, emittedUptimeNanoseconds: requestReceivedUptime, count: requestData.count,
                        fileDescriptor: fileDescriptor)

                    if request.command.isSubscriptionCommand {
                        let action = try server.syncOnQueue {
                            try server.admitOnQueue()
                            try server.authorize(request)
                            return try server.prepareLinuxSubscribe(request)
                        }
                        switch action {
                        case .response(let response):
                            let responseLine = try SpacesDeviceAPICodec.encodeResponseLine(response)
                            try writeLoggedTLSResponse(
                                responseLine, ssl: ssl, request: request, responseOK: response.ok, fileDescriptor: fileDescriptor)
                        case .finalPayload(let payload):
                            let payloadLine = try GhosttyRemoteSessionStateCodec.encodeLine(payload)
                            try writeLoggedTLSResponse(payloadLine, ssl: ssl, request: request, responseOK: true, fileDescriptor: fileDescriptor)
                        case .relay(let subscription):
                            registerActiveConnection(fileDescriptor, installationID: subscription.installationID)
                            try server.relayLinuxSubscription(subscription, ssl: ssl)
                        }
                        return
                    }

                    if request.command.isTunnelCommand {
                        guard let target = SpacesDeviceTunnelTarget(command: request.command) else { return }
                        let outcome = server.prepareServiceTunnel(request, target: target)
                        switch outcome {
                        case .reject(let response): try Self.writeTLSResponse(try SpacesDeviceAPICodec.encodeResponseLine(response), ssl: ssl)
                        case .ready(let loopbackFD):
                            defer {
                                close(loopbackFD)
                                server.finishServiceTunnel()
                            }
                            try Self.writeTLSResponse(
                                try SpacesDeviceAPICodec.encodeResponseLine(SpacesDeviceAPIResponse(ok: true, message: "Tunnel open.")), ssl: ssl)
                            // Register the client fd so pairing revoke / server stop shut the tunnel down.
                            registerActiveConnection(fileDescriptor, installationID: request.clientApp?.installationID ?? "")
                            // Bytes already buffered past the request line are the pipelining client's
                            // first tunnel bytes; hand them to the splice so they reach the service.
                            let residual = requestBuffer
                            requestBuffer.removeAll(keepingCapacity: false)
                            try SpacesDeviceServiceTunnelSplicer.splice(
                                ssl: ssl, clientFD: fileDescriptor, loopbackFD: loopbackFD, residual: residual)
                        }
                        return
                    }

                    let response: SpacesDeviceAPIResponse
                    var requestError: (any Error)?
                    do {
                        // Authorization stays on the state queue; only the long or engine-blocking work
                        // moves off it. A command answered from a worker queue can finish after one that
                        // arrived later on another connection, which reorders nothing a client observes:
                        // each connection reads its response before sending its next request, and separate
                        // connections have no ordering guarantee to begin with.
                        //
                        // Admission (`admitOnQueue`) rides in the same hop as authorization, never in one
                        // of its own: two hops would put a teardown between the check and the work. This
                        // transport needs the guard for a reason of its own — a plain request connection
                        // is never handed to `registerActiveConnection` (only subscriptions and tunnels
                        // are), so `stopOnQueue`'s connection sweep does not close its socket and its
                        // thread would otherwise keep serving requests after the server stopped. `.ping`
                        // is exempt because it answers off this queue by design and mutates nothing; a
                        // late pong costs a client one redial.
                        if request.command.isPingCommand {
                            // Answered on this client's own thread, never through `syncOnQueue`: the
                            // corroboration probe must measure the link rather than the shared queue's
                            // inline backlog (see `isPingCommand`). Authorization still runs, on the
                            // pairing store's own lock, so a pong still means this daemon decoded the
                            // request and composed the answer.
                            try server.authorize(request)
                            response = SpacesDeviceAPIServer.pongResponse
                        } else {
                            // `request.command.descriptor.lane` is the single source of truth for which of
                            // these a command takes; the Darwin transport above switches over the same
                            // lane. Every lane but `.mainQueue` takes the same admit-then-authorize step
                            // (`admitAndAuthorizeOnQueue`) before handing off to its own worker-queue
                            // handler; `.mainQueue` folds that same check into the one `syncOnQueue` call
                            // that also runs `handleRequest`, so a command never diverted anywhere still
                            // gets exactly one hop onto the state queue.
                            switch request.command.descriptor.lane {
                            case .agentHook:
                                try server.admitAndAuthorizeOnQueue(request)
                                response = try server.handleAgentHookRequestOnWorkerQueue(request)
                            case .workspaceTeardown:
                                try server.admitAndAuthorizeOnQueue(request)
                                response = try server.handleWorkspaceTeardownRequestOnWorkerQueue(request)
                            case .workspaceStop:
                                try server.admitAndAuthorizeOnQueue(request)
                                response = try server.handleWorkspaceStopRequestOnWorkerQueue(request)
                            case .workspaceSetup:
                                try server.admitAndAuthorizeOnQueue(request)
                                response = try server.handleWorkspaceSetupRequestOnWorkerQueue(request)
                            case .workspaceTerminalLaunch:
                                try server.admitAndAuthorizeOnQueue(request)
                                response = try server.handleStartWorkspaceCommandSessionOnWorkerQueue(request)
                            case .workspaceCreate:
                                try server.admitAndAuthorizeOnQueue(request)
                                response = try server.handleWorkspaceCreateRequestOnWorkerQueue(request)
                            case .projectClone:
                                try server.admitAndAuthorizeOnQueue(request)
                                response = try server.handleProjectCloneRequestOnWorkerQueue(request)
                            case .projectConfigFile:
                                try server.admitAndAuthorizeOnQueue(request)
                                response = try server.handleProjectConfigFileRequestOnWorkerQueue(request)
                            case .terminalControl:
                                try server.admitAndAuthorizeOnQueue(request)
                                response = try server.handleTerminalControlRequestOnWorkerQueue(request)
                            case .terminalTranscript:
                                try server.admitAndAuthorizeOnQueue(request)
                                response = try server.handleTerminalTranscriptRequestOnWorkerQueue(request)
                            case .listeningPorts:
                                try server.admitAndAuthorizeOnQueue(request)
                                response = try server.handleListeningPortsRequestOnWorkerQueue()
                            case .workspaceGit:
                                try server.admitAndAuthorizeOnQueue(request)
                                response = try server.handleWorkspaceGitRequestOnWorkerQueue(request)
                            case .mainQueue:
                                response = try server.syncOnQueue {
                                    try server.admitOnQueue()
                                    try server.authorize(request)
                                    return try server.handleRequest(request, peerID: "linux:\(fileDescriptor)")
                                }
                            }
                        }
                    } catch {
                        requestError = error
                        response = SpacesDeviceAPIServer.failureResponse(for: error)
                    }
                    let responseLine = try SpacesDeviceAPICodec.encodeResponseLine(response)
                    try writeLoggedTLSResponse(responseLine, ssl: ssl, request: request, responseOK: response.ok, fileDescriptor: fileDescriptor)
                    // A refusal ends the connection, not just this exchange, and returning here runs the
                    // `defer` that closes the socket. The admission refusal matters most on this transport:
                    // a plain request socket is never handed to `registerActiveConnection`, so
                    // `stopOnQueue`'s sweep does not close it, and a session client, which reuses one
                    // connection for every request, would keep sending into a stopped server instead of
                    // dialing the replacement listener the supervisor builds. Every other failure is
                    // ordinary and recoverable, so the loop reads the next request on this same connection.
                    if let requestError, SpacesDeviceAPIServer.closesConnectionOnFailure(requestError) { return }
                }
            }

            private func writeLoggedTLSResponse(
                _ data: Data, ssl: OpaquePointer, request: SpacesDeviceAPIRequest, responseOK: Bool, fileDescriptor: Int32
            ) throws {
                let startedAt = Date()
                let attributes = requestAttributes(request, fileDescriptor: fileDescriptor, extra: ["ok": responseOK ? "1" : "0"])
                if let sessionID = request.sessionID {
                    server.logDeviceAPIPerformance(
                        sessionID: sessionID, name: "request_response_write_begin", count: data.count, attributes: attributes)
                }
                try Self.writeTLSResponse(data, ssl: ssl)
                if let sessionID = request.sessionID {
                    server.logDeviceAPIPerformance(
                        sessionID: sessionID, name: "request_response_write_end", elapsedMS: TerminalPerformance.elapsedMS(since: startedAt),
                        count: data.count, attributes: attributes)
                }
            }

            private func logRequestPerformance(
                name: String, request: SpacesDeviceAPIRequest, emittedUptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds,
                elapsedMS: Int? = nil, count: Int? = nil, fileDescriptor: Int32
            ) {
                guard let sessionID = request.sessionID else { return }
                server.logDeviceAPIPerformance(
                    sessionID: sessionID, name: name, emittedUptimeNanoseconds: emittedUptimeNanoseconds, elapsedMS: elapsedMS, count: count,
                    attributes: requestAttributes(request, fileDescriptor: fileDescriptor))
            }

            private func requestAttributes(_ request: SpacesDeviceAPIRequest, fileDescriptor: Int32, extra: [String: String] = [:]) -> [String:
                String]
            {
                var attributes: [String: String] = [
                    "command": request.commandName, "peer": "linux:\(fileDescriptor)", "transport": "linux_tls",
                    "client_id": request.clientID ?? request.clientApp?.installationID ?? "nil",
                ]
                for (key, value) in extra { attributes[key] = value }
                return attributes
            }

            private static func makeSSLContext(identity: TerminalServiceTLSIdentity) throws -> OpaquePointer {
                OPENSSL_init_ssl(0, nil)
                guard let method = TLS_server_method(), let context = SSL_CTX_new(method) else { throw POSIXError(.EIO) }
                guard spaces_SSL_CTX_set_min_proto_version(context, TLS1_2_VERSION) == 1 else {
                    SSL_CTX_free(context)
                    throw POSIXError(.EIO)
                }
                guard SSL_CTX_use_certificate_file(context, identity.certificatePath, SSL_FILETYPE_PEM) == 1 else {
                    SSL_CTX_free(context)
                    throw POSIXError(.EIO)
                }
                guard SSL_CTX_use_PrivateKey_file(context, identity.privateKeyPath, SSL_FILETYPE_PEM) == 1 else {
                    SSL_CTX_free(context)
                    throw POSIXError(.EIO)
                }
                guard SSL_CTX_check_private_key(context) == 1 else {
                    SSL_CTX_free(context)
                    throw POSIXError(.EIO)
                }
                return context
            }

            private static func makeListenSocket(host: String, port: Int) throws -> Int32 {
                let socketFD = socket(AF_INET, streamSocketType, 0)
                guard socketFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                var yes: Int32 = 1
                setsockopt(socketFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

                var address = sockaddr_in()
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = in_port_t(UInt16(port).bigEndian)
                if SpacesDeviceAPIDefaults.isWildcardHost(host) {
                    address.sin_addr = in_addr(s_addr: in_addr_t(0))
                } else {
                    guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else {
                        close(socketFD)
                        throw POSIXError(.EADDRNOTAVAIL)
                    }
                }

                let bindResult = withUnsafePointer(to: &address) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                        bind(socketFD, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard bindResult == 0 else {
                    let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                    close(socketFD)
                    throw POSIXError(code)
                }
                guard listen(socketFD, 16) == 0 else {
                    let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                    close(socketFD)
                    throw POSIXError(code)
                }
                return socketFD
            }

            private static func resolveListeningPort(socketFD: Int32) throws -> Int {
                var address = sockaddr_in()
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let result = withUnsafeMutablePointer(to: &address) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in getsockname(socketFD, sockaddrPointer, &length) }
                }
                guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                return Int(UInt16(bigEndian: address.sin_port))
            }

            private static func readTLSRequestLine(ssl: OpaquePointer, buffer data: inout Data) throws -> Data? {
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    if let newlineIndex = data.firstIndex(of: 0x0A) {
                        let requestData = Data(data.prefix(upTo: newlineIndex))
                        data.removeSubrange(data.startIndex...newlineIndex)
                        return requestData
                    }
                    let count = SSL_read(ssl, &buffer, Int32(buffer.count))
                    if count > 0 {
                        data.append(buffer, count: Int(count))
                        continue
                    }
                    let error = SSL_get_error(ssl, count)
                    if error == SSL_ERROR_ZERO_RETURN {
                        guard !data.isEmpty else { return nil }
                        defer { data.removeAll(keepingCapacity: true) }
                        return data
                    }
                    throw POSIXError(.EIO)
                }
            }

            fileprivate static func writeTLSResponse(_ data: Data, ssl: OpaquePointer) throws {
                try data.withUnsafeBytes { rawBuffer in
                    guard let baseAddress = rawBuffer.baseAddress else { return }
                    var bytesRemaining = rawBuffer.count
                    var offset = 0
                    while bytesRemaining > 0 {
                        let chunkSize = min(bytesRemaining, Int(Int32.max))
                        let written = SSL_write(ssl, baseAddress.advanced(by: offset), Int32(chunkSize))
                        guard written > 0 else { throw POSIXError(.EIO) }
                        bytesRemaining -= Int(written)
                        offset += Int(written)
                    }
                }
            }

            private func registerActiveConnection(_ fileDescriptor: Int32, installationID: String) {
                activeConnectionLock.lock()
                activeConnectionsByFD[fileDescriptor] = installationID
                activeConnectionLock.unlock()
            }

            private func unregisterActiveConnection(_ fileDescriptor: Int32) {
                activeConnectionLock.lock()
                activeConnectionsByFD.removeValue(forKey: fileDescriptor)
                activeConnectionLock.unlock()
            }

            private func closeActiveConnections(where shouldClose: (String) -> Bool) {
                activeConnectionLock.lock()
                let fileDescriptors = activeConnectionsByFD.filter { shouldClose($0.value) }.map(\.key)
                activeConnectionLock.unlock()
                for fileDescriptor in fileDescriptors {
                    SpacesDeviceAPIServer.shutdownSocket(fileDescriptor, how: SpacesDeviceAPIServer.shutdownReadWrite)
                }
            }

            private static func setNonBlocking(_ fileDescriptor: Int32) throws {
                let currentFlags = fcntl(fileDescriptor, F_GETFL)
                guard currentFlags >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                guard fcntl(fileDescriptor, F_SETFL, currentFlags | O_NONBLOCK) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }

            private static func setBlocking(_ fileDescriptor: Int32) throws {
                let currentFlags = fcntl(fileDescriptor, F_GETFL)
                guard currentFlags >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                guard fcntl(fileDescriptor, F_SETFL, currentFlags & ~O_NONBLOCK) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }

            private static func setCloseOnExec(_ fileDescriptor: Int32) throws {
                let currentFlags = fcntl(fileDescriptor, F_GETFD)
                guard currentFlags >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                guard fcntl(fileDescriptor, F_SETFD, currentFlags | FD_CLOEXEC) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }

            private static func setSocketTimeout(_ fileDescriptor: Int32, seconds: TimeInterval) {
                var value = timeval(tv_sec: Int(seconds.rounded(.down)), tv_usec: 0)
                setsockopt(fileDescriptor, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(fileDescriptor, SOL_SOCKET, SO_SNDTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
            }

            private static var streamSocketType: Int32 { Int32(SOCK_STREAM.rawValue) }
        }
    #endif

    private let host: String
    private let port: Int
    private let identity: TerminalServiceTLSIdentity
    private let pairingCoordinator: SpacesDevicePairingCoordinator
    private let pairingStore: any SpacesDevicePairingStoreProtocol
    private let pushNotifier: SpacesDevicePushNotifier
    private let onPairingSucceeded: (@Sendable (SpacesDeviceClientApp) -> Void)?
    private let builtInTerminalSessionTerminator: WorkspaceOrchestrator.BuiltInTerminalSessionTerminator?
    private let builtInTerminalSessionLauncher: WorkspaceOrchestrator.BuiltInTerminalSessionLauncher?
    /// Kills a coding-agent session by its child terminal session id, returning false when the id names
    /// no agent session. Injected because the notify-then-stop flow it performs (`killAgentSession`)
    /// delivers the exited notice through the daemon-owned terminal-send path, which the server cannot
    /// build itself. Nil only in tests or a misconfigured daemon; the `killAgentSession` handler then
    /// reports the endpoint unavailable rather than silently no-op.
    private let agentSessionKiller: (@Sendable (String) throws -> Bool)?
    /// The daemon-side automation operations, routed to the one live automation scheduler. Nil only in
    /// tests or a misconfigured daemon; the automation handlers then report the endpoint unavailable.
    private let automationOperations: AutomationOperations?
    /// The daemon's session search over the agents' own stores. Nil only in tests or a misconfigured
    /// daemon; `searchAgentSessions` then reports the endpoint unavailable.
    private let agentSessionSearchOperations: AgentSessionSearchOperations?
    /// Frozen-core restart hook. Invoked for `.requestDaemonRestart`; the daemon performs its
    /// exec-in-place handoff so running terminals, processes, and agents survive the update.
    private let onRestartRequested: (@Sendable () -> Void)?
    /// Handles `.startDaemonSelfUpdate` and `.setDaemonUpdateChannel`. Nil on a daemon that cannot update
    /// itself, which both commands report as `capabilityMissing`.
    private let selfUpdateController: (any DaemonSelfUpdateControlling)?
    /// Exports a session's current state straight from the live in-process core, or nil when this daemon
    /// hosts no live core for that id. Injected because the cores belong to the daemon, not to this server.
    /// Without it every state read — including the one behind each pane attach — makes the daemon connect to
    /// its own session's subscription socket and export a full frame back over that unix round trip.
    private let liveTerminalSessionStateProvider: LiveTerminalSessionStateProvider?
    /// Catalog entries for the daemon's live in-process cores, injected so the overview (and the other
    /// live-session listings below) can cover the write-behind window before a freshly created session's
    /// lifecycle rows commit. Nil in tests or a misconfigured daemon; the merge then falls back to the
    /// DB-only listing, same as before this provider existed.
    private let liveInMemoryTerminalSessionsProvider: (@Sendable () -> [TerminalSessionCatalogEntry])?
    private let overviewLoaderForTesting: (@Sendable (SpacesDeviceClientApp?) throws -> SpacesDeviceOverviewPayload)?
    /// Resolves the addresses this daemon advertises (to clients in `daemonStatus`, and in pairing links) from
    /// the bound host. Injected so tests can change the reachable address set without touching real interfaces.
    private let advertisedAddressesProvider: @Sendable (String) -> [String]
    private let addressWatchInterval: TimeInterval
    private let agentHookStatusLoader: AgentHookStatusLoader
    private let agentUsageLoader: AgentUsageLoader
    private let agentHookInstallHandler: AgentHookInstallHandler
    private let agentHookTrustHandler: AgentHookTrustHandler
    private let codexSharedServerStopHandler: CodexSharedServerStopHandler
    /// Login-shell probing and config writes can take seconds. Serialize them independently so they
    /// cannot stall terminal controls, overview requests, or the rest of the Device API state queue.
    private let agentHookQueue = DispatchQueue(label: "spaces.device.api.agent-hooks", qos: .userInitiated)
    /// Teardown (commands whose descriptor lane is `.workspaceTeardown`; see
    /// `SpacesDeviceAPICommandDescriptor`) runs seconds or longer: tearing a workspace or project
    /// down stops its processes and terminals, removes git worktrees, and deletes branches. Serialize that
    /// independently of the state queue so it cannot stall every other client's overview polls or
    /// corroboration pings behind it. Serial rather than concurrent because two teardowns in the same
    /// repository would otherwise race on the same git index lock.
    private let workspaceTeardownQueue = DispatchQueue(label: "spaces.device.api.workspace-teardown", qos: .userInitiated)
    /// `.stopWorkspace` (its descriptor lane is `.workspaceStop`; see `SpacesDeviceAPICommandDescriptor`)
    /// waits on the user's stop script to completion. It
    /// gets a queue of its own rather than sharing `workspaceTeardownQueue`: a hung or long-running stop
    /// script for one workspace must never hold up an `.archiveWorkspace`/`.deleteProject` request for
    /// another workspace queued behind it. Serial, like the teardown queue, so explicit stops still
    /// serialize among themselves instead of racing the same workspace's stop state.
    private let workspaceStopQueue = DispatchQueue(label: "spaces.device.api.workspace-stop", qos: .userInitiated)
    /// `.runWorkspaceSetup` (its descriptor lane is `.workspaceSetup`; see `SpacesDeviceAPICommandDescriptor`)
    /// waits on the user's setup script to
    /// completion. It gets a queue of its own rather than sharing `workspaceTeardownQueue`: a hung or
    /// long-running setup script must never hold up an `.archiveWorkspace`/`.deleteProject` request queued
    /// behind it. Serial, like the teardown queue, so two explicit setup re-runs still serialize among
    /// themselves instead of racing the same workspace's setup state.
    private let workspaceSetupQueue = DispatchQueue(label: "spaces.device.api.workspace-setup", qos: .userInitiated)
    /// Arbitrary command sessions wait synchronously for terminal startup, so run them independently of
    /// the shared request queue while retaining serial ordering among explicit starts.
    private let workspaceTerminalLaunchQueue = DispatchQueue(label: "spaces.device.api.workspace-terminal-launch", qos: .userInitiated)

    /// `.createWorkspace` (descriptor lane `.workspaceCreate`) runs `git worktree add`, which checks the
    /// branch out and runs the repository's own `post-checkout` hooks to completion: seconds on a large
    /// repository, longer on a slow volume. Serialize it away from the state queue so it cannot stall
    /// another client's overview polls or a corroboration probe behind it. Serial rather than concurrent
    /// because two creates in the same repository would race on the same git index lock.
    ///
    /// These three project/workspace lanes extend the divert pattern the lanes above already use rather
    /// than restructuring the server so every command runs off the state queue. `handleRequest` is one
    /// exhaustive switch over every command, each arm reaching into queue-confined state directly, so
    /// there is no single seam to move: moving them all at once would change the concurrency semantics of
    /// every command in the API in one step, while these three families are exactly the ones that block on
    /// unbounded git, network, and filesystem work in a user's repository. Running them off the state
    /// queue is safe because the orchestrator's project and workspace lifecycle gates, not the queue,
    /// are what serialize them against teardowns and each other, and each handler opens its own store on
    /// the queue that runs it.
    private let workspaceCreateQueue = DispatchQueue(label: "spaces.device.api.workspace-create", qos: .userInitiated)
    /// `.createProject` and `.previewGitProject` (descriptor lane `.projectClone`) both clone from a git
    /// remote: the preview fetches the repository's `spaces.yaml`, the create clones it in full. Neither
    /// clone has a timeout, so a remote that accepts the connection and never answers holds its handler
    /// for as long as it stays silent. They share one serial queue because both write the same managed
    /// destination directory for a given git URL.
    private let projectCloneQueue = DispatchQueue(label: "spaces.device.api.project-clone", qos: .userInitiated)
    /// `.importProject` and `.exportProject` (descriptor lane `.projectConfigFile`) read and write the
    /// project's `spaces.yaml` inside its working tree (which can be a slow or unresponsive volume) and
    /// an import additionally rewrites every workspace's settings and port assignments under the project
    /// gate. One serial queue for both so an import and an export of the same project cannot interleave
    /// over that file.
    private let projectConfigFileQueue = DispatchQueue(label: "spaces.device.api.project-config-file", qos: .userInitiated)
    /// `terminalTranscript` reads a transcript range and, for a suffix read, replays everything below its
    /// cut through a throwaway vt session to build the state preamble that range is served with: tens of
    /// milliseconds for a multi-megabyte head. Run on the shared state queue that answers overviews and
    /// state reads, one client's scrollback prefetch would stall every other Device API command behind it,
    /// which is the same reason the live transcript trim keeps its own preamble replay off the engine
    /// actor.
    private let terminalTranscriptQueue = DispatchQueue(label: "spaces.device.api.terminal-transcript", qos: .userInitiated)
    /// `listListeningPorts` (descriptor lane `.listeningPorts`) opens every process's descriptor table, a
    /// cost that scales with the machine's process count, so it stays off the shared state queue.
    private let listeningPortsQueue = DispatchQueue(label: "spaces.device.api.listening-ports", qos: .userInitiated)

    /// The fixed queue behind a `SpacesDeviceAPICommandLane`, shared by both transports' dispatch chains.
    /// Covers every lane that has one stored instance; `.terminalControl` and `.workspaceGit` resolve their
    /// queue per request instead (a per-session lane from `terminalControlLanes`, a per-workspace queue
    /// from `workspaceGitQueue(for:)`), and `.mainQueue` is never diverted anywhere, so neither reaches this
    /// table — each caller keeps that resolution explicit at its own call site.
    private func queue(for lane: SpacesDeviceAPICommandLane) -> DispatchQueue {
        switch lane {
        case .agentHook: return agentHookQueue
        case .workspaceTeardown: return workspaceTeardownQueue
        case .workspaceStop: return workspaceStopQueue
        case .workspaceSetup: return workspaceSetupQueue
        case .workspaceTerminalLaunch: return workspaceTerminalLaunchQueue
        case .workspaceCreate: return workspaceCreateQueue
        case .projectClone: return projectCloneQueue
        case .projectConfigFile: return projectConfigFileQueue
        case .terminalTranscript: return terminalTranscriptQueue
        case .listeningPorts: return listeningPortsQueue
        case .terminalControl, .workspaceGit, .mainQueue: preconditionFailure("\(lane) resolves its queue at the call site, not through this table.")
        }
    }

    /// Terminal input and control round trips block on the target session's engine (their descriptor lane
    /// is `.terminalControl`; see `SpacesDeviceAPICommandDescriptor`). They run on a serial lane per
    /// session (`TerminalControlLaneRegistry`)
    /// so a stalled engine holds up only that session's own controls: never another session's, and never
    /// the state queue that answers overviews and state reads.
    private let terminalControlLanes = TerminalControlLaneRegistry()
    /// Serializes every review-comment mutation — `.workspaceReviewCommentUpsert`, `.workspaceReviewCommentDelete`,
    /// and `.workspaceReviewCommentsSend` — against each other, closing a TOCTOU window `revision` checks alone
    /// cannot: a send validates each comment's `revision` and then, several steps later (session/runtime checks,
    /// the terminal-control-socket write, `markReviewCommentsSent`), archives it. Without this queue an upsert
    /// could land in that window — after the send's revision check reads fresh, before its archive runs — and
    /// the send would still write and archive the text it validated, silently losing the concurrent edit even
    /// though every individual `revision` compare was correct at the instant it ran. round-13 Fix 3: all three
    /// operations also run on a terminal-control lane (descriptor lane `.terminalControl`; see
    /// `SpacesDeviceAPICommandDescriptor`) — send because it
    /// shares `.sendTerminalInput`'s control-socket stall risk directly, upsert/delete because a mutation stuck
    /// behind a send holding this queue across that same control-socket round trip must not also hold the
    /// serial state queue hostage, stalling every unrelated request behind one comment save. Each handler
    /// additionally takes this `reviewCommentQueue` for its entire body so nothing here can interleave with
    /// another from validation through archive/write. Nesting `reviewCommentQueue.sync` inside its
    /// terminal-control lane is safe because they are distinct queue objects and nothing on either path
    /// (`SQLiteStore`, `TerminalControlClient.send`, `TerminalSessionPersistence`) dispatches back onto either
    /// queue.
    private let reviewCommentQueue = DispatchQueue(label: "spaces.device.api.review-comments", qos: .userInitiated)
    /// File read/write/diff commands (descriptor lane `.workspaceGit`; see
    /// `SpacesDeviceAPICommandDescriptor`) shell out to `git` and touch the
    /// filesystem, which can take seconds for a large diff. Serialized per workspace (see
    /// `workspaceGitQueue(for:)`) rather than on one shared queue, so a slow diff on one workspace stalls
    /// only that workspace's other requests, never the state queue's pings/overviews or a different
    /// workspace's file read; same-workspace requests still serialize to preserve write ordering.
    /// Not `private`, only so `@testable` tests can assert an entry was (or was not) minted for a given
    /// workspace id; still module-internal, never part of the public API.
    var workspaceGitQueuesByWorkspaceID: [String: DispatchQueue] = [:]

    /// Returns the serial queue for `workspaceID`'s file read/write/diff commands, creating it on first use.
    /// `queue`-confined (see the property doc above). Workspaces are few and long-lived for the life of a
    /// daemon process, so entries are never evicted — the routing chokepoints below (`handleWorkspaceGitRequestAsync`
    /// / `handleWorkspaceGitRequestOnWorkerQueue`) reject an unresolvable workspace id before it ever reaches
    /// here, which is what keeps this dictionary bounded. Once a real workspace is later deleted, its entry
    /// here still persists for the rest of the daemon's process lifetime: eviction would need plumbing into
    /// the deletion path for a payoff that is not product-visible, since real workspaces over a daemon's
    /// life are bounded by actual usage (hundreds at most, each entry just a label and an idle queue). That
    /// remainder is accepted; the check below closes the unbounded case (arbitrary/spoofed ids), which is
    /// the one with no natural bound.
    private func workspaceGitQueue(for workspaceID: String) -> DispatchQueue {
        if let existing = workspaceGitQueuesByWorkspaceID[workspaceID] { return existing }
        let created = DispatchQueue(label: "spaces.device.api.workspace-git.\(workspaceID)", qos: .userInitiated)
        workspaceGitQueuesByWorkspaceID[workspaceID] = created
        return created
    }

    /// Whether `workspaceID` resolves to a real workspace — the same lookup `resolveWorkspaceDirectory`
    /// makes (`store.workspace(id:)`) — checked once at each git-queue routing chokepoint before that
    /// chokepoint mints or looks up `workspaceID`'s entry in `workspaceGitQueuesByWorkspaceID`. A genuine
    /// store-open/query failure propagates normally (this is not a fallback path); only a clean "no such
    /// row" answers `false`.
    private func workspaceExistsForGitQueueRouting(workspaceID: String) throws -> Bool {
        let store = try SQLiteStore(path: DatabaseLocator.defaultPath())
        return try store.workspace(id: workspaceID) != nil
    }

    /// The typed not-found error both `resolveWorkspaceDirectory` (inside the handler) and the git-queue
    /// routing chokepoints (before the handler runs) throw/return for the same condition, so the two stay
    /// worded identically.
    private static func workspaceNotFoundError(workspaceID: String) -> NSError {
        NSError(domain: "SpacesDeviceAPIServer", code: 404, userInfo: [NSLocalizedDescriptionKey: "Workspace '\(workspaceID)' was not found."])
    }

    /// The workspace id a workspace file-read/write/create-directory/rename/delete/diff/file-list/ref-list
    /// request targets, used to route it to its per-workspace serial queue (`workspaceGitQueue(for:)`).
    /// `preconditionFailure`s mirror `handleWorkspaceGitRequest`'s: only these commands ever reach this
    /// accessor.
    private func workspaceGitQueueWorkspaceID(for request: SpacesDeviceAPIRequest) -> String {
        switch request.command {
        case .workspaceFileRead(let payload): return payload.workspaceID
        case .workspaceRevisionFileRead(let payload): return payload.workspaceID
        case .workspaceFileWrite(let payload): return payload.workspaceID
        case .workspaceFileCreateDirectory(let payload): return payload.workspaceID
        case .workspaceFileRename(let payload): return payload.workspaceID
        case .workspaceFileDelete(let payload): return payload.workspaceID
        case .workspaceDiffManifestChunk(let payload): return payload.workspaceID
        case .workspaceDiffManifestRelease(let payload): return payload.workspaceID
        case .workspaceDiffFileChunk(let payload): return payload.workspaceID
        case .workspaceFileList(let payload): return payload.workspaceID
        case .workspaceRefList(let payload): return payload.workspaceID
        default:
            preconditionFailure(
                "Only workspace file-read/write/create-directory/rename/delete/diff/file-list/ref-list commands run on a workspace-git queue.")
        }
    }
    /// Subprocess-per-call, `Sendable` git wrapper used by the workspace-git handlers and by diff-signature
    /// polling, both of which run off the serial state queue.
    private let workspaceGitClient: RemoteWorkspaceGitClient
    /// Manifests retain a compact plan; child transfers retain generated patch files. One short TTL is
    /// refreshed on every range so a healthy remote download survives while abandoned generations do not
    /// retain plan memory or private files indefinitely.
    private let workspaceDiffTransfers = WorkspaceDiffTransferStore(ttl: 120)
    /// Test-visible counters prove a generation enumerates once and later ranges reuse one generated patch.
    /// They intentionally expose no transfer ids, manifest ids, or filesystem paths.
    var workspaceDiffManifestSessionActiveCount: Int { workspaceDiffTransfers.activeManifestCount }
    var workspaceDiffManifestSessionCreationCount: Int { workspaceDiffTransfers.manifestCreationCount }
    var workspaceDiffPatchTransferActiveCount: Int { workspaceDiffTransfers.activePatchCount }
    var workspaceDiffPatchTransferCreationCount: Int { workspaceDiffTransfers.patchCreationCount }
    /// Event-gated producer per subscribed (workspace, ref) scope for `subscribeWorkspaceDiffSignature`,
    /// keyed by `WorkspaceDiffScope`. Entries are `queue`-confined: created on a scope's first subscriber
    /// and removed when its last relay closes (see
    /// `addWorkspaceDiffSignatureSubscriber`/`removeWorkspaceDiffSignatureSubscriber`).
    private var workspaceDiffSignatureSubscriptions: [WorkspaceDiffScope: WorkspaceDiffSignatureSubscription] = [:]
    /// Producer + 2s poll timer per subscribed (workspace, path) scope for `subscribeWorkspaceFileSignature`,
    /// keyed by `WorkspaceFileScope`. Entries are `queue`-confined: created on a scope's first subscriber
    /// and removed when its last relay closes (see
    /// `addWorkspaceFileSignatureSubscriber`/`removeWorkspaceFileSignatureSubscriber`).
    private var workspaceFileSignatureSubscriptions: [WorkspaceFileScope: WorkspaceFileSignatureSubscription] = [:]
    /// Event-gated producer per subscribed workspace for `subscribeWorkspaceFileListSignature`,
    /// keyed by workspace id. Entries are `queue`-confined: created on a workspace's first subscriber
    /// and removed when its last relay closes.
    private var workspaceFileListSignatureSubscriptions: [String: WorkspaceFileListSignatureSubscription] = [:]
    /// The single device-wide producer for `subscribeDeviceResources`. Entries are `queue`-confined:
    /// created on the first subscriber and removed when the last relay closes (see
    /// `addDeviceResourcesSubscriber`/`removeDeviceResourcesSubscriber`), which is what stops all sampling.
    private var deviceResourcesSubscription: DeviceResourcesSubscription?
    /// One `WorkspaceWatch` per workspace id, shared by that workspace's diff-signature and
    /// file-list-signature subscriptions (see `acquireWorkspaceWatch`). An entry is created on a
    /// workspace's first-ever subscriber and then kept for the daemon's life: it is never removed on a
    /// last unsubscribe, only left idle (see `acquireWorkspaceWatch`'s doc comment for why removal is not
    /// safe). `queue`-confined like the subscription dictionaries above, but one-directional: entries are
    /// only ever added here, never taken away.
    private var workspaceWatches: [String: WorkspaceWatch] = [:]
    /// Workspaces whose teardown is running or queued on `workspaceTeardownQueue`, reported on every
    /// overview as `workspaceIDsWithTeardownInFlight`. Guarded by its own lock rather than a queue: it is
    /// written from the teardown queue and read from whichever queue is building an overview, and both
    /// operations are a single set mutation.
    private let workspaceTeardownRegistry = WorkspaceTeardownRegistry()
    /// Serial queue that confines all request dispatch and relay-registry mutation. Internal so the
    /// service-tunnel relay methods (in `SpacesDeviceServiceTunnel.swift`) run on the same queue.
    let queue: DispatchQueue
    #if canImport(Network) && canImport(Security)
        /// Where the `NWListener` runs: accepts and the listener's own state updates, kept off the shared
        /// request queue so a busy daemon still accepts connections (see the accept handler in `start`).
        private let listenerQueue = DispatchQueue(label: "spaces.device.api.listener", qos: .userInitiated)
    #endif
    private let queueKey = DispatchSpecificKey<Void>()
    private let stateLock = NSLock()
    private let terminalLinkTransferAuthorizationTTL: TimeInterval
    private let traceEnabled = ProcessInfo.processInfo.environment["SPACES_DEVICE_API_TRACE"] == "1"
    // Device-overview push (cross-platform): a unix-socket producer that both
    // transports relay, fed by database-change notifications. Owned here so the
    // push logic is shared by the macOS and Linux Device API transports.
    private var overviewStreamServer: DeviceOverviewStreamServer?
    private let overviewStreamQueue = DispatchQueue(label: "spaces.device.overview.stream")
    private var overviewDatabaseChangeObserver: NSObjectProtocol?
    private var overviewDistributedChangeObserver: NSObjectProtocol?
    private var overviewTerminalChangeObserver: NSObjectProtocol?
    private var overviewTerminalDistributedObserver: NSObjectProtocol?
    private var overviewBroadcastScheduled = false
    /// Polls the advertised address set so an interface change (a Mac joining Tailscale) reaches clients
    /// whose overview streams are otherwise idle: the addresses ride in `daemonStatus`, and nothing else
    /// raises an overview broadcast when only they change. Polling instead of watching routing events
    /// keeps one portable path for the macOS and Linux daemons. Both fields are confined to `overviewStreamQueue`.
    private var addressWatchTimer: DispatchSourceTimer?
    private var lastObservedAddresses: [String] = []
    static let defaultAddressWatchInterval: TimeInterval = 15
    static let currentAdvertisedAddresses: @Sendable (String) -> [String] = { SpacesDeviceAPINetworkInterfaces.pairingLinkHosts(boundHost: $0) }
    /// The encoded line and metadata-cleared projection of the last overview actually sent to clients, and
    /// when it was sent. All three are `nil` before the first broadcast (which then always sends, since
    /// there is nothing to compare against) and are confined to `overviewStreamQueue`, same as every other
    /// overview-broadcast field. See `overviewBroadcastDecision`.
    private var lastOverviewBroadcastBytes: Data?
    private var lastOverviewBroadcastProjection: SpacesDeviceOverviewPayload?
    private var lastOverviewBroadcastAt: Date?
    /// Non-nil exactly while a metadata-only change is waiting out `overviewMetadataCoalesceInterval`
    /// before it broadcasts; cancelled and replaced the moment a state change broadcasts immediately
    /// instead (see `evaluateOverviewBroadcast`).
    private var pendingOverviewMetadataBroadcast: DispatchWorkItem?

    #if canImport(Network) && canImport(Security)
        private let networkShaper: NetworkShaper
        private var listener: NWListener?
        private var requestConnections: [ObjectIdentifier: RequestConnection] = [:]
        private var streamRelays: [ObjectIdentifier: StreamRelay] = [:]
        private var streamRelaysClosingAfterFinalSend: Set<ObjectIdentifier> = []
        /// Active service tunnels keyed by request connection. Mutated only on `queue`; the relay methods
        /// live in `SpacesDeviceServiceTunnel.swift` (same module) which is why this is internal.
        var tunnelRelays: [ObjectIdentifier: SpacesDeviceServiceTunnelRelay] = [:]
        /// Tunnel dials currently running on their relay queues. Each pending dial holds a
        /// `maxConcurrentServiceTunnels` cap slot so a burst of opens cannot overshoot the cap while
        /// dials are off-queue. Mutated only on `queue`.
        var pendingTunnelDialCount = 0
    #elseif os(Linux) && canImport(OpenSSL)
        private var linuxServer: LinuxServer?
        /// Count of in-flight service tunnels for the concurrent-tunnel cap. Each Linux tunnel owns a
        /// blocking `handleClient` thread rather than a registry entry, so the cap is a counter mutated on
        /// `queue`.
        private var activeServiceTunnelCount = 0
    #endif
    private var terminalLinkTransferAuthorizations: [String: TerminalLinkTransferAuthorization] = [:]
    private var running = false
    /// When the listener entered its waiting state, cleared whenever it reaches a definite state.
    /// Only the `NWListener` transport reports waiting; `SpacesDeviceAPIListenerHealth` turns a wait
    /// that outlasts its grace period into a not-running verdict for the supervisor's health check.
    private var listenerWaitingSince: Date?
    /// Written on the Device API queue but read from each request connection's own queue (see
    /// `RequestConnection.connectionQueue`), so it is lock-guarded rather than queue-confined.
    private var acceptingRequestsStorage = false
    private var acceptingRequests: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return acceptingRequestsStorage
        }
        set {
            stateLock.lock()
            acceptingRequestsStorage = newValue
            stateLock.unlock()
        }
    }

    public init(
        host: String, port: Int, identity: TerminalServiceTLSIdentity,
        pairingCoordinator: SpacesDevicePairingCoordinator = SpacesDevicePairingCoordinator(), pairingStore: SpacesDevicePairingStore? = nil,
        onPairingSucceeded: (@Sendable (SpacesDeviceClientApp) -> Void)? = nil,
        builtInTerminalSessionTerminator: WorkspaceOrchestrator.BuiltInTerminalSessionTerminator? = nil,
        builtInTerminalSessionLauncher: WorkspaceOrchestrator.BuiltInTerminalSessionLauncher? = nil,
        agentSessionKiller: (@Sendable (String) throws -> Bool)? = nil, automationOperations: AutomationOperations? = nil,
        agentSessionSearchOperations: AgentSessionSearchOperations? = nil, onRestartRequested: (@Sendable () -> Void)? = nil,
        selfUpdateController: (any DaemonSelfUpdateControlling)? = nil
    ) throws {
        self.host = host
        self.port = port
        self.identity = identity
        self.pairingCoordinator = pairingCoordinator
        self.onPairingSucceeded = onPairingSucceeded
        self.builtInTerminalSessionTerminator = builtInTerminalSessionTerminator
        self.builtInTerminalSessionLauncher = builtInTerminalSessionLauncher
        self.agentSessionKiller = agentSessionKiller
        self.automationOperations = automationOperations
        self.agentSessionSearchOperations = agentSessionSearchOperations
        self.onRestartRequested = onRestartRequested
        self.selfUpdateController = selfUpdateController
        self.workspaceGitClient = RemoteWorkspaceGitClient()
        liveTerminalSessionStateProvider = nil
        liveInMemoryTerminalSessionsProvider = nil
        overviewLoaderForTesting = nil
        advertisedAddressesProvider = Self.currentAdvertisedAddresses
        addressWatchInterval = Self.defaultAddressWatchInterval
        agentHookStatusLoader = { AgentHookInstaller.status() }
        agentUsageLoader = { AgentUsageService.shared.readings() }
        agentHookInstallHandler = { try AgentHookInstaller.install($0) }
        agentHookTrustHandler = { try AgentHookInstaller.trust($0) }
        codexSharedServerStopHandler = { AgentHookInstaller.stopCodexSharedServer() }
        let resolvedPairingStore = try pairingStore ?? SpacesDevicePairingStore()
        self.pairingStore = resolvedPairingStore
        pushNotifier = Self.makePushNotifier(
            store: resolvedPairingStore, relay: SpacesDevicePushRelayCurlClient(), scheduler: SpacesDevicePushDispatchScheduler(), identity: identity,
            port: port)
        #if canImport(Network) && canImport(Security)
            networkShaper = NetworkShaper()
        #endif
        terminalLinkTransferAuthorizationTTL = Self.defaultTerminalLinkTransferAuthorizationTTL
        queue = DispatchQueue(label: "spaces.device.api")
        queue.setSpecific(key: queueKey, value: ())
    }

    init(
        host: String, port: Int, identity: TerminalServiceTLSIdentity,
        pairingCoordinator: SpacesDevicePairingCoordinator = SpacesDevicePairingCoordinator(),
        pairingStoreProtocol: any SpacesDevicePairingStoreProtocol, onPairingSucceeded: (@Sendable (SpacesDeviceClientApp) -> Void)? = nil,
        networkEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        builtInTerminalSessionTerminator: WorkspaceOrchestrator.BuiltInTerminalSessionTerminator? = nil,
        builtInTerminalSessionLauncher: WorkspaceOrchestrator.BuiltInTerminalSessionLauncher? = nil,
        agentSessionKiller: (@Sendable (String) throws -> Bool)? = nil, automationOperations: AutomationOperations? = nil,
        agentSessionSearchOperations: AgentSessionSearchOperations? = nil, onRestartRequested: (@Sendable () -> Void)? = nil,
        selfUpdateController: (any DaemonSelfUpdateControlling)? = nil, liveTerminalSessionStateProvider: LiveTerminalSessionStateProvider? = nil,
        liveInMemoryTerminalSessionsProvider: (@Sendable () -> [TerminalSessionCatalogEntry])? = nil,
        terminalLinkTransferAuthorizationTTL: TimeInterval = SpacesDeviceAPIServer.defaultTerminalLinkTransferAuthorizationTTL,
        overviewLoaderForTesting: (@Sendable (SpacesDeviceClientApp?) throws -> SpacesDeviceOverviewPayload)? = nil,
        advertisedAddressesProvider: @escaping @Sendable (String) -> [String] = SpacesDeviceAPIServer.currentAdvertisedAddresses,
        addressWatchInterval: TimeInterval = SpacesDeviceAPIServer.defaultAddressWatchInterval,
        agentHookStatusLoader: @escaping AgentHookStatusLoader = { AgentHookInstaller.status() },
        agentUsageLoader: @escaping AgentUsageLoader = { AgentUsageService.shared.readings() },
        agentHookInstallHandler: @escaping AgentHookInstallHandler = { try AgentHookInstaller.install($0) },
        agentHookTrustHandler: @escaping AgentHookTrustHandler = { try AgentHookInstaller.trust($0) },
        codexSharedServerStopHandler: @escaping CodexSharedServerStopHandler = { AgentHookInstaller.stopCodexSharedServer() },
        workspaceGitClient: RemoteWorkspaceGitClient = RemoteWorkspaceGitClient(),
        pushRelayClient: any SpacesDevicePushRelayClient = SpacesDevicePushRelayCurlClient(),
        pushScheduler: any SpacesDevicePushScheduler = SpacesDevicePushDispatchScheduler()
    ) {
        self.host = host
        self.port = port
        self.identity = identity
        self.pairingCoordinator = pairingCoordinator
        self.pairingStore = pairingStoreProtocol
        pushNotifier = Self.makePushNotifier(
            store: pairingStoreProtocol, relay: pushRelayClient, scheduler: pushScheduler, identity: identity, port: port)
        self.onPairingSucceeded = onPairingSucceeded
        self.builtInTerminalSessionTerminator = builtInTerminalSessionTerminator
        self.builtInTerminalSessionLauncher = builtInTerminalSessionLauncher
        self.agentSessionKiller = agentSessionKiller
        self.automationOperations = automationOperations
        self.agentSessionSearchOperations = agentSessionSearchOperations
        self.onRestartRequested = onRestartRequested
        self.selfUpdateController = selfUpdateController
        self.liveTerminalSessionStateProvider = liveTerminalSessionStateProvider
        self.liveInMemoryTerminalSessionsProvider = liveInMemoryTerminalSessionsProvider
        self.overviewLoaderForTesting = overviewLoaderForTesting
        self.advertisedAddressesProvider = advertisedAddressesProvider
        self.addressWatchInterval = addressWatchInterval
        self.agentHookStatusLoader = agentHookStatusLoader
        self.agentUsageLoader = agentUsageLoader
        self.agentHookInstallHandler = agentHookInstallHandler
        self.agentHookTrustHandler = agentHookTrustHandler
        self.codexSharedServerStopHandler = codexSharedServerStopHandler
        self.workspaceGitClient = workspaceGitClient
        #if canImport(Network) && canImport(Security)
            networkShaper = NetworkShaper(environment: networkEnvironment)
        #endif
        self.terminalLinkTransferAuthorizationTTL = terminalLinkTransferAuthorizationTTL
        queue = DispatchQueue(label: "spaces.device.api")
        queue.setSpecific(key: queueKey, value: ())
    }

    public private(set) var listeningPort: Int = 0

    public var certificateFingerprint: String { identity.certificateFingerprint }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return SpacesDeviceAPIListenerHealth.isRunning(listenerStarted: running, waitingSince: listenerWaitingSince, now: Date())
    }

    /// Live control lanes. Zero once nothing is outstanding, which is what proves the lanes do not
    /// accumulate for sessions that have gone away.
    var terminalControlLaneCountForTesting: Int { terminalControlLanes.laneCountForTesting }

    var requestConnectionCountForTesting: Int {
        #if canImport(Network) && canImport(Security)
            if DispatchQueue.getSpecific(key: queueKey) != nil { return requestConnections.count }
            return queue.sync { requestConnections.count }
        #else
            return 0
        #endif
    }

    func terminalLinkTransferAuthorizationExpirationForTesting(linkID: String) -> Date? {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return terminalLinkTransferAuthorizations[linkID]?.expiresAt }
        return queue.sync { terminalLinkTransferAuthorizations[linkID]?.expiresAt }
    }

    #if canImport(Network) && canImport(Security)
        /// Publishes "this listener is serving" — the port it took and the flags that let it accept — on
        /// the Device API queue. Submitted from the listener's state callback before that callback signals
        /// startup, so it is enqueued ahead of the barrier `start` runs once the signal wakes it.
        private func publishListenerReady(_ listener: NWListener, port readyPort: Int) {
            let listenerID = ObjectIdentifier(listener)
            performOnQueue {
                guard let current = self.listener, ObjectIdentifier(current) == listenerID else { return }
                self.listeningPort = readyPort
                self.acceptingRequests = true
                self.setRunning(true)
            }
        }

        /// Publishes "this listener is no longer serving" on the Device API queue, the queue that owns
        /// `listener` and on which `stopOnQueue` publishes the same flags, so the two orderings cannot
        /// interleave into a stopped server that still reports itself running. Dropping the listener is
        /// part of the publication: it makes the state terminal, so a `.ready` this failure followed can
        /// no longer be re-published by anything holding the same listener, and it is what `start`'s
        /// barrier reads to refuse a listener that died during startup. The listener is cancelled here
        /// because nothing else will: `stopOnQueue` tears down only the listener the server still holds.
        /// The identity guard drops a callback from a listener already torn down or replaced.
        private func publishListenerStopped(_ listener: NWListener) {
            let listenerID = ObjectIdentifier(listener)
            performOnQueue {
                guard let current = self.listener, ObjectIdentifier(current) == listenerID else { return }
                self.acceptingRequests = false
                self.setRunning(false)
                current.cancel()
                self.listener = nil
            }
        }

        /// Starts the waiting clock for a listener that is still the server's, on the queue that owns that
        /// answer. A wait reported before the ready publication lands is recorded all the same and costs
        /// nothing: `SpacesDeviceAPIListenerHealth` reads it only once the listener counts as started, and
        /// the ready publication's `setRunning(true)` clears it.
        private func publishListenerWaiting(_ listener: NWListener) {
            let listenerID = ObjectIdentifier(listener)
            performOnQueue {
                guard let current = self.listener, ObjectIdentifier(current) == listenerID else { return }
                self.markListenerWaiting()
            }
        }

        /// Drops a listener that never reached a serving state `start` could return on. Clearing the
        /// handlers first stops any further callback from this listener, and the identity guard means a
        /// listener some other publication already dropped, or that a later `start` has already replaced,
        /// is left alone.
        private func tearDownStartupListener(_ listener: NWListener) {
            let listenerID = ObjectIdentifier(listener)
            listener.stateUpdateHandler = nil
            listener.newConnectionHandler = nil
            listener.cancel()
            performOnQueue {
                guard let current = self.listener, ObjectIdentifier(current) == listenerID else { return }
                self.listener = nil
            }
        }
    #endif

    public func start(timeout: TimeInterval = 5) throws {
        #if canImport(Network) && canImport(Security)
            let nwPort = try Self.nwPort(port)
            let tlsOptions = NWProtocolTLS.Options()
            let securityOptions = tlsOptions.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(securityOptions, .TLSv12)
            sec_protocol_options_set_peer_authentication_required(securityOptions, false)
            guard let secIdentity = sec_identity_create(identity.identity) else { throw TerminalServiceTLSError.identityImportFailed(errSecParam) }
            sec_protocol_options_set_local_identity(securityOptions, secIdentity)
            let parameters = NWParameters(tls: tlsOptions, tcp: SpacesTCPKeepalive.makeTCPOptions())
            if !SpacesDeviceAPIDefaults.isWildcardHost(host) {
                parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: nwPort)
            }

            let createdListener = try NWListener(using: parameters, on: nwPort)
            let startup = StartupSignal()

            createdListener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                guard self.acceptingRequests else {
                    connection.cancel()
                    return
                }
                self.trace("request_connection_accept peer=\(String(describing: connection.endpoint))")
                let requestConnection = RequestConnection(connection: connection, server: self)
                // Started before it is registered, and on its own queue, so a connection is accepted and
                // read while the shared queue is busy — the corroboration `.ping` arrives on a fresh
                // one-shot connection, and an accept that queued behind inline `.overview` work would
                // defeat answering the ping off that queue. The registry entry, which `stopOnQueue` and
                // the pairing-revoke path read, is still recorded on the shared queue; re-checking
                // `acceptingRequests` there closes the window where a stop lands in between and would
                // otherwise leave this connection unregistered and never cancelled.
                requestConnection.start()
                self.performOnQueue {
                    // Registering a connection whose teardown already ran would leave an entry nothing
                    // removes (see `didTearDownOnDeviceAPIQueue`); registering one that a stop landed on
                    // would leave it outside the sweep `stopOnQueue` already performed. Both checks read
                    // state this queue owns, so the two orderings commute.
                    guard self.acceptingRequests, !requestConnection.didTearDownOnDeviceAPIQueue else {
                        connection.cancel()
                        return
                    }
                    self.requestConnections[ObjectIdentifier(connection)] = requestConnection
                }
            }
            // This handler runs on `listenerQueue`, which is not serialized against `stopOnQueue`, so it
            // publishes no lifecycle state directly: a callback that wrote the flags from here would race
            // a teardown and could leave a stopped server reporting itself running — which the supervisor's
            // health check then never rebuilds — or, after a pairing reset, turn admission back on. Every
            // state instead hops to the Device API queue under a listener-identity guard. Ordering is the
            // point: `listenerQueue` is serial and `performOnQueue` async-enqueues from it (its inline fast
            // path applies only to work already on the Device API queue, which this never is), so the hops
            // land in the order the listener reported them, and `.ready` submits its hop before it signals
            // startup. `start` then fences on that queue before its barrier, so every state emitted up to
            // that point has submitted its hop and the barrier is enqueued behind all of them, which is
            // what lets it read the ordered truth rather than a snapshot. A failure emitted after the fence
            // is genuinely post-startup: it publishes as one, and the supervisor's health loop is what
            // rebuilds on it. Clearing
            // `stateUpdateHandler` in `stopOnQueue` cannot recall a callback the listener queue has already
            // dispatched; nilling `listener` there is what makes such a callback a no-op.
            createdListener.stateUpdateHandler = { [weak self, weak createdListener] state in
                guard let self else { return }
                switch state {
                case .ready:
                    guard let createdListener else { return }
                    // Published before the signal so this hop is enqueued ahead of `start`'s barrier. The
                    // port is read here, on the queue the listener reports from, rather than back in
                    // `start`, so that what the barrier validates is what this state actually carried.
                    self.publishListenerReady(createdListener, port: Int(createdListener.port?.rawValue ?? UInt16(self.port)))
                    startup.signal(.success(()))
                case .failed(let error):
                    if let createdListener { self.publishListenerStopped(createdListener) }
                    startup.signal(.failure(error))
                case .cancelled: if let createdListener { self.publishListenerStopped(createdListener) }
                case .waiting(let error):
                    self.trace("listener_waiting error=\(error)")
                    if let createdListener { self.publishListenerWaiting(createdListener) }
                default: break
                }
            }
            // Recorded on the Device API queue before the listener can call back, so `stopOnQueue` can
            // cancel a listener that is still starting up and so the identity guard above has something
            // to match against from the first callback.
            try syncOnQueue { self.listener = createdListener }
            // The listener runs on a queue of its own for the same reason each request connection does:
            // accepting a connection must not wait on the shared request queue's inline work.
            createdListener.start(queue: listenerQueue)

            if case .failure(let error) = startup.wait(timeout: timeout) ?? .failure(POSIXError(.ETIMEDOUT)) {
                tearDownStartupListener(createdListener)
                throw error
            }
            // Drains `listenerQueue` so every state this listener has already emitted has submitted its
            // hop before the barrier below is enqueued. Without it a `.failed` sitting behind the `.ready`
            // could publish after the barrier passed, and `start` would return success on a listener that
            // is already dead. This cannot deadlock: the state callbacks publish through `performOnQueue`,
            // which async-enqueues from that queue and never waits on this thread.
            listenerQueue.sync {}
            // The barrier. It publishes nothing — every publication already happened on the Device API
            // queue, in the order the listener reported it — and only reads whether this listener is still
            // the server's and still accepting. A `.failed` or `.cancelled` that followed the `.ready` was
            // enqueued ahead of this and dropped the listener; so did a `stop()` or `resetPairingsAndStop()`
            // that landed in the same window. Either way `start` must fail rather than return a success
            // that buries a terminal state, since nothing reports that listener's state again and the
            // supervisor would keep a dead listener alive forever on the strength of this return.
            let isServing = try syncOnQueue { self.listener === createdListener && self.acceptingRequests }
            guard isServing else {
                tearDownStartupListener(createdListener)
                throw POSIXError(.ECANCELED)
            }
        #elseif os(Linux) && canImport(OpenSSL)
            let createdServer = LinuxServer(host: host, port: port, identity: identity, server: self, queue: queue)
            try createdServer.start(timeout: timeout)
            linuxServer = createdServer
            listeningPort = createdServer.listeningPort
            acceptingRequests = true
            setRunning(true)
        #else
            throw POSIXError(.ENOTSUP)
        #endif
        startOverviewStreamServer()
    }

    /// The relay `deviceID` is the id the phone files this daemon under (see `SpacesDevicePushRelayDeviceID`).
    private static func makePushNotifier(
        store: any SpacesDevicePushRegistrationStore, relay: any SpacesDevicePushRelayClient, scheduler: any SpacesDevicePushScheduler,
        identity: TerminalServiceTLSIdentity, port: Int
    ) -> SpacesDevicePushNotifier {
        SpacesDevicePushNotifier(
            relay: relay, scheduler: scheduler,
            relayDeviceID: SpacesDevicePushRelayDeviceID.make(certificateFingerprint: identity.certificateFingerprint, port: port),
            loadRegistrations: { try store.pushRegistrations() },
            // A relay verdict about a capability the phone has since replaced must not erase the new one.
            clearRegistration: { installationID, capability in
                _ = try? store.clearPushRegistration(forInstallationID: installationID, matchingCapability: capability)
            })
    }

    /// Starts the device-overview producer and observes database changes so each
    /// committed write pushes a fresh overview to subscribed clients. Cross-platform
    /// (POSIX socket + NotificationCenter), with the macOS distributed observer
    /// added so cross-process writes (the CLI sharing this profile) are caught too.
    /// Linux cross-process writes are bridged by spacesd into the same in-process
    /// notification.
    private func startOverviewStreamServer() {
        guard overviewStreamServer == nil else { return }
        let server = DeviceOverviewStreamServer(
            socketPath: (try? TerminalServicePaths.deviceOverviewSocketPath()) ?? "", queue: overviewStreamQueue,
            lineProvider: { [weak self] in
                guard let self, let payload = try? self.loadOverview() else { return nil }
                return try? SpacesDeviceOverviewStreamCodec.encodeLine(payload)
            })
        do { try server.start() } catch {
            trace("overview_stream_server_start_error error=\(error)")
            return
        }
        overviewStreamServer = server
        pushNotifier.start()
        startAddressWatch()
        overviewDatabaseChangeObserver = NotificationCenter.default.addObserver(forName: IPCNotification.databaseDidChange, object: nil, queue: nil) {
            [weak self] _ in self?.scheduleOverviewBroadcast()
        }
        // Terminal runtime/title/exit state lives outside the database, so it does not
        // raise databaseDidChange. Observe the dedicated terminal-overview signal so
        // those changes still push a fresh overview to subscribers.
        overviewTerminalChangeObserver = NotificationCenter.default.addObserver(forName: TerminalOverviewSignal.name, object: nil, queue: nil) {
            [weak self] _ in self?.scheduleOverviewBroadcast()
        }
        #if canImport(Network) && canImport(Security)
            overviewDistributedChangeObserver = DistributedNotificationCenter.default().addObserver(
                forName: IPCNotification.databaseDidChange, object: try? IPCNotification.currentObject(), queue: nil
            ) { [weak self] _ in self?.scheduleOverviewBroadcast() }
            // A terminal session hosted in another process (the app) signals overview
            // changes profile-scoped across processes; catch those here too.
            overviewTerminalDistributedObserver = DistributedNotificationCenter.default().addObserver(
                forName: TerminalOverviewSignal.name, object: try? IPCNotification.currentObject(), queue: nil
            ) { [weak self] _ in self?.scheduleOverviewBroadcast() }
        #endif
        // A quiet daemon raises no change, so nothing else would commit an overview: the push notifier would take
        // the first newly blocked agent as its seed (and never buzz for it) and a registered phone's startup
        // resync would wait indefinitely. The first rebuild always commits, since no broadcast precedes it.
        scheduleOverviewBroadcast()
    }

    private func stopOverviewStreamServer() {
        if let overviewDatabaseChangeObserver {
            NotificationCenter.default.removeObserver(overviewDatabaseChangeObserver)
            self.overviewDatabaseChangeObserver = nil
        }
        if let overviewTerminalChangeObserver {
            NotificationCenter.default.removeObserver(overviewTerminalChangeObserver)
            self.overviewTerminalChangeObserver = nil
        }
        if let overviewDistributedChangeObserver {
            #if canImport(Network) && canImport(Security)
                DistributedNotificationCenter.default().removeObserver(overviewDistributedChangeObserver)
            #endif
            self.overviewDistributedChangeObserver = nil
        }
        if let overviewTerminalDistributedObserver {
            #if canImport(Network) && canImport(Security)
                DistributedNotificationCenter.default().removeObserver(overviewTerminalDistributedObserver)
            #endif
            self.overviewTerminalDistributedObserver = nil
        }
        overviewStreamServer?.stop()
        overviewStreamServer = nil
        pushNotifier.stop()
        stopAddressWatch()
        // Confined to `overviewStreamQueue`, same as every other overview-broadcast field: a restart must
        // not compare its first rebuild against state a torn-down server broadcast, which could wrongly
        // skip or defer that first push.
        overviewStreamQueue.async { [weak self] in
            guard let self else { return }
            self.pendingOverviewMetadataBroadcast?.cancel()
            self.pendingOverviewMetadataBroadcast = nil
            self.lastOverviewBroadcastBytes = nil
            self.lastOverviewBroadcastProjection = nil
            self.lastOverviewBroadcastAt = nil
        }
    }

    private func startAddressWatch() {
        let host = host
        let provider = advertisedAddressesProvider
        let timer = DispatchSource.makeTimerSource(queue: overviewStreamQueue)
        // The baseline is taken on the queue the ticks run on, so the first tick compares against it.
        overviewStreamQueue.async { [weak self] in self?.lastObservedAddresses = provider(host) }
        timer.schedule(deadline: .now() + addressWatchInterval, repeating: addressWatchInterval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let current = provider(host)
            guard current != self.lastObservedAddresses else { return }
            self.lastObservedAddresses = current
            self.scheduleOverviewBroadcast()
        }
        addressWatchTimer = timer
        timer.resume()
    }

    private func stopAddressWatch() {
        addressWatchTimer?.cancel()
        addressWatchTimer = nil
    }

    /// Coalesces database-change bursts into one overview rebuild + broadcast decision every 250 ms.
    private func scheduleOverviewBroadcast() {
        overviewStreamQueue.async { [weak self] in
            guard let self, !self.overviewBroadcastScheduled else { return }
            self.overviewBroadcastScheduled = true
            self.overviewStreamQueue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
                guard let self else { return }
                self.overviewBroadcastScheduled = false
                self.evaluateOverviewBroadcast()
            }
        }
    }

    /// Builds the current overview once and decides what to do with it: skip a byte-identical repeat
    /// (the 1 Hz title/cwd tick rebuilds the same overview far more often than anything in it actually
    /// changes), send a real state change immediately, or coalesce a metadata-only change (a live title or
    /// working directory moving) to at most one push per `overviewMetadataCoalesceInterval`. Always runs on
    /// `overviewStreamQueue`, so the fields `overviewBroadcastDecision` compares are read/written without a
    /// lock and a deferred re-evaluation below cannot race a state change that arrives first.
    private func evaluateOverviewBroadcast() {
        guard let payload = try? loadOverview(), let bytes = try? SpacesDeviceOverviewStreamCodec.encodeLine(payload) else { return }
        let projection = Self.overviewStateProjection(payload)
        let now = Date()
        let decision = Self.overviewBroadcastDecision(
            previousBytes: lastOverviewBroadcastBytes, newBytes: bytes, previousProjection: lastOverviewBroadcastProjection,
            newProjection: projection, lastBroadcastAt: lastOverviewBroadcastAt, now: now,
            metadataCoalesceInterval: Self.overviewMetadataCoalesceInterval)
        switch decision {
        case .skip: return
        case .sendNow:
            pendingOverviewMetadataBroadcast?.cancel()
            pendingOverviewMetadataBroadcast = nil
            commitOverviewBroadcast(payload: payload, bytes: bytes, projection: projection, at: now)
        case .deferUntil(let deadline):
            // Already scheduled: a second metadata-only change arriving before the pending trailing push
            // fires does not push the deadline out further, it just gets picked up when the pending
            // evaluation rebuilds the overview fresh.
            guard pendingOverviewMetadataBroadcast == nil else { return }
            let workItem = DispatchWorkItem { [weak self] in
                self?.pendingOverviewMetadataBroadcast = nil
                self?.evaluateOverviewBroadcast()
            }
            pendingOverviewMetadataBroadcast = workItem
            overviewStreamQueue.asyncAfter(deadline: .now() + max(deadline.timeIntervalSince(now), 0), execute: workItem)
        }
    }

    /// Every committed overview also reaches the push notifier, whether or not any client is subscribed:
    /// notifications exist for the phone that is not connected. The notifier reads the full `payload`, not
    /// the projection, because the projection blanks session timestamps that alert keys carry.
    private func commitOverviewBroadcast(payload: SpacesDeviceOverviewPayload, bytes: Data, projection: SpacesDeviceOverviewPayload, at now: Date) {
        lastOverviewBroadcastBytes = bytes
        lastOverviewBroadcastProjection = projection
        lastOverviewBroadcastAt = now
        overviewStreamServer?.broadcast(data: bytes)
        pushNotifier.overviewCommitted(payload)
    }

    /// Identifies one (workspace, ref, lastCommit) diff-signature subscription scope. `refName == nil,
    /// lastCommit == false` (or an empty/whitespace `refName`, normalized to `nil` below) is the
    /// uncommitted-changes scope; a non-nil `refName` is a base-branch review scope whose signature
    /// additionally tracks that ref's merge-base with `HEAD`; `lastCommit == true` is the committed-only
    /// scope, whose signature depends only on `HEAD` itself (see
    /// `SpacesDeviceWorkspaceDiffEngine.scopeSignature`). Three subscriptions to the same workspace but
    /// different scopes get independent producers and socket paths, so an uncommitted, a
    /// base-branch-review, and a last-commit pane on the same workspace never share a signature or a
    /// socket.
    struct WorkspaceDiffScope: Hashable, Sendable {
        let workspaceID: String
        let refName: String?
        let lastCommit: Bool

        init(workspaceID: String, refName: String?, lastCommit: Bool = false) {
            self.workspaceID = workspaceID
            // Shares `SpacesDeviceWorkspaceDiffEngine.normalizedRefName` (same target) rather than
            // duplicating the empty/whitespace-to-nil rule: this scope's identity must normalize a ref
            // exactly the way `buildDiffPlanSnapshot`/`scopeSignature` do, or a blank-ref subscription could resolve to
            // the uncommitted scope here while every pull against that same blank ref fails on the engine
            // side with a merge-base error on an empty argument.
            self.refName = SpacesDeviceWorkspaceDiffEngine.normalizedRefName(refName)
            self.lastCommit = lastCommit
        }
    }

    /// A manifest retains one compact changed-file plan for a streaming Editor generation. Its child patch
    /// transfers retain only generated patch files. One store owns both lifetimes so releasing or expiring
    /// a manifest also removes every child file, including a final range retained for replay.
    final class WorkspaceDiffTransferStore: @unchecked Sendable {
        struct ManifestSession {
            let scope: WorkspaceDiffScope
            let snapshot: SpacesDeviceWorkspaceDiffEngine.DiffPlanSnapshot
            var expiresAt: Date
        }

        struct CreatedManifest {
            let manifestID: String
            let session: ManifestSession
        }

        struct PatchSession {
            let manifestID: String
            let scope: WorkspaceDiffScope
            let relativePath: String
            let scopeSignature: String
            let file: SpacesDeviceWorkspaceDiffFileMetadata
            let outputURL: URL
            let byteCount: Int64
            /// The final range was sent. Keep this one completed file until another file begins so an
            /// ambiguous EOF response can be replayed byte-for-byte without running git again.
            var isComplete: Bool
            var expiresAt: Date
        }

        enum Lookup<T> {
            case found(T)
            case missing
            case mismatched
        }

        /// One store-owned timer drives expiry through `reapExpired`; it never owns transfer state itself.
        /// Keeping the timer behind this small seam lets the lifecycle contract advance a deterministic test
        /// clock without making production cleanup depend on a wall-clock sleep.
        protocol ExpiryReaper: AnyObject {
            func start(interval: TimeInterval, action: @escaping @Sendable () -> Void)
            func stop()
        }

        final class DispatchExpiryReaper: ExpiryReaper {
            private let queue = DispatchQueue(label: "spaces.workspace-diff-transfer-expiry", qos: .utility)
            private var timer: DispatchSourceTimer?

            func start(interval: TimeInterval, action: @escaping @Sendable () -> Void) {
                precondition(timer == nil, "A workspace diff transfer reaper can only be started once.")
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + interval, repeating: interval)
                timer.setEventHandler(handler: action)
                self.timer = timer
                timer.resume()
            }

            func stop() {
                timer?.setEventHandler {}
                timer?.cancel()
                timer = nil
            }

            deinit { stop() }
        }

        private let lock = NSLock()
        private var manifests: [String: ManifestSession] = [:]
        private var patches: [String: PatchSession] = [:]
        private var createdManifestCount = 0
        private var createdPatchCount = 0
        private let ttl: TimeInterval
        private let clock: @Sendable () -> Date
        private let expiryReaper: any ExpiryReaper
        /// A daemon has only a small number of visible Editor generations. Bounding retained plans prevents
        /// an unresponsive remote client from accumulating arbitrary changed-file metadata before TTL fires.
        private static let maximumActiveManifests = 16

        convenience init(ttl: TimeInterval) { self.init(ttl: ttl, clock: { Date() }, reaper: DispatchExpiryReaper()) }

        /// This initializer is internal for deterministic lifecycle tests. Production always uses the
        /// dispatch reaper above; both paths invoke the same `reapExpired` cleanup operation.
        init(ttl: TimeInterval, clock: @escaping @Sendable () -> Date, reaper: any ExpiryReaper) {
            precondition(ttl > 0, "Workspace diff transfer TTL must be positive.")
            self.ttl = ttl
            self.clock = clock
            expiryReaper = reaper
            // Keep the normal 120s lifetime close to its advertised bound without polling every transfer:
            // one daemon-wide timer reaps at most five seconds after an expiry (and proportionally sooner
            // for short test lifetimes).
            let interval = min(5, max(0.05, ttl / 2))
            reaper.start(interval: interval) { [weak self] in
                guard let self else { return }
                self.reapExpired(now: self.clock())
            }
        }

        deinit {
            expiryReaper.stop()
            removeAll()
        }

        func createManifest(scope: WorkspaceDiffScope, snapshot: SpacesDeviceWorkspaceDiffEngine.DiffPlanSnapshot, now: Date = Date())
            -> CreatedManifest
        {
            lock.lock()
            defer { lock.unlock() }
            reapExpiredLocked(now: now)
            while manifests.count >= Self.maximumActiveManifests, let oldest = manifests.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key {
                removeManifestLocked(oldest)
            }
            let manifestID = UUID().uuidString.lowercased()
            let session = ManifestSession(scope: scope, snapshot: snapshot, expiresAt: now.addingTimeInterval(ttl))
            manifests[manifestID] = session
            createdManifestCount += 1
            return CreatedManifest(manifestID: manifestID, session: session)
        }

        func lookupManifest(manifestID: String, scope: WorkspaceDiffScope, now: Date = Date()) -> Lookup<ManifestSession> {
            lock.lock()
            defer { lock.unlock() }
            reapExpiredLocked(now: now)
            guard var session = manifests[manifestID] else { return .missing }
            guard session.scope == scope else { return .mismatched }
            session.expiresAt = now.addingTimeInterval(ttl)
            manifests[manifestID] = session
            return .found(session)
        }

        func releaseManifest(manifestID: String, scope: WorkspaceDiffScope, now: Date = Date()) -> Lookup<Void> {
            lock.lock()
            defer { lock.unlock() }
            reapExpiredLocked(now: now)
            guard let session = manifests[manifestID] else { return .missing }
            guard session.scope == scope else { return .mismatched }
            removeManifestLocked(manifestID)
            return .found(())
        }

        func createPatch(
            manifestID: String, scope: WorkspaceDiffScope, relativePath: String, scopeSignature: String, file: SpacesDeviceWorkspaceDiffFileMetadata,
            outputURL: URL, byteCount: Int64, now: Date = Date()
        ) -> String {
            lock.lock()
            defer { lock.unlock() }
            reapExpiredLocked(now: now)
            // A manifest normally streams files serially. Retain its last completed file for a lost EOF
            // response, but drop it before starting the next file so a generation keeps only active files
            // plus at most one completed transfer artifact.
            for transferID in patches.filter({ $0.value.manifestID == manifestID && $0.value.isComplete }).keys { _ = removePatchLocked(transferID) }
            let transferID = UUID().uuidString.lowercased()
            patches[transferID] = PatchSession(
                manifestID: manifestID, scope: scope, relativePath: relativePath, scopeSignature: scopeSignature, file: file, outputURL: outputURL,
                byteCount: byteCount, isComplete: false, expiresAt: now.addingTimeInterval(ttl))
            createdPatchCount += 1
            return transferID
        }

        func lookupPatch(manifestID: String, transferID: String, scope: WorkspaceDiffScope, relativePath: String, now: Date = Date()) -> Lookup<
            PatchSession
        > {
            lock.lock()
            defer { lock.unlock() }
            reapExpiredLocked(now: now)
            guard var manifest = manifests[manifestID] else { return .missing }
            guard manifest.scope == scope else { return .mismatched }
            guard var patch = patches[transferID] else { return .missing }
            guard patch.manifestID == manifestID, patch.scope == scope, patch.relativePath == relativePath else { return .mismatched }
            manifest.expiresAt = now.addingTimeInterval(ttl)
            patch.expiresAt = now.addingTimeInterval(ttl)
            manifests[manifestID] = manifest
            patches[transferID] = patch
            return .found(patch)
        }

        /// Offset-zero requests intentionally carry no transfer ID. If their response was lost, locate the
        /// already-created child by the manifest-bound path so the retry returns the same first range rather
        /// than allocating another active patch file.
        func lookupPatchForInitialRange(manifestID: String, scope: WorkspaceDiffScope, relativePath: String, now: Date = Date()) -> (
            transferID: String, patch: PatchSession
        )? {
            lock.lock()
            defer { lock.unlock() }
            reapExpiredLocked(now: now)
            guard var manifest = manifests[manifestID], manifest.scope == scope,
                let pair = patches.first(where: {
                    $0.value.manifestID == manifestID && $0.value.scope == scope && $0.value.relativePath == relativePath
                })
            else { return nil }
            var patch = pair.value
            manifest.expiresAt = now.addingTimeInterval(ttl)
            patch.expiresAt = now.addingTimeInterval(ttl)
            manifests[manifestID] = manifest
            patches[pair.key] = patch
            return (pair.key, patch)
        }

        @discardableResult func removePatch(transferID: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return removePatchLocked(transferID)
        }

        /// Marks the final range as replayable. The patch file still belongs to its manifest and is removed
        /// by the next file, explicit cancellation/release, TTL, or daemon shutdown.
        func markPatchComplete(transferID: String, now: Date = Date()) {
            lock.lock()
            defer { lock.unlock() }
            reapExpiredLocked(now: now)
            guard var patch = patches[transferID] else { return }
            patch.isComplete = true
            patch.expiresAt = now.addingTimeInterval(ttl)
            patches[transferID] = patch
        }

        var activeManifestCount: Int {
            lock.lock()
            defer { lock.unlock() }
            reapExpiredLocked(now: Date())
            return manifests.count
        }

        var activePatchCount: Int {
            lock.lock()
            defer { lock.unlock() }
            reapExpiredLocked(now: Date())
            return patches.count
        }

        var manifestCreationCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return createdManifestCount
        }

        var patchCreationCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return createdPatchCount
        }

        func reapExpired(now: Date) {
            lock.lock()
            defer { lock.unlock() }
            reapExpiredLocked(now: now)
        }

        private func removeAll() {
            lock.lock()
            let removedPatches = patches.values
            manifests.removeAll()
            patches.removeAll()
            lock.unlock()
            for patch in removedPatches { removeTransferFile(patch.outputURL) }
        }

        private func reapExpiredLocked(now: Date) {
            for manifestID in manifests.filter({ $0.value.expiresAt <= now }).keys { removeManifestLocked(manifestID) }
            for transferID in patches.filter({ $0.value.expiresAt <= now }).keys { _ = removePatchLocked(transferID) }
        }

        private func removeManifestLocked(_ manifestID: String) {
            manifests.removeValue(forKey: manifestID)
            for transferID in patches.filter({ $0.value.manifestID == manifestID }).keys { _ = removePatchLocked(transferID) }
        }

        @discardableResult private func removePatchLocked(_ transferID: String) -> Bool {
            guard let patch = patches.removeValue(forKey: transferID) else { return false }
            removeTransferFile(patch.outputURL)
            return true
        }

        private func removeTransferFile(_ outputURL: URL) {
            // Each output path is inside its own 0700 UUID directory; deleting that directory releases the
            // private patch and its parent on EOF, explicit cancellation, manifest release, TTL, or shutdown.
            try? FileManager.default.removeItem(at: outputURL.deletingLastPathComponent())
        }
    }

    /// How long a metadata-only overview change (a live title or working directory moving, with no other
    /// row-shaped state changed) may sit un-broadcast before it goes out anyway. Title/cwd are secondary
    /// text next to a stable name ([spec.md](../../../docs/spec.md)), so a few seconds of lag reading them
    /// on another device is invisible, while a real state change (an agent finishing, a bell, a
    /// session starting or ending) still goes out on the 250 ms coalescing window `scheduleOverviewBroadcast`
    /// already used before this constant existed.
    static let overviewMetadataCoalesceInterval: TimeInterval = 5

    /// What `evaluateOverviewBroadcast` should do with a freshly built overview, given what was last sent.
    enum OverviewBroadcastDecision: Equatable {
        /// The encoded overview is byte-identical to the last broadcast: the 1 Hz metadata tick rebuilt the
        /// same overview without anything in it moving.
        case skip
        case sendNow
        /// A metadata-only change inside the coalescing window: re-evaluate at this wall-clock deadline
        /// (`lastBroadcastAt + overviewMetadataCoalesceInterval`) rather than sending now.
        case deferUntil(Date)
    }

    /// Pure decision for one overview broadcast tick. `previousBytes`/`previousProjection` are `nil` before
    /// the first broadcast, which always sends (there is nothing yet to compare against or coalesce behind).
    /// `previousProjection`/`newProjection` are `overviewStateProjection`'s output: the overview with its
    /// purely-metadata fields (`liveTitle`, `workingDirectory`, `sessions[].updatedAt`) cleared, so two
    /// projections compare equal exactly when nothing but that metadata differs between them.
    static func overviewBroadcastDecision(
        previousBytes: Data?, newBytes: Data, previousProjection: SpacesDeviceOverviewPayload?, newProjection: SpacesDeviceOverviewPayload,
        lastBroadcastAt: Date?, now: Date, metadataCoalesceInterval: TimeInterval
    ) -> OverviewBroadcastDecision {
        if let previousBytes, previousBytes == newBytes { return .skip }
        guard let previousProjection, previousProjection == newProjection else { return .sendNow }
        guard let lastBroadcastAt else { return .sendNow }
        let elapsedSinceLastBroadcast = now.timeIntervalSince(lastBroadcastAt)
        guard elapsedSinceLastBroadcast < metadataCoalesceInterval else { return .sendNow }
        return .deferUntil(lastBroadcastAt.addingTimeInterval(metadataCoalesceInterval))
    }

    /// Clears the fields that are secondary display text ([spec.md](../../../docs/spec.md)) rather than
    /// state a client renders a row's status, count, or list membership from: a terminal or coding-agent
    /// row's `liveTitle`, a terminal row's or session's `workingDirectory`, and a session's `updatedAt`
    /// (which a title/cwd refresh moves too, since it stamps the same runtime-state write). Everything else
    /// — run state, agent activity state, bells, session/row membership, `daemonStatus`, automations — is
    /// left untouched, so two projections differing anywhere else is what `overviewBroadcastDecision` reads
    /// as a real state change worth sending immediately.
    static func overviewStateProjection(_ payload: SpacesDeviceOverviewPayload) -> SpacesDeviceOverviewPayload {
        SpacesDeviceOverviewPayload(
            projects: payload.projects, workspaces: payload.workspaces.map(overviewWorkspaceStateProjection),
            sessions: payload.sessions.map(overviewSessionStateProjection), retainedTerminalSessionIDs: payload.retainedTerminalSessionIDs,
            workspaceIDsWithTeardownInFlight: payload.workspaceIDsWithTeardownInFlight, daemonStatus: payload.daemonStatus,
            automations: payload.automations, automationRuns: payload.automationRuns, dismissedAlertKeys: payload.dismissedAlertKeys,
            comeBackLaterFlags: payload.comeBackLaterFlags, savedPromptsRevision: payload.savedPromptsRevision)
    }

    private static func overviewSessionStateProjection(_ session: SpacesDeviceTerminalSessionSummary) -> SpacesDeviceTerminalSessionSummary {
        SpacesDeviceTerminalSessionSummary(
            id: session.id, title: session.title, liveTitle: nil, workingDirectory: "", shell: session.shell, command: session.command,
            state: session.state, backend: session.backend, lifetimePolicy: session.lifetimePolicy, servicePID: session.servicePID,
            childPID: session.childPID, workspaceID: session.workspaceID, workspaceTitle: session.workspaceTitle, projectID: session.projectID,
            projectName: session.projectName, createdAt: session.createdAt, updatedAt: "", isControlAvailable: session.isControlAvailable,
            isSubscriptionAvailable: session.isSubscriptionAvailable, attachmentSnapshot: session.attachmentSnapshot, rowKind: session.rowKind,
            rowSourceID: session.rowSourceID, hasFinalRender: session.hasFinalRender,
            foregroundDetectedAgentKind: session.foregroundDetectedAgentKind, foregroundCommand: session.foregroundCommand, bellAt: session.bellAt,
            bracketedPasteActive: session.bracketedPasteActive)
    }

    private static func overviewWorkspaceStateProjection(_ workspace: SpacesDeviceWorkspaceSummary) -> SpacesDeviceWorkspaceSummary {
        SpacesDeviceWorkspaceSummary(
            id: workspace.id, projectID: workspace.projectID, projectName: workspace.projectName, projectKind: workspace.projectKind,
            branch: workspace.branch, baseBranch: workspace.baseBranch, dir: workspace.dir, isRunning: workspace.isRunning,
            isHidden: workspace.isHidden, isDefault: workspace.isDefault, notes: workspace.notes,
            hasTrackedRuntimeIndicators: workspace.hasTrackedRuntimeIndicators, assignedPorts: workspace.assignedPorts,
            environment: workspace.environment, setupState: workspace.setupState, config: workspace.config, processRows: workspace.processRows,
            codingAgentRows: workspace.codingAgentRows.map(overviewCodingAgentRowStateProjection), pinnedThreads: workspace.pinnedThreads,
            terminalRows: workspace.terminalRows.map(overviewTerminalRowStateProjection))
    }

    private static func overviewCodingAgentRowStateProjection(_ row: SpacesDeviceWorkspaceCodingAgentRow) -> SpacesDeviceWorkspaceCodingAgentRow {
        SpacesDeviceWorkspaceCodingAgentRow(
            id: row.id, workspaceID: row.workspaceID, name: row.name, command: row.command, agentID: row.agentID, sessionID: row.sessionID,
            runState: row.runState, activityState: row.activityState, updatedAt: row.updatedAt, brief: row.brief, briefUpdatedAt: row.briefUpdatedAt,
            canStop: row.canStop, liveTitle: nil, pinID: row.pinID, pinUnavailableReason: row.pinUnavailableReason)
    }

    private static func overviewTerminalRowStateProjection(_ row: SpacesDeviceWorkspaceTerminalRow) -> SpacesDeviceWorkspaceTerminalRow {
        SpacesDeviceWorkspaceTerminalRow(
            id: row.id, workspaceID: row.workspaceID, title: row.title, workingDirectory: "", sessionID: row.sessionID, runState: row.runState,
            canOpenTerminal: row.canOpenTerminal, canStop: row.canStop, liveTitle: nil)
    }

    /// Pure decision for whether the per-file signature poll timer's `tick`th invocation (1-indexed, one per
    /// 2s fire) should broadcast a frame: whenever the computed signature changed, or unconditionally every
    /// 10th tick (~20s) as a keepalive. The keepalive is disconnect detection, not a convenience: the Linux
    /// relay loop (`relayLinuxSubscription`) blocks on a plain `read()` of this scope's producer socket, and
    /// a TLS client disconnecting does not wake that read — only a subsequent write failing does. Forcing a
    /// frame at least every ~20s guarantees `writeTLSResponse` runs often enough to notice a dead peer and
    /// unwind the loop, which is what actually releases the subscriber slot, poll timer, and relay thread
    /// (see `WorkspaceFileSignatureSubscription`, the one producer still on a poll timer; the diff and
    /// file-list producers get the same ~20s liveness guarantee from a real keepalive timer instead, since
    /// they no longer poll on a fixed tick). Extracted as a free function, free of that class's mutable
    /// state, so the cadence is testable without a TLS harness.
    static func workspaceDiffSignatureKeepaliveShouldBroadcast(tick: Int, changed: Bool) -> Bool { changed || tick % 10 == 0 }

    /// Pure decision for whether a terminal `subscribe` relay owes its client a keepalive: true once
    /// `intervalNanoseconds` have elapsed since that relay last wrote anything (a real frame or a previous
    /// keepalive). A terminal that nobody is typing into produces no frames, so without this the stream is
    /// byte-identical to one whose transport has silently died and the client keeps rendering a frozen
    /// screen (see `TerminalStreamLiveness`). Extracted free of relay state so the cadence is testable
    /// without a TLS harness or a live session. Both the Darwin and the Linux relay ask this question.
    static func terminalStreamKeepaliveIsDue(nowUptimeNanoseconds: UInt64, lastWriteUptimeNanoseconds: UInt64, intervalNanoseconds: UInt64) -> Bool {
        // Uptime clocks are monotonic, so `now` can only be behind a recorded write if a write was stamped
        // by a caller that read the clock slightly later; treat that as "just wrote".
        guard nowUptimeNanoseconds >= lastWriteUptimeNanoseconds else { return false }
        return nowUptimeNanoseconds - lastWriteUptimeNanoseconds >= intervalNanoseconds
    }

    /// `TerminalStreamLiveness.keepaliveIntervalSeconds` in the units both relay paths compare in.
    static let terminalStreamKeepaliveIntervalNanoseconds = UInt64(TerminalStreamLiveness.keepaliveIntervalSeconds * 1_000_000_000)

    /// Substituted for `signatureProvider`'s result whenever it returns `nil` (most commonly: the workspace
    /// was deleted while a pane stayed subscribed to it), so the poll timer's cadence logic always has a
    /// signature to compare rather than treating "the provider failed" as "stop broadcasting altogether."
    /// Without this, a provider failure would silently stop even the keepalive, reintroducing the Linux
    /// relay leak the keepalive exists to prevent: a relay blocked reading a producer that has gone
    /// permanently silent never gets the write that would surface its dead TLS peer. This sentinel can never
    /// collide with a real signature, which is always a sha256 hex digest; its one broadcast on the
    /// transition into "unavailable" is also the correct signal for a live client, whose re-pull of
    /// `workspaceDiffManifestChunk` then surfaces the workspace's actual 404.
    static let workspaceDiffSignatureUnavailableSentinel = "unavailable"

    /// Same rationale as `workspaceDiffSignatureUnavailableSentinel`, but for the workspace-wide
    /// file-membership stream. `workspaceFileList`-derived signatures are also sha256 hex digests,
    /// so this non-hex sentinel cannot collide with a real signature and keeps the keepalive cadence
    /// alive through provider failures instead of silently freezing the producer.
    static let workspaceFileListSignatureUnavailableSentinel = "unavailable"

    /// How long `WorkspaceDiffSignatureSubscription`/`WorkspaceFileListSignatureSubscription` wait after a
    /// provider failure (a git timeout or spawn failure, not a workspace deletion) before retrying on their
    /// own, with no file-system event required. Both subscriptions are event-gated with no ordinary poll
    /// timer, so without this a failure would sit behind the unavailable sentinel until the next real
    /// touched-repository event, with the 20s keepalive only re-broadcasting that same stale sentinel.
    static let unavailableRetryIntervalSeconds: TimeInterval = 5

    /// Producer for one (workspace, ref) scope's `subscribeWorkspaceDiffSignature` stream. Recomputes are
    /// event-gated: this subscription registers with the workspace's shared `WorkspaceWatch` (see
    /// `acquireWorkspaceWatch`) and recomputes only when a debounced firing hands it a touched-repository
    /// set, instead of polling git on a timer. The producer (a reused `DeviceOverviewStreamServer`), the
    /// keepalive timer, and every recompute all run on `streamQueue`, never on the shared serial state
    /// `queue`, so a slow `git status` can never stall request dispatch. `streamQueue` is a dedicated
    /// serial queue created per scope (see `addWorkspaceDiffSignatureSubscriber`), never shared across
    /// scopes: a wedged repository's git calls (bounded by the 30s per-command timeout, not instant)
    /// degrade only that scope's own recompute, keepalive, and socket-accept cadence, never another
    /// subscribed scope's, mirroring the per-workspace git queue (`workspaceGitQueue`) used for
    /// `workspaceFileRead`/`Write`/`Diff` requests. `subscriberCount` is the one exception: it is
    /// read/written only from `addWorkspaceDiffSignatureSubscriber`/`removeWorkspaceDiffSignatureSubscriber`,
    /// both confined to `queue`.
    ///
    /// The keepalive timer (20s) does no git work: it simply re-broadcasts whatever the last computed
    /// signature was, so a Linux relay blocked on a plain socket `read()` still gets a write often enough
    /// to notice a dead peer, exactly as the old 2s poll timer's every-10th-tick keepalive did (see
    /// `workspaceDiffSignatureKeepaliveShouldBroadcast`'s doc comment, still used unchanged by the
    /// per-file signature stream below, which stays on its own poll timer). A real timer at the actual
    /// desired cadence needs no derived tick counting, so this producer does not call that function.
    ///
    /// `signatureProvider` returning nil (the subscribed workspace was deleted) substitutes
    /// `workspaceDiffSignatureUnavailableSentinel`, broadcast exactly once on the transition into
    /// unavailability like any other signature change; the keepalive timer then keeps re-sending that
    /// sentinel every 20s with no further recompute.
    ///
    /// Watcher failure: if the workspace's `WorkspaceWatch` cannot start (or a retried start still fails),
    /// this subscription still computes its one initial signature (so the first load works), records the
    /// error text in `liveRefreshError`, and never recomputes again on its own, since a failed watch never
    /// fires a touched-repository event. Every frame this subscription sends until it is torn down and
    /// re-created (a fresh subscribe, which retries the watch) carries that same error text.
    final class WorkspaceDiffSignatureSubscription: @unchecked Sendable {
        /// Shares the latest computed signature and live-refresh error between the recompute paths (which
        /// compute and record them) and `lineProvider` (which builds the broadcast frame from them). A
        /// plain class rather than closure-captured vars so `lineProvider` (owned by `server`, in turn
        /// owned by `self`) can hold a reference to it directly instead of through `self`: capturing `self`
        /// here would create `self` -> `server` -> `lineProvider` -> `self`, a retain cycle this box exists
        /// to avoid.
        ///
        /// Confined to `streamQueue`: the install step, every touched-event recompute, and the keepalive
        /// timer's read all run there, so a plain var needs no lock.
        private final class LatestSignatureBox: @unchecked Sendable {
            var signature: String?
            var liveRefreshError: String?
        }

        let socketPath: String
        let server: DeviceOverviewStreamServer
        private let scope: WorkspaceDiffScope
        private let watch: WorkspaceWatch
        private let streamQueue: DispatchQueue
        private let signatureProvider: @Sendable (WorkspaceDiffScope, RepositoryTouchedSet, RepositoryContributionCache) -> String?
        private let contributionCache = RepositoryContributionCache()
        private let keepaliveTimer: DispatchSourceTimer
        private let latestSignatureBox = LatestSignatureBox()
        /// See `scheduleOrCancelUnavailableRetry`'s doc comment. An init parameter (production default
        /// `SpacesDeviceAPIServer.unavailableRetryIntervalSeconds`) rather than a hardcoded constant so a
        /// test can shrink it, the same way `WorkspaceWatch`'s `debounceInterval`/`debounceCeiling` are
        /// parameterized for tests without changing production behavior.
        private let unavailableRetryInterval: TimeInterval
        /// Confined to `streamQueue`, same as `watchToken`. Non-nil exactly while a provider failure is
        /// awaiting its one-shot retry; cancelled and cleared the moment a recompute succeeds or this
        /// subscription is torn down.
        private var unavailableRetryWorkItem: DispatchWorkItem?
        /// Last signature actually broadcast. Compared only on `streamQueue`, so it needs no lock. Starts
        /// nil, so the install step's own initial compute always "changes" and broadcasts once.
        private var lastBroadcastSignature: String?
        private var lastBroadcastLiveRefreshError: String?
        /// Set once the install step (dispatched from `start()`) registers with `watch`; used by `stop()`
        /// to unsubscribe. Nil only in the brief window between `start()` returning and that dispatched
        /// step running.
        private var watchToken: UUID?
        /// `queue`-confined; see the type doc above.
        var subscriberCount = 0

        init(
            scope: WorkspaceDiffScope, socketPath: String, streamQueue: DispatchQueue, watch: WorkspaceWatch,
            signatureProvider: @escaping @Sendable (WorkspaceDiffScope, RepositoryTouchedSet, RepositoryContributionCache) -> String?,
            unavailableRetryInterval: TimeInterval = SpacesDeviceAPIServer.unavailableRetryIntervalSeconds
        ) {
            self.socketPath = socketPath
            self.scope = scope
            self.watch = watch
            self.streamQueue = streamQueue
            self.signatureProvider = signatureProvider
            self.unavailableRetryInterval = unavailableRetryInterval
            let latestSignatureBox = latestSignatureBox
            server = DeviceOverviewStreamServer(
                socketPath: socketPath, queue: streamQueue,
                lineProvider: {
                    let signature = latestSignatureBox.signature ?? SpacesDeviceAPIServer.workspaceDiffSignatureUnavailableSentinel
                    return try? SpacesDeviceWorkspaceDiffSignatureStreamCodec.encodeLine(
                        SpacesDeviceWorkspaceDiffSignatureFrame(
                            workspaceID: scope.workspaceID, refName: scope.refName, lastCommit: scope.lastCommit, scopeSignature: signature,
                            liveRefreshError: latestSignatureBox.liveRefreshError))
                })
            let timer = DispatchSource.makeTimerSource(queue: streamQueue)
            timer.schedule(deadline: .now() + .seconds(20), repeating: .seconds(20))
            keepaliveTimer = timer
            timer.setEventHandler { [weak self] in self?.server.broadcast() }
        }

        func start() throws {
            do { try server.start() } catch {
                // A dispatch source must never be released while suspended (`keepaliveTimer` is created
                // suspended above and only resumed on success) -- releasing one traps in libdispatch. Arm
                // then immediately cancel it so this subscription can be discarded safely after an ordinary
                // setup error (e.g. the socket path could not be unlinked/bound).
                keepaliveTimer.resume()
                keepaliveTimer.cancel()
                throw error
            }
            keepaliveTimer.resume()
            // Registering with `watch` runs its install (repository-map discovery, ignore-set reads, and
            // the underlying `FileSystemWatcher`'s own setup) synchronously on `watch`'s own queue; hopping
            // to `streamQueue` first keeps that work off the server's shared `queue`, which is what calls
            // `start()` from `addWorkspaceDiffSignatureSubscriber`.
            streamQueue.async { [weak self] in self?.installWatchAndComputeInitialSignature() }
        }

        private func installWatchAndComputeInitialSignature() {
            subscribeToWatch()
            recomputeAndMaybeBroadcast(touched: .recomputeAll)
        }

        /// Subscribes (or, from `retryWatch()`, re-subscribes) to `watch`, storing the new token and the
        /// install's start error. Must run on `streamQueue`. `guard let self` rather than `self?.` inside
        /// the nested block: the Linux toolchain rejects a Sendable closure that reads the outer weak
        /// `self` var (a captured var in concurrent code).
        private func subscribeToWatch() {
            let (token, startError) = watch.subscribe { [weak self] touched in
                guard let self else { return }
                self.streamQueue.async { self.handleTouched(touched) }
            }
            watchToken = token
            latestSignatureBox.liveRefreshError = startError
        }

        /// Re-attempts the watch install for an existing subscription that a joining subscriber just found
        /// unhealthy. Bumping `subscriberCount` alone (the ordinary join path in
        /// `addWorkspaceDiffSignatureSubscriber`) never retries anything: `WorkspaceWatch.subscribe`, the
        /// call that actually re-attempts a failed install, only runs when a NEW subscription object is
        /// constructed, which happens only for the first subscriber to a scope. Unsubscribes the current
        /// token, re-subscribes with the same handler (retrying the install exactly as a fresh subscription
        /// would), and recomputes so the joining client's connect-time frame, and every attached client's
        /// next frame, reflects the outcome. A healthy subscription is left alone (the check runs on
        /// `streamQueue`, where `latestSignatureBox` is confined, rather than being read synchronously from
        /// the server's shared `queue`, which would stall that queue behind an in-flight recompute).
        func retryWatch() {
            streamQueue.async { [weak self] in
                guard let self, self.latestSignatureBox.liveRefreshError != nil else { return }
                // Subscribe the new handler BEFORE unsubscribing the old token, not after: with only one
                // subscriber attached, unsubscribing first would drop `WorkspaceWatch`'s own subscriber
                // count to zero, running its full zero-subscriber teardown (stopping the watcher and
                // discarding `repositories`/`ignoreSets`/`classifiedDirectories`) only to immediately
                // reinstall everything from scratch on the very next line. `subscribe` already reinstalls
                // whenever `lastStartErrorText != nil` regardless of the count, so subscribing first gets
                // the same retried install without paying for a full teardown-then-rebuild cycle in
                // between; this ordering changes only when the old token is dropped, not whether the retry
                // itself happens.
                let previousToken = self.watchToken
                self.subscribeToWatch()
                if let previousToken { self.watch.unsubscribe(previousToken) }
                self.recomputeAndMaybeBroadcast(touched: .recomputeAll)
            }
        }

        private func handleTouched(_ touched: WorkspaceWatch.Touched) {
            // Re-read the watch's current health on every firing, not just at install: a later failure
            // (e.g. a Linux `addPaths` call hitting the inotify watch limit) must still reach the next
            // frame, and a later recovery must clear a stale error back to nil.
            latestSignatureBox.liveRefreshError = watch.currentStartError()
            recomputeAndMaybeBroadcast(touched: RepositoryTouchedSet(all: touched.all, directories: touched.directories))
        }

        private func recomputeAndMaybeBroadcast(touched: RepositoryTouchedSet) {
            let result = signatureProvider(scope, touched, contributionCache)
            latestSignatureBox.signature = result ?? SpacesDeviceAPIServer.workspaceDiffSignatureUnavailableSentinel
            broadcastIfChanged()
            scheduleOrCancelUnavailableRetry(succeeded: result != nil)
        }

        /// This subscription has no ordinary poll timer: every recompute is gated on a `WorkspaceWatch`
        /// firing. A nil `signatureProvider` result (a git timeout or spawn failure, not a workspace
        /// deletion, which the caller refuses before ever subscribing) would otherwise sit cached behind the
        /// unavailable sentinel until the next real file-system event, with the 20s keepalive only
        /// re-broadcasting that same stale sentinel forever. This one-shot timer is the exception path for a
        /// FAILING PROVIDER, not a recurring poll: armed only after a failed recompute, re-armed on every
        /// following failure, and cancelled the moment a recompute succeeds or the subscription tears down
        /// (see `stop()`), so a healthy subscription never runs it at all.
        private func scheduleOrCancelUnavailableRetry(succeeded: Bool) {
            unavailableRetryWorkItem?.cancel()
            unavailableRetryWorkItem = nil
            guard !succeeded else { return }
            let workItem = DispatchWorkItem { [weak self] in self?.recomputeAndMaybeBroadcast(touched: .recomputeAll) }
            unavailableRetryWorkItem = workItem
            streamQueue.asyncAfter(deadline: .now() + unavailableRetryInterval, execute: workItem)
        }

        /// Broadcasts when the (signature, liveRefreshError) pair moved since the last broadcast, not the
        /// signature alone: a watch retry that succeeds without the signature changing must still reach
        /// every attached client so the page can clear its notice.
        private func broadcastIfChanged() {
            let signature = latestSignatureBox.signature
            let liveRefreshError = latestSignatureBox.liveRefreshError
            guard signature != lastBroadcastSignature || liveRefreshError != lastBroadcastLiveRefreshError else { return }
            lastBroadcastSignature = signature
            lastBroadcastLiveRefreshError = liveRefreshError
            server.broadcast()
        }

        func stop() {
            keepaliveTimer.cancel()
            server.stop()
            // Deferred to `streamQueue`, strong `self` capture (not weak): `installWatchAndComputeInitialSignature`
            // may still be enqueued ahead of this block (it is dispatched from `start()` onto the same
            // serial queue), so reading `watchToken` here rather than synchronously in `stop()` avoids a
            // cross-queue race with that install step setting it; the strong capture guarantees this
            // cleanup still runs (and the watch subscription is not leaked) even once every other strong
            // reference to this subscription is gone. The pending unavailable-retry work item, if any, is
            // cancelled here too, on the same queue it was scheduled from, so a retry never fires (and never
            // calls `signatureProvider`) after teardown.
            streamQueue.async {
                self.unavailableRetryWorkItem?.cancel()
                self.unavailableRetryWorkItem = nil
                if let watchToken = self.watchToken { self.watch.unsubscribe(watchToken) }
            }
        }
    }

    /// Returns the `WorkspaceWatch` shared by every diff-signature and file-list-signature subscription for
    /// `workspaceID`, creating it on first use and reusing the same instance for every subscription after
    /// that, for the rest of the daemon's life: this map only ever grows, one entry per workspace that has
    /// EVER had a subscriber, never shrinking again once created.
    ///
    /// An earlier version removed an entry once its watch's subscriber count reached zero, releasing the
    /// idle watch for the (small) memory an idle `WorkspaceWatch` holds. That removal could not be made
    /// safe: it has to run on TWO different queues to be correct (this server's `queue`, where the map
    /// lives, and `WorkspaceWatch`'s own internal queue, where its subscriber count is the only accurate
    /// source of "should this entry still exist"), and every attempt to bridge that gap left a window where
    /// the release, already past its zero-subscriber check, races a brand-new subscription's `subscribe()`
    /// landing on the watch's queue: the release wins, removes the (now no-longer-idle) map entry, and a
    /// THIRD subscription then finds nothing there and installs a second, fully redundant watch alongside
    /// the one the second subscription is still actively using. A reservation state closes one instance of
    /// that race but not the next: the release can equally land between this function returning a
    /// zero-subscriber watch and the new subscription's own `subscribe()` call, which runs later, on ITS
    /// caller's queue, not this one.
    ///
    /// Keeping the entry forever sidesteps the whole class of race by removing the need for cross-queue
    /// coordination at all: `subscribe()` already reinstalls whenever `watcher == nil` (the exact state an
    /// idle, zero-subscriber watch is left in by `unsubscribe`'s own teardown, see its doc comment), so an
    /// idle entry costs one serial `DispatchQueue` and a handful of now-empty collections until the next
    /// stream for that workspace subscribes, and the entry count is bounded by the number of distinct
    /// workspaces ever opened in this daemon's lifetime, not by how many streams have come and gone. Must
    /// run on `queue`.
    private func acquireWorkspaceWatch(workspaceID: String, workspaceDir: String) -> WorkspaceWatch {
        if let existing = workspaceWatches[workspaceID] { return existing }
        let watch = WorkspaceWatch(workspaceRoot: workspaceDir, gitClient: workspaceGitClient)
        workspaceWatches[workspaceID] = watch
        return watch
    }

    /// Registers one subscriber for `scope`'s diff-signature stream, creating its producer on the first
    /// subscriber and returning its socket path either way. Must run on `queue`.
    private func addWorkspaceDiffSignatureSubscriber(scope: WorkspaceDiffScope) throws -> String {
        if let existing = workspaceDiffSignatureSubscriptions[scope] {
            existing.subscriberCount += 1
            // Bumping `subscriberCount` alone is not a retry: `WorkspaceWatch.subscribe` (the call that
            // re-attempts a failed install) runs only when a NEW subscription object is constructed, which
            // happens only for the first subscriber to a scope. The Mac host's Retry action stops the old
            // stream and opens a new one back to back, so whether this join lands before or after the old
            // stream's disconnect has already torn this subscription down to zero (which WOULD retry, via
            // a fresh subscription on the next call) is a race this method does not control. Retrying
            // explicitly whenever the existing subscription's last frame carried a live-refresh error
            // covers the case where that teardown has not landed yet.
            existing.retryWatch()
            return existing.socketPath
        }
        let socketPath = try TerminalServicePaths.workspaceDiffSignatureSocketPath(
            workspaceID: scope.workspaceID, refName: scope.refName, lastCommit: scope.lastCommit)
        let store = try SQLiteStore(path: DatabaseLocator.defaultPath())
        guard let workspace = try store.workspace(id: scope.workspaceID) else {
            throw NSError(
                domain: "SpacesDeviceAPIServer", code: 404, userInfo: [NSLocalizedDescriptionKey: "Workspace '\(scope.workspaceID)' was not found."])
        }
        // Dedicated per-scope queue, never shared with any other scope's subscription: a wedged repository's
        // git calls (up to 30s, per the git-command timeout) must degrade only this scope's recompute,
        // keepalive, and producer-socket accept, never another scope's. See the type doc on
        // `WorkspaceDiffSignatureSubscription`.
        let streamQueue = DispatchQueue(
            label: "spaces.workspace-diff-signature.\(scope.workspaceID).\(scope.lastCommit ? "last-commit" : (scope.refName ?? "uncommitted"))")
        let watch = acquireWorkspaceWatch(workspaceID: scope.workspaceID, workspaceDir: workspace.dir)
        let subscription = WorkspaceDiffSignatureSubscription(
            scope: scope, socketPath: socketPath, streamQueue: streamQueue, watch: watch,
            signatureProvider: { [weak self] scope, touched, cache in
                try? self?.computeWorkspaceDiffScopeSignature(scope: scope, touched: touched, contributionCache: cache)
            })
        // A failed `start()` here leaves `watch` in the map exactly as an idle, ordinary
        // zero-subscriber watch would: no cleanup call, since none is needed (see `acquireWorkspaceWatch`'s
        // doc comment).
        try subscription.start()
        subscription.subscriberCount = 1
        workspaceDiffSignatureSubscriptions[scope] = subscription
        return socketPath
    }

    /// Releases one subscriber for `scope`, tearing its producer down once the count reaches zero. There is
    /// no explicit unsubscribe command by design; a relay's connection closing is the only unsubscribe.
    /// Must run on `queue`.
    private func removeWorkspaceDiffSignatureSubscriber(scope: WorkspaceDiffScope) {
        guard let subscription = workspaceDiffSignatureSubscriptions[scope] else { return }
        subscription.subscriberCount -= 1
        guard subscription.subscriberCount <= 0 else { return }
        subscription.stop()
        workspaceDiffSignatureSubscriptions.removeValue(forKey: scope)
        // `workspaceWatches[scope.workspaceID]` is left in place: see `acquireWorkspaceWatch`'s doc
        // comment for why this map only ever grows.
    }

    /// Resolves `scope`'s workspace to its checkout directory and computes its `scopeSignature`
    /// (`SpacesDeviceWorkspaceDiffEngine.scopeSignature`), folding in `scope.refName`'s merge-base when
    /// present. Used by the diff-signature subscription's event-gated recompute, which calls this on that
    /// scope's own dedicated `streamQueue` (see `addWorkspaceDiffSignatureSubscriber`), a queue with no
    /// `RequestContext` of its own, so this opens its own `SQLiteStore` rather than sharing one, per the
    /// confinement rule: a store belongs to the queue that opened it.
    private func computeWorkspaceDiffScopeSignature(
        scope: WorkspaceDiffScope, touched: RepositoryTouchedSet, contributionCache: RepositoryContributionCache
    ) throws -> String {
        let store = try SQLiteStore(path: DatabaseLocator.defaultPath())
        guard let workspace = try store.workspace(id: scope.workspaceID) else {
            throw NSError(
                domain: "SpacesDeviceAPIServer", code: 404, userInfo: [NSLocalizedDescriptionKey: "Workspace '\(scope.workspaceID)' was not found."])
        }
        return try SpacesDeviceWorkspaceDiffEngine.scopeSignature(
            workspaceDir: workspace.dir, refName: scope.refName, lastCommit: scope.lastCommit, gitClient: workspaceGitClient,
            contributionCache: contributionCache, touched: touched)
    }

    /// Refuses `scope` before either subscribe transport (macOS `NWConnection` relay, Linux TLS relay)
    /// registers a diff-signature subscription for it, when its workspace directory is not a git
    /// repository. Without this, subscribing against a non-git workspace would sit in
    /// `WorkspaceDiffSignatureSubscription` silently producing nothing (`signatureProvider`
    /// swallows its own errors via `try?`), leaving the client to read "unavailable" with no renderable
    /// reason instead of the same typed refusal `handleWorkspaceDiffManifestRequest` gives for the same case. Opens
    /// its own `SQLiteStore`, matching `computeWorkspaceDiffScopeSignature`'s confinement rule, since callers
    /// run on `queue` before any per-scope `streamQueue` (and thus any `RequestContext`) exists yet.
    ///
    /// This runs synchronously on `queue`, the server's single serial state queue, shared by pings and
    /// every other client's requests, rather than hopping to the per-workspace git queue the way
    /// `handleWorkspaceDiffManifestRequest` and the diff-signature recompute do for their own git work. That is a
    /// deliberate, bounded exception: `isRepo`'s `rev-parse --is-inside-work-tree` probe runs on
    /// `metadataCommandTimeout` (2s), and if that expires against a stalled workspace filesystem,
    /// `runGitAndCapture` still bounds its post-timeout pipe drain to `drainGrace` (2s) rather than blocking
    /// on a lingering descendant — so the worst-case hold on `queue` is ~4s, only while the workspace's
    /// filesystem is actually hung at subscribe time. A healthy local worktree answers in milliseconds, and
    /// the stall self-heals the moment the timeout fires; it does not compound across subscribe calls.
    /// Fixing this properly would mean async-ifying subscription registration on both transports (the
    /// macOS `NWConnection` relay and the Linux `handleClient` return shape) so it can hop to the
    /// per-workspace queue and back before registering — a shape change to both transports to shave a
    /// bounded, self-healing ~4s edge case, which is disproportionate to the risk. For the same reason,
    /// this deliberately does NOT also probe `scope.refName`'s resolvability (see
    /// `SpacesDeviceWorkspaceDiffEngine.assertRefIsResolvable`) — that would add a second synchronous git
    /// subprocess call to this same bounded blocking window; an unresolvable ref instead surfaces
    /// correctly once `handleWorkspaceDiffManifestRequest`'s own check runs, when the pane's manifest pull
    /// fires from the resulting signature event, and this subscribe path already treats failures here as
    /// best-effort/retry.
    /// Rejects the same `lastCommit`+`refName` combination `handleWorkspaceDiffManifestRequest` rejects on the pull
    /// path (see that function's up-front check), before either subscribe transport registers a
    /// diff-signature subscription for it. Without this, a subscription for the combination would sit
    /// alongside a pull path that always 400s for the identical scope: the client could never successfully
    /// fetch a diff for what it just subscribed to.
    ///
    /// Takes the raw payload fields, not a `WorkspaceDiffScope`, because `WorkspaceDiffScope.init`
    /// normalizes `refName` (blank/whitespace collapses to `nil`) but does not reject the combination —
    /// constructing the scope first and inspecting it here would silently accept a blank-`refName` request
    /// that paired `lastCommit: true` with a non-blank ref, since normalization already erased the
    /// distinction this check needs.
    private func assertWorkspaceDiffSignatureScopeIsUnambiguous(refName: String?, lastCommit: Bool) throws {
        if lastCommit, SpacesDeviceWorkspaceDiffEngine.normalizedRefName(refName) != nil {
            throw NSError(
                domain: "SpacesDeviceAPIServer", code: 400, userInfo: [NSLocalizedDescriptionKey: "lastCommit and refName are mutually exclusive."])
        }
    }

    private func assertWorkspaceDiffScopeIsGitRepository(scope: WorkspaceDiffScope) throws {
        let store = try SQLiteStore(path: DatabaseLocator.defaultPath())
        let workspaceDir = try Self.resolveEditableWorkspace(workspaceID: scope.workspaceID, store: store).dir
        try SpacesDeviceWorkspaceDiffEngine.assertIsGitRepository(workspaceDir: workspaceDir, gitClient: workspaceGitClient)
    }

    /// Identifies one `subscribeWorkspaceFileSignature` subscription's target: a single workspace-relative
    /// path within one workspace. Unlike `WorkspaceDiffScope`, there is no ref-name normalization concern —
    /// the path is used exactly as the client supplied it (two different strings that happen to name the
    /// same file, e.g. via a redundant `./` segment, are treated as different scopes; not expected to matter
    /// in practice since the web app always subscribes with the exact path it just read).
    struct WorkspaceFileScope: Hashable, Sendable {
        let workspaceID: String
        let path: String
    }

    /// One poll tick's computed file-signature value. A plain struct rather than a bare
    /// `(sha256: String?, missing: Bool)` tuple since Swift tuples aren't `Equatable`, and this is compared
    /// tick-to-tick to decide whether to broadcast.
    struct WorkspaceFileSignatureValue: Equatable {
        let sha256: String?
        let missing: Bool
    }

    /// Substituted for the real content hash in `computeWorkspaceFileScopeSignature` whenever the watched
    /// file is a regular, existing file over `workspaceFileMaxBytes` (10 MiB) — the same cap
    /// `handleWorkspaceFileReadRequest` enforces on a bounded read. Unlike that request handler, the
    /// 2-second poll timer that computes this value runs for the pane's entire subscription lifetime, and
    /// the client deliberately keeps a subscription alive on a file whose *open* was already rejected as
    /// oversized (see the recovery-subscription comment in
    /// `CodePaneContentController.restoreFileSignatureMonitoringAfterFailedOpen`), specifically to learn
    /// when it shrinks back under the cap. Without a gate here, that subscription would fully re-read and
    /// hash a multi-GB file every 2 seconds for as long as the pane stays open.
    ///
    /// A stable sentinel, not a skipped tick, because this state needs to be broadcast and deduped like any
    /// other signature: skipping would mean an oversized file gets no connect-time frame, and a
    /// readable→oversized transition would go silent instead of announcing itself the way every other
    /// signature change does. This value is stable for as long as the file stays over the cap (it does not
    /// vary with the file's exact size), so `lastBroadcastValue`'s tick-to-tick comparison suppresses every
    /// repeat tick and an actively growing file broadcasts nothing after the first crossing. It can never
    /// collide with a real signature (never 64 hex characters) or with the missing state (`sha256: nil`),
    /// so crossing the cap in either direction always compares as changed and broadcasts exactly once.
    static let workspaceFileSignatureOversizedSentinel = "oversized"

    /// Producer + 2s poll timer for one (workspace, path) scope's `subscribeWorkspaceFileSignature` stream.
    /// Deliberately NOT event-gated like the diff and file-list producers above: this subscription hashes
    /// one already-open file directly, with no git spawn, so it carries none of the idle git cost the event
    /// gating exists to remove, and a plain 2s poll stays simpler than wiring it into a `WorkspaceWatch`.
    /// Mirrors `WorkspaceDiffSignatureSubscription`'s pre-event-gating architecture (producer + poll timer
    /// on a dedicated `streamQueue`, connect-time frame from the latest computed value, keepalive cadence
    /// via `workspaceDiffSignatureKeepaliveShouldBroadcast`, reused unchanged, see that function's doc
    /// comment) with one deliberate divergence: a provider FAILURE here (the file is unreadable or unresolvable, see
    /// `computeWorkspaceFileScopeSignature`'s `nil` returns) SKIPS the tick's broadcast/`lastBroadcastValue`
    /// update entirely, rather than substituting a sentinel the way diff's `workspaceDiffSignatureUnavailableSentinel`
    /// does: failure has no meaningful wire value to report, so inventing one would be arbitrary. An
    /// OVERSIZED file is a different case and is not treated as a failure: it is an authoritative,
    /// reportable file state with its own dedicated sentinel (`workspaceFileSignatureOversizedSentinel`),
    /// broadcast and deduped the same way `missing` is — see that constant's doc comment and
    /// `computeWorkspaceFileScopeSignature`'s size gate. `tick` still increments unconditionally on every fire (including a skipped one) so the
    /// ~20s keepalive cadence measured in tick count keeps counting through an intermittent failure.
    /// Accepted gap: a Linux relay's keepalive-based disconnect detection pauses for the duration of a
    /// persistent read failure (e.g. a permissions error mid-poll) and resumes the moment the file becomes
    /// readable again — narrower than diff's guarantee, but this keeps the contract simple and singular
    /// rather than adding a sentinel value with no natural meaning here.
    final class WorkspaceFileSignatureSubscription: @unchecked Sendable {
        /// Mirrors `WorkspaceDiffSignatureSubscription.LatestSignatureBox`'s role and retain-cycle rationale
        /// exactly, just holding a `WorkspaceFileSignatureValue` instead of a signature string.
        private final class LatestValueBox: @unchecked Sendable { var value: WorkspaceFileSignatureValue? }

        let socketPath: String
        let server: DeviceOverviewStreamServer
        private let pollTimer: DispatchSourceTimer
        private let latestValueBox = LatestValueBox()
        /// Last value broadcast by the poll timer; starts nil so the first tick always "changes" and
        /// broadcasts once. Compared only from the timer's own handler (always on `streamQueue`).
        private var lastBroadcastValue: WorkspaceFileSignatureValue?
        /// Ticks since this producer started, incremented on every poll timer fire regardless of whether it
        /// broadcasts OR is skipped for a provider failure; feeds `workspaceDiffSignatureKeepaliveShouldBroadcast`.
        private var tick = 0
        /// `queue`-confined; see the type doc above.
        var subscriberCount = 0

        init(
            scope: WorkspaceFileScope, socketPath: String, streamQueue: DispatchQueue,
            signatureProvider: @escaping @Sendable (WorkspaceFileScope) -> WorkspaceFileSignatureValue?
        ) {
            self.socketPath = socketPath
            let latestValueBox = latestValueBox
            server = DeviceOverviewStreamServer(
                socketPath: socketPath, queue: streamQueue,
                lineProvider: {
                    // Ordinarily just reads the value the timer handler already computed and recorded this
                    // tick. The one exception is a client connecting before the first tick fires (+2s after
                    // start): the box is still nil then, so this computes fresh for that one initial frame
                    // only, and does NOT write the result into the box or `lastBroadcastValue`. If even that
                    // fresh computation fails (provider returns nil), there is nothing to report for the
                    // connect-time frame — matching the tick handler's own skip-on-failure behavior.
                    guard let value = latestValueBox.value ?? signatureProvider(scope) else { return nil }
                    return try? SpacesDeviceWorkspaceFileSignatureStreamCodec.encodeLine(
                        SpacesDeviceWorkspaceFileSignatureFrame(
                            workspaceID: scope.workspaceID, path: scope.path, sha256: value.sha256, missing: value.missing))
                })
            let timer = DispatchSource.makeTimerSource(queue: streamQueue)
            timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
            pollTimer = timer
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.tick += 1
                // Divergence from diff's sentinel-substitution: skip this tick's broadcast/lastBroadcastValue
                // update entirely on a provider failure, rather than substituting a stand-in value. See the
                // type doc above for why. `tick` above was already incremented unconditionally, so the
                // keepalive cadence keeps counting through the failure.
                guard let value = signatureProvider(scope) else { return }
                latestValueBox.value = value
                let changed = value != self.lastBroadcastValue
                guard SpacesDeviceAPIServer.workspaceDiffSignatureKeepaliveShouldBroadcast(tick: self.tick, changed: changed) else { return }
                self.lastBroadcastValue = value
                self.server.broadcast()
            }
        }

        func start() throws {
            do { try server.start() } catch {
                // See `WorkspaceDiffSignatureSubscription.start()`'s identical comment: a dispatch source
                // must never be released while suspended, so arm then immediately cancel on setup failure.
                pollTimer.resume()
                pollTimer.cancel()
                throw error
            }
            pollTimer.resume()
        }

        func stop() {
            pollTimer.cancel()
            server.stop()
        }
    }

    /// Registers one subscriber for `scope`'s file-signature stream, creating its producer + 2s poll timer
    /// on the first subscriber and returning its socket path either way. Must run on `queue`.
    private func addWorkspaceFileSignatureSubscriber(scope: WorkspaceFileScope) throws -> String {
        if let existing = workspaceFileSignatureSubscriptions[scope] {
            existing.subscriberCount += 1
            return existing.socketPath
        }
        let socketPath = try TerminalServicePaths.workspaceFileSignatureSocketPath(workspaceID: scope.workspaceID, path: scope.path)
        // Dedicated per-scope queue, never shared with any other scope's subscription — mirrors
        // `addWorkspaceDiffSignatureSubscriber`'s own per-scope queue rationale.
        let streamQueue = DispatchQueue(label: "spaces.workspace-file-signature.\(scope.workspaceID).\(scope.path)")
        let subscription = WorkspaceFileSignatureSubscription(
            scope: scope, socketPath: socketPath, streamQueue: streamQueue,
            signatureProvider: { [weak self] scope in self?.computeWorkspaceFileScopeSignature(scope: scope) })
        try subscription.start()
        subscription.subscriberCount = 1
        workspaceFileSignatureSubscriptions[scope] = subscription
        return socketPath
    }

    /// Registers one subscriber for the device-resources stream, starting the sampler and its 2 s timer
    /// on the first one and returning the producer's socket path either way. Must run on `queue`.
    private func addDeviceResourcesSubscriber() throws -> String {
        if let existing = deviceResourcesSubscription {
            existing.subscriberCount += 1
            return existing.socketPath
        }
        let subscription = DeviceResourcesSubscription(
            socketPath: try TerminalServicePaths.deviceResourcesSocketPath(), queue: DispatchQueue(label: "spaces.device-resources"),
            liveSessions: { [provider = liveInMemoryTerminalSessionsProvider] in
                (provider?() ?? []).compactMap { entry in
                    guard let childPID = entry.runtimeState.childPID, childPID > 0 else { return nil }
                    return (sessionID: entry.sessionID, shellProcessID: pid_t(childPID))
                }
            })
        try subscription.start()
        subscription.subscriberCount = 1
        deviceResourcesSubscription = subscription
        return subscription.socketPath
    }

    /// Releases one subscriber, stopping the sampler and dropping its state once none remain. As with the
    /// other streams, a relay's connection closing is the only unsubscribe. Must run on `queue`.
    private func removeDeviceResourcesSubscriber() {
        guard let subscription = deviceResourcesSubscription else { return }
        subscription.subscriberCount -= 1
        guard subscription.subscriberCount <= 0 else { return }
        subscription.stop()
        deviceResourcesSubscription = nil
    }

    /// Releases one subscriber for `scope`, tearing its producer + poll timer down once the count reaches
    /// zero. There is no explicit unsubscribe command by design; a relay's connection closing is the only
    /// unsubscribe. Must run on `queue`.
    private func removeWorkspaceFileSignatureSubscriber(scope: WorkspaceFileScope) {
        guard let subscription = workspaceFileSignatureSubscriptions[scope] else { return }
        subscription.subscriberCount -= 1
        guard subscription.subscriberCount <= 0 else { return }
        subscription.stop()
        workspaceFileSignatureSubscriptions.removeValue(forKey: scope)
    }

    /// Resolves `scope`'s workspace + path and computes its content-signature. Used by the file-signature
    /// poll timer's `signatureProvider`, which calls this on that scope's own dedicated `streamQueue` (see
    /// `addWorkspaceFileSignatureSubscriber`) — a queue with no `RequestContext` of its own — so this opens
    /// its own `SQLiteStore` rather than sharing one, matching `computeWorkspaceDiffScopeSignature`'s
    /// confinement rule. Returns nil on any resolution/read failure (the provider-failure/skip-tick signal),
    /// mirroring `computeWorkspaceDiffScopeSignature`'s own `try?`-swallowed-by-caller shape.
    private func computeWorkspaceFileScopeSignature(scope: WorkspaceFileScope) -> WorkspaceFileSignatureValue? {
        guard let store = try? SQLiteStore(path: DatabaseLocator.defaultPath()), let workspace = try? store.workspace(id: scope.workspaceID) else {
            return nil
        }
        guard let resolvedPath = try? SpacesDeviceWorkspacePathResolver.resolveContainedPath(relativePath: scope.path, workspaceDir: workspace.dir)
        else { return nil }
        // A stat, not a plain `fileExists` check: `attributesOfItem` never blocks, even against a FIFO
        // or socket, but the hashing open below does — see `handleWorkspaceFileReadRequest`'s identical
        // guard for the full FIFO-wedge rationale ("this guard is the fix, not a timeout around the
        // read"). A watched regular file that gets replaced on disk by a FIFO (or a symlink resolving to
        // one) still passes a bare `fileExists`, and the subsequent hashing open then blocks
        // indefinitely — wedging this scope's dedicated `streamQueue` forever, killing both further
        // signature frames and the keepalive cadence.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: resolvedPath) else {
            return WorkspaceFileSignatureValue(sha256: nil, missing: true)
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            // The scope was validated at subscribe time (`assertWorkspaceFileScopeIsValid`) against a
            // then-regular file; a non-regular replacement afterward (the FIFO-swap case above) is a
            // transient/abnormal on-disk state, not a missing file — treated the same as an existing but
            // unreadable file: skip this tick's broadcast entirely rather than reporting a signature for
            // content that was never actually hashed. `tick` still increments in the caller regardless
            // (see `WorkspaceFileSignatureSubscription`'s doc comment), so the keepalive cadence keeps
            // counting through this skip and the connection doesn't look dead.
            //
            // This is a stat-then-open TOCTOU pair, same as `handleWorkspaceFileReadRequest`'s own
            // accepted, documented risk: the file could still be swapped for something non-regular in the
            // gap between this stat and the hashing open below. Not worth a second stat (it wouldn't close
            // the gap) or a timeout on the open (this guard is what makes the common, long-lived
            // replacement case safe; the race is orthogonal and already accepted elsewhere in this file).
            return nil
        }
        // Stat-based size gate: this poll runs every 2s for the whole life of a subscription, unlike
        // `handleWorkspaceFileReadRequest`'s one-shot bounded read, so hashing here has no natural size
        // bound of its own — see `workspaceFileSignatureOversizedSentinel`'s doc comment for why an
        // oversized file gets a stable sentinel instead of either an unbounded hash or a skipped tick.
        guard let size = attributes[.size] as? Int else { return nil }
        if size > Self.workspaceFileMaxBytes {
            return WorkspaceFileSignatureValue(sha256: Self.workspaceFileSignatureOversizedSentinel, missing: false)
        }
        // Stat-then-hash TOCTOU: a file that grows past the cap between this stat and the hashing open
        // below gets one full hash of whatever is on disk at open time; the next tick's stat catches the
        // crossing. Same accepted stat-then-open race as `handleWorkspaceFileReadRequest`'s documented
        // pair — the cost here is one-time, replacing what was previously a continuous per-tick cost.
        guard let hash = SpacesDeviceWorkspaceGitHashing.streamingSHA256Hex(atPath: resolvedPath) else { return nil }
        return WorkspaceFileSignatureValue(sha256: hash, missing: false)
    }

    /// Validates a file-signature scope's workspace + path the same way `handleWorkspaceFileReadRequest`
    /// validates a `workspaceFileRead` request (workspace-root confinement, symlink rules), so a bad path
    /// is rejected synchronously at subscribe time with a typed error instead of the poll loop silently
    /// producing nothing forever. Opens its own `SQLiteStore` since this runs at relay/subscribe time, off
    /// any `RequestContext` — same reason `computeWorkspaceDiffScopeSignature` opens its own store.
    ///
    /// Unlike diff's `assertWorkspaceDiffScopeIsGitRepository` (which validates a git-repository
    /// requirement that has no equivalent here — a plain file read/signature is git-independent, exactly
    /// like `workspaceFileRead`/`workspaceFileWrite`), this validates only that the scope resolves to a
    /// real, contained path; it does not require the path to currently exist (a missing file is a valid,
    /// reportable state — see `WorkspaceFileSignatureFrame.missing` — not a subscribe-time refusal).
    private func assertWorkspaceFileScopeIsValid(scope: WorkspaceFileScope) throws {
        let store = try SQLiteStore(path: DatabaseLocator.defaultPath())
        let workspaceDir = try Self.resolveEditableWorkspace(workspaceID: scope.workspaceID, store: store).dir
        do { _ = try SpacesDeviceWorkspacePathResolver.resolveContainedPath(relativePath: scope.path, workspaceDir: workspaceDir) } catch {
            // Rethrown as the same typed, `errorCode(for:)`-mapped shape `handleWorkspaceFileReadRequest`
            // uses for this identical failure, rather than letting the raw `PathError.escapesWorkspace`
            // propagate — that generic error has no domain/code mapping and would fall through to
            // `.internalError`, misreporting a client mistake (an escaping path) as a server fault.
            throw NSError(domain: "SpacesDeviceAPIServer", code: 400, userInfo: [NSLocalizedDescriptionKey: "Path escapes the workspace directory."])
        }
    }

    /// Event-gated producer for one workspace's `subscribeWorkspaceFileListSignature` stream. Recomputes
    /// happen only when the workspace's shared `WorkspaceWatch` hands this subscription a touched-repository
    /// set, instead of on a poll timer. The wire frame remains the exact `workspaceFileList` signature,
    /// which is the value a successful pull acknowledges; a touched-set recompute first checks the cheaper
    /// membership detector and refreshes the cached exact value only when the detector moves. A keepalive
    /// timer (20s, no git work) simply repeats the cached signature, mirroring
    /// `WorkspaceDiffSignatureSubscription`'s keepalive.
    final class WorkspaceFileListSignatureSubscription: @unchecked Sendable {
        private final class LatestSignatureBox: @unchecked Sendable {
            var signature: String?
            var detectorToken: String?
            var liveRefreshError: String?
        }

        let socketPath: String
        let server: DeviceOverviewStreamServer
        private let workspaceID: String
        private let watch: WorkspaceWatch
        private let streamQueue: DispatchQueue
        private let signatureProvider: @Sendable (String) -> String?
        private let detectorProvider: @Sendable (String, RepositoryTouchedSet, SpacesDeviceWorkspaceFileListEngine.MembershipCaches) -> String?
        private let membershipCaches = SpacesDeviceWorkspaceFileListEngine.MembershipCaches()
        private let keepaliveTimer: DispatchSourceTimer
        private let latestSignatureBox = LatestSignatureBox()
        /// See `scheduleOrCancelUnavailableRetry`'s doc comment. An init parameter (production default
        /// `SpacesDeviceAPIServer.unavailableRetryIntervalSeconds`) rather than a hardcoded constant, the
        /// same way `WorkspaceWatch`'s `debounceInterval`/`debounceCeiling` are parameterized for tests.
        private let unavailableRetryInterval: TimeInterval
        /// Confined to `streamQueue`, same as `watchToken`. Non-nil exactly while a provider failure is
        /// awaiting its one-shot retry; cancelled and cleared the moment a recompute succeeds or this
        /// subscription is torn down.
        private var unavailableRetryWorkItem: DispatchWorkItem?
        private var lastBroadcastSignature: String?
        private var lastBroadcastLiveRefreshError: String?
        private var watchToken: UUID?
        var subscriberCount = 0

        init(
            workspaceID: String, socketPath: String, streamQueue: DispatchQueue, watch: WorkspaceWatch,
            signatureProvider: @escaping @Sendable (String) -> String?,
            detectorProvider: @escaping @Sendable (String, RepositoryTouchedSet, SpacesDeviceWorkspaceFileListEngine.MembershipCaches) -> String?,
            unavailableRetryInterval: TimeInterval = SpacesDeviceAPIServer.unavailableRetryIntervalSeconds
        ) {
            self.socketPath = socketPath
            self.workspaceID = workspaceID
            self.watch = watch
            self.streamQueue = streamQueue
            self.signatureProvider = signatureProvider
            self.detectorProvider = detectorProvider
            self.unavailableRetryInterval = unavailableRetryInterval
            let latestSignatureBox = latestSignatureBox
            server = DeviceOverviewStreamServer(
                socketPath: socketPath, queue: streamQueue,
                lineProvider: {
                    let signature = latestSignatureBox.signature ?? SpacesDeviceAPIServer.workspaceFileListSignatureUnavailableSentinel
                    return try? SpacesDeviceWorkspaceFileListSignatureStreamCodec.encodeLine(
                        SpacesDeviceWorkspaceFileListSignatureFrame(
                            workspaceID: workspaceID, fileListSignature: signature, liveRefreshError: latestSignatureBox.liveRefreshError))
                })
            let timer = DispatchSource.makeTimerSource(queue: streamQueue)
            timer.schedule(deadline: .now() + .seconds(20), repeating: .seconds(20))
            keepaliveTimer = timer
            timer.setEventHandler { [weak self] in self?.server.broadcast() }
        }

        func start() throws {
            do { try server.start() } catch {
                keepaliveTimer.resume()
                keepaliveTimer.cancel()
                throw error
            }
            keepaliveTimer.resume()
            streamQueue.async { [weak self] in self?.installWatchAndComputeInitialSignature() }
        }

        private func installWatchAndComputeInitialSignature() {
            subscribeToWatch()
            recomputeAndMaybeBroadcast(touched: .recomputeAll)
        }

        /// Subscribes (or, from `retryWatch()`, re-subscribes) to `watch`, storing the new token and the
        /// install's start error. Must run on `streamQueue`. `guard let self` rather than `self?.` inside
        /// the nested block: the Linux toolchain rejects a Sendable closure that reads the outer weak
        /// `self` var (a captured var in concurrent code).
        private func subscribeToWatch() {
            let (token, startError) = watch.subscribe { [weak self] touched in
                guard let self else { return }
                self.streamQueue.async { self.handleTouched(touched) }
            }
            watchToken = token
            latestSignatureBox.liveRefreshError = startError
        }

        /// Re-attempts the watch install for an existing subscription that a joining subscriber just found
        /// unhealthy. Bumping `subscriberCount` alone (the ordinary join path in
        /// `addWorkspaceFileListSignatureSubscriber`) never retries anything: `WorkspaceWatch.subscribe`,
        /// the call that actually re-attempts a failed install, only runs when a NEW subscription object is
        /// constructed, which happens only for the first subscriber to a scope. Unsubscribes the current
        /// token, re-subscribes with the same handler (retrying the install exactly as a fresh subscription
        /// would), and recomputes so the joining client's connect-time frame, and every attached client's
        /// next frame, reflects the outcome. A healthy subscription is left alone (the check runs on
        /// `streamQueue`, where `latestSignatureBox` is confined, rather than being read synchronously from
        /// the server's shared `queue`, which would stall that queue behind an in-flight recompute).
        func retryWatch() {
            streamQueue.async { [weak self] in
                guard let self, self.latestSignatureBox.liveRefreshError != nil else { return }
                // Subscribe the new handler BEFORE unsubscribing the old token, not after: with only one
                // subscriber attached, unsubscribing first would drop `WorkspaceWatch`'s own subscriber
                // count to zero, running its full zero-subscriber teardown (stopping the watcher and
                // discarding `repositories`/`ignoreSets`/`classifiedDirectories`) only to immediately
                // reinstall everything from scratch on the very next line. `subscribe` already reinstalls
                // whenever `lastStartErrorText != nil` regardless of the count, so subscribing first gets
                // the same retried install without paying for a full teardown-then-rebuild cycle in
                // between; this ordering changes only when the old token is dropped, not whether the retry
                // itself happens.
                let previousToken = self.watchToken
                self.subscribeToWatch()
                if let previousToken { self.watch.unsubscribe(previousToken) }
                self.recomputeAndMaybeBroadcast(touched: .recomputeAll)
            }
        }

        private func handleTouched(_ touched: WorkspaceWatch.Touched) {
            // Re-read the watch's current health on every firing, not just at install: a later failure
            // (e.g. a Linux `addPaths` call hitting the inotify watch limit) must still reach the next
            // frame, and a later recovery must clear a stale error back to nil.
            latestSignatureBox.liveRefreshError = watch.currentStartError()
            recomputeAndMaybeBroadcast(touched: RepositoryTouchedSet(all: touched.all, directories: touched.directories))
        }

        /// Checks the cheap membership detector first; only when it moved (or the cache has never
        /// succeeded) does this take the exact listing that actually forms the wire signature. A failed
        /// exact listing clears the cached detector token so the next touched event retries it, matching
        /// the retry-on-failure invariant the original poll design already established.
        private func recomputeAndMaybeBroadcast(touched: RepositoryTouchedSet) {
            let detectorToken = detectorProvider(workspaceID, touched, membershipCaches)
            if latestSignatureBox.signature != nil, let cachedToken = latestSignatureBox.detectorToken, cachedToken == detectorToken {
                // Membership did not move, so the exact listing is skipped; the error state may still
                // have moved (a watch retry), which is what `broadcastIfChanged` reports on its own. Only
                // reachable after a previous success: a failed exact listing clears `detectorToken` to nil
                // below, forcing the exact-listing branch on every following recompute until it succeeds
                // again, so there is nothing here for `scheduleOrCancelUnavailableRetry` to act on.
                broadcastIfChanged()
                return
            }
            let exactSignature = signatureProvider(workspaceID)
            let signature = exactSignature ?? SpacesDeviceAPIServer.workspaceFileListSignatureUnavailableSentinel
            latestSignatureBox.signature = signature
            latestSignatureBox.detectorToken = exactSignature == nil ? nil : detectorToken
            broadcastIfChanged()
            scheduleOrCancelUnavailableRetry(succeeded: exactSignature != nil)
        }

        /// Same rationale as `WorkspaceDiffSignatureSubscription.scheduleOrCancelUnavailableRetry`: this
        /// subscription has no ordinary poll timer either, so a failed exact listing needs its own one-shot
        /// timer to heal without waiting on a file-system event. Armed only after a failure, re-armed on
        /// every following failure, and cancelled the moment a recompute succeeds or the subscription tears
        /// down (see `stop()`).
        private func scheduleOrCancelUnavailableRetry(succeeded: Bool) {
            unavailableRetryWorkItem?.cancel()
            unavailableRetryWorkItem = nil
            guard !succeeded else { return }
            let workItem = DispatchWorkItem { [weak self] in self?.recomputeAndMaybeBroadcast(touched: .recomputeAll) }
            unavailableRetryWorkItem = workItem
            streamQueue.asyncAfter(deadline: .now() + unavailableRetryInterval, execute: workItem)
        }

        /// Same (signature, liveRefreshError) broadcast key as the diff-signature subscription's helper.
        private func broadcastIfChanged() {
            let signature = latestSignatureBox.signature
            let liveRefreshError = latestSignatureBox.liveRefreshError
            guard signature != lastBroadcastSignature || liveRefreshError != lastBroadcastLiveRefreshError else { return }
            lastBroadcastSignature = signature
            lastBroadcastLiveRefreshError = liveRefreshError
            server.broadcast()
        }

        func stop() {
            keepaliveTimer.cancel()
            server.stop()
            // Deferred to `streamQueue`, strong `self` capture (not weak): `installWatchAndComputeInitialSignature`
            // may still be enqueued ahead of this block (it is dispatched from `start()` onto the same
            // serial queue), so reading `watchToken` here rather than synchronously in `stop()` avoids a
            // cross-queue race with that install step setting it; the strong capture guarantees this
            // cleanup still runs (and the watch subscription is not leaked) even once every other strong
            // reference to this subscription is gone. The pending unavailable-retry work item, if any, is
            // cancelled here too, on the same queue it was scheduled from, so a retry never fires (and never
            // calls `signatureProvider`) after teardown.
            streamQueue.async {
                self.unavailableRetryWorkItem?.cancel()
                self.unavailableRetryWorkItem = nil
                if let watchToken = self.watchToken { self.watch.unsubscribe(watchToken) }
            }
        }
    }

    private func addWorkspaceFileListSignatureSubscriber(workspaceID: String) throws -> String {
        if let existing = workspaceFileListSignatureSubscriptions[workspaceID] {
            existing.subscriberCount += 1
            // Bumping `subscriberCount` alone is not a retry: `WorkspaceWatch.subscribe` (the call that
            // re-attempts a failed install) runs only when a NEW subscription object is constructed, which
            // happens only for the first subscriber to a scope. The Mac host's Retry action stops the old
            // stream and opens a new one back to back, so whether this join lands before or after the old
            // stream's disconnect has already torn this subscription down to zero (which WOULD retry, via
            // a fresh subscription on the next call) is a race this method does not control. Retrying
            // explicitly whenever the existing subscription's last frame carried a live-refresh error
            // covers the case where that teardown has not landed yet.
            existing.retryWatch()
            return existing.socketPath
        }
        let socketPath = try TerminalServicePaths.workspaceFileListSignatureSocketPath(workspaceID: workspaceID)
        let store = try SQLiteStore(path: DatabaseLocator.defaultPath())
        guard let workspace = try store.workspace(id: workspaceID) else {
            throw NSError(
                domain: "SpacesDeviceAPIServer", code: 404, userInfo: [NSLocalizedDescriptionKey: "Workspace '\(workspaceID)' was not found."])
        }
        let streamQueue = DispatchQueue(label: "spaces.workspace-file-list-signature.\(workspaceID)")
        let watch = acquireWorkspaceWatch(workspaceID: workspaceID, workspaceDir: workspace.dir)
        let subscription = WorkspaceFileListSignatureSubscription(
            workspaceID: workspaceID, socketPath: socketPath, streamQueue: streamQueue, watch: watch,
            signatureProvider: { [weak self] workspaceID in try? self?.computeWorkspaceFileListSignature(workspaceID: workspaceID) },
            detectorProvider: { [weak self] workspaceID, touched, caches in
                try? self?.computeWorkspaceFileListChangeDetector(workspaceID: workspaceID, caches: caches, touched: touched)
            })
        // A failed `start()` here leaves `watch` in the map exactly as an idle, ordinary
        // zero-subscriber watch would: no cleanup call, since none is needed (see `acquireWorkspaceWatch`'s
        // doc comment).
        try subscription.start()
        subscription.subscriberCount = 1
        workspaceFileListSignatureSubscriptions[workspaceID] = subscription
        return socketPath
    }

    private func removeWorkspaceFileListSignatureSubscriber(workspaceID: String) {
        guard let subscription = workspaceFileListSignatureSubscriptions[workspaceID] else { return }
        subscription.subscriberCount -= 1
        guard subscription.subscriberCount <= 0 else { return }
        subscription.stop()
        workspaceFileListSignatureSubscriptions.removeValue(forKey: workspaceID)
        // `workspaceWatches[workspaceID]` is left in place: see `acquireWorkspaceWatch`'s doc comment for
        // why this map only ever grows.
    }

    private func computeWorkspaceFileListSignature(workspaceID: String) throws -> String {
        let store = try SQLiteStore(path: DatabaseLocator.defaultPath())
        guard let workspace = try store.workspace(id: workspaceID) else {
            throw NSError(
                domain: "SpacesDeviceAPIServer", code: 404, userInfo: [NSLocalizedDescriptionKey: "Workspace '\(workspaceID)' was not found."])
        }
        let result = try SpacesDeviceWorkspaceFileListEngine.listFiles(workspaceDir: workspace.dir, gitClient: workspaceGitClient)
        return SpacesDeviceWorkspaceFileListSignature.value(for: result)
    }

    /// Produces the event-gated file-membership detector. Git has an index/status source that can
    /// distinguish membership from ordinary content edits; a plain directory has no equivalent recursive
    /// change journal, and a parent-directory mtime misses nested changes and 10 MiB/symlink openability
    /// crossings. Its exact listing signature is therefore the smallest correct detector rather than a
    /// lossy shortcut. `touched` restricts the underlying `gitMembershipChangeToken` recompute to the
    /// repositories a `WorkspaceWatch` firing actually marked touched; `caches.contributionCache` is what
    /// makes an untouched repository's contribution a cache hit rather than a fresh git spawn.
    private func computeWorkspaceFileListChangeDetector(
        workspaceID: String, caches: SpacesDeviceWorkspaceFileListEngine.MembershipCaches? = nil, touched: RepositoryTouchedSet = .recomputeAll
    ) throws -> String {
        let store = try SQLiteStore(path: DatabaseLocator.defaultPath())
        guard let workspace = try store.workspace(id: workspaceID) else {
            throw NSError(
                domain: "SpacesDeviceAPIServer", code: 404, userInfo: [NSLocalizedDescriptionKey: "Workspace '\(workspaceID)' was not found."])
        }
        // One clock for the whole recompute: the workspace's repository and every submodule below it draw
        // their git timeouts from this single window, so a recompute cannot grow a fresh budget per
        // repository.
        let recomputeStart = Date()
        if let context = try SpacesDeviceWorkspaceFileListEngine.gitMembershipContext(
            workspaceDir: workspace.dir, gitClient: workspaceGitClient, caches: caches, deadlineStart: recomputeStart, touched: touched)
        {
            let token = try SpacesDeviceWorkspaceFileListEngine.gitMembershipChangeToken(
                context: context, gitClient: workspaceGitClient, deadlineStart: recomputeStart)
            return "git:\(token)"
        }
        let result = try SpacesDeviceWorkspaceFileListEngine.listFiles(workspaceDir: workspace.dir, gitClient: workspaceGitClient)
        return "filesystem:\(SpacesDeviceWorkspaceFileListSignature.value(for: result))"
    }

    /// Subscribe-time preflight for the file-list signature stream, resolved through the same gate as the
    /// file list, read, and write handlers. Existence alone is not enough: a subscription arms a
    /// `WorkspaceWatch` rooted at the workspace directory, so accepting one for a home workspace would
    /// watch the account's entire home tree to compute a listing the daemon refuses to serve.
    private func assertWorkspaceAcceptsFileListSignature(workspaceID: String) throws {
        let store = try SQLiteStore(path: DatabaseLocator.defaultPath())
        _ = try Self.resolveEditableWorkspace(workspaceID: workspaceID, store: store)
    }

    /// Stops accepting and tears the transport down on the Device API queue. Uses `performOnQueue` rather
    /// than a bare `async` so a stop requested from that queue takes effect at that point instead of
    /// behind everything already queued ahead of it — the same inline-if-already-there rule the rest of
    /// this class's queue entry points follow.
    public func stop() { performOnQueue { self.stopOnQueue() } }

    func revokePairing(installationID: String) throws -> [SpacesDevicePairedClient] {
        try syncOnQueue {
            let registrations = self.pushRegistrationsToUnregister(installationID: installationID)
            try self.pairingStore.revoke(installationID: installationID)
            self.unregisterPushNotifications(for: registrations)
            self.closeStreamRelaysOnQueue(forInstallationID: installationID)
            return try self.pairingStore.listDevices()
        }
    }

    func resetPairingsAndStop() throws {
        try syncOnQueue {
            let registrations = self.pushRegistrationsToUnregister(installationID: nil)
            self.stopOnQueue()
            try self.pairingStore.removeAll()
            self.unregisterPushNotifications(for: registrations)
        }
    }

    public func closeStreamRelays(forInstallationID installationID: String) {
        let normalizedID = installationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedID.isEmpty else { return }

        if DispatchQueue.getSpecific(key: queueKey) != nil {
            closeStreamRelaysOnQueue(forInstallationID: normalizedID)
        } else {
            queue.async { self.closeStreamRelaysOnQueue(forInstallationID: normalizedID) }
        }
    }

    public func openPairingWindow(
        hosts linkHosts: [String], name: String, duration: TimeInterval = SpacesDevicePairingCoordinator.defaultWindowDuration
    ) -> SpacesDevicePairingWindow {
        pairingCoordinator.openWindow(
            hosts: linkHosts, port: listeningPort > 0 ? listeningPort : port, certificateFingerprint: identity.certificateFingerprint, name: name,
            protocolVersion: SpacesWireProtocol.version, appVersion: AppVersion.short, duration: duration)
    }

    public func openPairingWindow(
        hosts linkHosts: [String], name: String, duration: TimeInterval = SpacesDevicePairingCoordinator.defaultWindowDuration, code: String,
        nonce: String? = nil
    ) -> SpacesDevicePairingWindow {
        pairingCoordinator.openWindow(
            hosts: linkHosts, port: listeningPort > 0 ? listeningPort : port, certificateFingerprint: identity.certificateFingerprint, name: name,
            protocolVersion: SpacesWireProtocol.version, appVersion: AppVersion.short, duration: duration, code: code, nonce: nonce)
    }

    public func pairingWindowSnapshot() -> SpacesDevicePairingWindowSnapshot? { pairingCoordinator.snapshot() }

    /// Per-request database access shared across a single request's handler,
    /// `refreshedMutationResponse`, and overview build so one request pays a single
    /// `SQLiteStore` open (schema check + integrity check) instead of two or three.
    ///
    /// The store opens lazily on first use so commands that never touch the database
    /// (ping, pairing, terminal control, directory listing, terminal-link chunk reads,
    /// and the conditional non-file `resolveTerminalLink` path) pay no open.
    ///
    /// Confinement: a context is created inside `handleRequest` (serial `spaces.device.api`
    /// queue), `handleWorkspaceTeardownRequest` (serial `workspaceTeardownQueue`),
    /// `handleWorkspaceStopRequest` (serial `workspaceStopQueue`), or `handleWorkspaceSetupRequest`
    /// (serial `workspaceSetupQueue`), and it never escapes that request's stack frame. It must not be
    /// stored on the server or captured into an escaping closure — the off-request paths (overview-stream
    /// `lineProvider`, `loadDaemonStatus`, and the two background launch/setup paths) each open
    /// their own store on their own queue.
    private final class RequestContext {
        private let orchestratorFactory: (SQLiteStore) -> WorkspaceOrchestrator
        private var openedStore: SQLiteStore?
        private var openedOrchestrator: WorkspaceOrchestrator?

        init(orchestratorFactory: @escaping (SQLiteStore) -> WorkspaceOrchestrator) { self.orchestratorFactory = orchestratorFactory }

        func store() throws -> SQLiteStore {
            if let openedStore { return openedStore }
            let store = try SQLiteStore(path: DatabaseLocator.defaultPath())
            openedStore = store
            return store
        }

        func orchestrator() throws -> WorkspaceOrchestrator {
            if let openedOrchestrator { return openedOrchestrator }
            let orchestrator = orchestratorFactory(try store())
            openedOrchestrator = orchestrator
            return orchestrator
        }
    }

    private func handleRequest(_ request: SpacesDeviceAPIRequest, peerID: String) throws -> SpacesDeviceAPIResponse {
        let context = RequestContext { [self] store in deviceOrchestrator(store: store) }
        switch request.command {
        case .pair(let payload):
            guard let clientApp = request.clientApp else {
                return SpacesDeviceAPIResponse(ok: false, message: SpacesDevicePairingError.missingClientApp.localizedDescription)
            }
            // Version-gate before validating the code so an incompatible client never consumes the
            // one-time pairing window. A missing clientProtocolVersion reads as an incompatible (too
            // old) client. This runs pre-authentication, so it discloses the daemon's app version.
            if let incompatibility = Self.pairingVersionRejection(clientProtocolVersion: payload.clientProtocolVersion) {
                return SpacesDeviceAPIResponse(ok: false, message: incompatibility)
            }
            try pairingStore.validate(clientApp: clientApp)
            try pairingCoordinator.validate(code: payload.pairingCode, nonce: payload.pairingNonce, peerID: peerID)
            // A fresh pairing always mints a new token; there is no prior token to preserve.
            let issuedToken = try pairingStore.issueToken(for: clientApp, presentedToken: nil)
            onPairingSucceeded?(clientApp)
            return SpacesDeviceAPIResponse(ok: true, message: "Paired iOS client.", result: .issuedAuthToken(.init(authToken: issuedToken)))
        // Both transports answer `.ping` before it reaches this queue (see `isPingCommand`), so this
        // case only keeps the switch exhaustive.
        case .ping: return Self.pongResponse
        case .daemonStatus: return SpacesDeviceAPIResponse(ok: true, message: "Loaded daemon status.", result: .daemonStatus(try loadDaemonStatus()))
        case .requestDaemonRestart:
            guard let onRestartRequested else {
                return SpacesDeviceAPIResponse(ok: false, message: "This daemon cannot restart itself.", errorCode: .capabilityMissing)
            }
            onRestartRequested()
            return SpacesDeviceAPIResponse(ok: true, message: "spacesd is restarting.")
        case .startDaemonSelfUpdate:
            guard let selfUpdateController else {
                return SpacesDeviceAPIResponse(ok: false, message: "This daemon cannot update itself.", errorCode: .capabilityMissing)
            }
            switch selfUpdateController.startUpdate() {
            case .started: return SpacesDeviceAPIResponse(ok: true, message: "Update started.")
            case .alreadyRunning: return SpacesDeviceAPIResponse(ok: true, message: "An update is already running.")
            case .upToDate: return SpacesDeviceAPIResponse(ok: false, message: "Spaces is already on the newest version.")
            case .launchFailed(let message): return SpacesDeviceAPIResponse(ok: false, message: message)
            }
        case .setDaemonUpdateChannel(let payload):
            guard let selfUpdateController else {
                return SpacesDeviceAPIResponse(ok: false, message: "This daemon cannot update itself.", errorCode: .capabilityMissing)
            }
            try selfUpdateController.setChannel(payload.channel)
            return SpacesDeviceAPIResponse(ok: true, message: "Update channel set to \(payload.channel.rawValue).")
        case .overview:
            return SpacesDeviceAPIResponse(
                ok: true, message: "Loaded device overview.",
                result: .overview(try loadOverview(store: context.store(), clientApp: request.clientApp)))
        // Both transports divert the two commands that clone from a git remote (descriptor lane
        // `.projectClone`; see `SpacesDeviceAPICommandDescriptor`) to `projectCloneQueue` before they reach
        // here, so this case only keeps the switch exhaustive.
        case .createProject, .previewGitProject: return try handleProjectCloneRequest(request)
        // Both transports divert workspace-teardown commands (descriptor lane `.workspaceTeardown`; see
        // `SpacesDeviceAPICommandDescriptor`) to `workspaceTeardownQueue` before they reach here, so this
        // case only keeps the switch exhaustive.
        case .deleteProject, .archiveWorkspace: return try handleWorkspaceTeardownRequest(request)
        // Both transports divert `.stopWorkspace` (descriptor lane `.workspaceStop`) to
        // `workspaceStopQueue` before they reach here, so this case only keeps the switch exhaustive.
        case .stopWorkspace: return try handleWorkspaceStopRequest(request)
        // Both transports divert `.runWorkspaceSetup` (descriptor lane `.workspaceSetup`) to
        // `workspaceSetupQueue` before they reach here, so this case only keeps the switch exhaustive.
        case .runWorkspaceSetup: return try handleWorkspaceSetupRequest(request)
        // Both transports divert workspace file-read/write/create-directory/rename/delete/diff/file-list/
        // ref-list commands (descriptor lane `.workspaceGit`; see `SpacesDeviceAPICommandDescriptor`) to
        // `workspaceGitQueue` before they reach here, so this case only keeps the switch exhaustive.
        case .workspaceFileRead, .workspaceRevisionFileRead, .workspaceFileWrite, .workspaceFileCreateDirectory, .workspaceFileRename,
            .workspaceFileDelete, .workspaceDiffManifestChunk, .workspaceDiffManifestRelease, .workspaceDiffFileChunk, .workspaceFileList,
            .workspaceRefList:
            return try handleWorkspaceGitRequest(request)
        // Both transports divert the project `spaces.yaml` import/export commands (descriptor lane
        // `.projectConfigFile`) to `projectConfigFileQueue` before they reach here, so this case only keeps
        // the switch exhaustive.
        case .importProject, .exportProject: return try handleProjectConfigFileRequest(request)
        case .previewProject(let payload): return try handlePreviewProjectRequest(payload, context: context)
        case .listDirectories(let payload): return try handleListDirectoriesRequest(payload)
        case .workspaceCreateOptions(let payload): return try handleWorkspaceCreateOptionsRequest(payload, context: context)
        // Both transports divert `.createWorkspace` (descriptor lane `.workspaceCreate`) to
        // `workspaceCreateQueue` before it reaches here, so this case only keeps the switch exhaustive.
        case .createWorkspace: return try handleWorkspaceCreateLaneRequest(request)
        case .launchWorkspace(let payload): return try handleLaunchWorkspaceRequest(payload, context: context)
        case .restartWorkspace(let payload): return try handleRestartWorkspaceRequest(payload, context: context)
        case .updateProjectConfig(let payload): return try handleUpdateProjectConfigRequest(payload, context: context)
        case .updateProjectMetadata(let payload): return try handleUpdateProjectMetadataRequest(payload, context: context)
        case .updateWorkspaceConfig(let payload): return try handleUpdateWorkspaceConfigRequest(payload, context: context)
        case .updateWorkspaceMetadata(let payload): return try handleUpdateWorkspaceMetadataRequest(payload, context: context)
        // Plain SQLite CRUD against `workspace_review_comments` — no filesystem/git work, so unlike
        // workspaceFileRead/Write/Diff this has no need for the per-workspace `workspaceGitQueue`
        // serialization and runs inline on the main serial device-API queue like every other read: it's
        // read-only and fast, unlike upsert/delete/send below, which all divert to a terminal-control
        // lane instead (descriptor lane `.terminalControl`; see `SpacesDeviceAPICommandDescriptor`).
        case .workspaceReviewCommentList(let payload): return try handleWorkspaceReviewCommentListRequest(payload, context: context)
        case .openWorkspaceTerminal(let payload): return try handleOpenWorkspaceTerminalRequest(payload, context: context)
        case .startWorkspaceCommandSession(let payload): return try handleStartWorkspaceCommandSessionRequest(payload, context: context)
        case .resumeLostShell(let payload): return try handleResumeLostShellRequest(payload, context: context)
        case .resumePinnedThread(let payload): return try handleResumePinnedThreadRequest(payload, context: context)
        case .stopWorkspaceTerminal(let payload): return try handleStopWorkspaceTerminalRequest(payload, context: context)
        case .stopWorkspaceTerminalIfBareShell(let payload): return try handleStopWorkspaceTerminalIfBareShellRequest(payload, context: context)
        case .renameTerminalSession(let payload): return try handleRenameTerminalSessionRequest(payload, context: context)
        case .runWorkspaceProcess(let payload): return try handleRunWorkspaceProcessRequest(payload, context: context)
        case .stopWorkspaceProcess(let payload): return try handleStopWorkspaceProcessRequest(payload, context: context)
        case .restartWorkspaceProcess(let payload): return try handleRestartWorkspaceProcessRequest(payload, context: context)
        case .stopCodingAgent(let payload): return try handleStopCodingAgentRequest(payload, context: context)
        case .renameAgentSession(let payload): return try handleRenameAgentSessionRequest(payload, context: context)
        case .pinAgentSession(let payload): return try handlePinAgentSessionRequest(payload, context: context)
        case .unpinThread(let payload): return try handleUnpinThreadRequest(payload, context: context)
        case .renamePinnedThread(let payload): return try handleRenamePinnedThreadRequest(payload, context: context)
        case .dismissAlerts(let payload): return try handleDismissAlertsRequest(payload, context: context)
        case .registerPushNotifications(let payload): return try handleRegisterPushNotificationsRequest(payload, clientApp: request.clientApp)
        case .unregisterPushNotifications: return try handleUnregisterPushNotificationsRequest(clientApp: request.clientApp)
        case .visitTerminalSession(let payload): return try handleVisitTerminalSessionRequest(payload, context: context)
        case .setComeBackLater(let payload): return try handleSetComeBackLaterRequest(payload, context: context)
        // Both transports divert engine-blocking terminal commands and review-comment mutations to a
        // terminal-control lane before they reach here (descriptor lane `.terminalControl`; see
        // `SpacesDeviceAPICommandDescriptor`), so this case only keeps the switch exhaustive.
        case .terminalControl, .terminalPasteImage, .sendTerminalInput, .state, .workspaceReviewCommentsSend, .workspaceReviewCommentUpsert,
            .workspaceReviewCommentDelete:
            return try handleTerminalControlLaneRequest(request)
        case .tailTerminalOutput(let payload): return try handleTailTerminalOutputRequest(payload)
        // Both transports divert `terminalTranscript` to its own lane before it reaches here (descriptor
        // lane `.terminalTranscript`; see `SpacesDeviceAPICommandDescriptor`), so this case only keeps the
        // switch exhaustive.
        case .terminalTranscript: return try handleTerminalTranscriptLaneRequest(request)
        case .resolveTerminalLink(let payload): return try handleResolveTerminalLinkRequest(payload, context: context)
        case .readTerminalLinkChunk(let payload): return try handleReadTerminalLinkChunkRequest(payload)
        case .subscribe, .subscribeDeviceOverview, .subscribeDeviceResources, .subscribeWorkspaceDiffSignature, .subscribeWorkspaceFileSignature,
            .subscribeWorkspaceFileListSignature:
            return SpacesDeviceAPIResponse(ok: false, message: "Subscription requests must use the stream path.", errorCode: .misroutedRequest)
        case .agentHooksStatus, .readAgentUsage, .installAgentHooks, .trustAgentHooks, .stopCodexSharedServer:
            return try handleAgentHookRequest(request)
        case .spawnAgentSession(let payload): return try handleSpawnAgentSessionRequest(payload, context: context)
        case .listAgentSessions(let payload): return try handleListAgentSessionsRequest(payload, context: context)
        case .writeAgentBrief(let payload): return try handleWriteAgentBriefRequest(payload, context: context)
        case .readAgentBrief(let payload): return try handleReadAgentBriefRequest(payload, context: context)
        case .clearAgentBrief(let payload): return try handleClearAgentBriefRequest(payload, context: context)
        case .killAgentSession(let payload): return try handleKillAgentSessionRequest(payload, context: context)
        case .openServiceTunnel, .openPortTunnel:
            // Hijacks the connection into a raw byte pipe after this response, like a subscription;
            // it cannot be answered on the request/response path handled here.
            return SpacesDeviceAPIResponse(ok: false, message: "Tunnel requests must use the tunnel path.", errorCode: .misroutedRequest)
        case .createAutomation(let payload): return try handleCreateAutomationRequest(payload)
        case .updateAutomation(let payload): return try handleUpdateAutomationRequest(payload)
        case .setAutomationNextRun(let payload): return try handleSetAutomationNextRunRequest(payload)
        case .deleteAutomation(let payload): return try handleDeleteAutomationRequest(payload)
        case .listAutomations: return try handleListAutomationsRequest()
        case .listAutomationRuns(let payload): return try handleListAutomationRunsRequest(payload, context: context)
        case .triggerAutomation(let payload): return try handleTriggerAutomationRequest(payload, context: context)
        case .cancelAutomationRun(let payload): return try handleCancelAutomationRunRequest(payload, context: context)
        case .endAutomationAgents(let payload): return try handleEndAutomationAgentsRequest(payload, context: context)
        case .restoreSessions(let payload): return try handleRestoreSessionsRequest(payload, context: context)
        case .discardRestorableSessions(let payload): return try handleDiscardRestorableSessionsRequest(payload, context: context)
        // Both transports divert `listListeningPorts` to its own lane before it reaches here (descriptor
        // lane `.listeningPorts`), so this case only keeps the switch exhaustive.
        case .listListeningPorts: return try handleListListeningPortsRequest()
        case .searchAgentSessions(let payload): return try handleSearchAgentSessionsRequest(payload, context: context)
        case .resumeAgentSession(let payload): return try handleResumeAgentSessionRequest(payload, context: context)
        case .listSavedPrompts: return try handleListSavedPromptsRequest(context: context)
        case .createSavedPrompt(let payload): return try handleCreateSavedPromptRequest(payload, context: context)
        case .updateSavedPrompt(let payload): return try handleUpdateSavedPromptRequest(payload, context: context)
        case .deleteSavedPrompt(let payload): return try handleDeleteSavedPromptRequest(payload, context: context)
        case .recordSavedPromptUse(let payload): return try handleRecordSavedPromptUseRequest(payload, context: context)
        }
    }

    private func handleAgentHookRequest(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
        switch request.command {
        case .agentHooksStatus:
            return SpacesDeviceAPIResponse(
                ok: true, message: "Loaded agent hook status.", result: .agentHooksStatus(.init(agents: agentHookStatusLoader())))
        case .readAgentUsage:
            return SpacesDeviceAPIResponse(ok: true, message: "Loaded agent usage.", result: .agentUsage(.init(readings: agentUsageLoader())))
        case .installAgentHooks(let payload): return try handleInstallAgentHooksRequest(payload)
        case .trustAgentHooks(let payload): return try handleTrustAgentHooksRequest(payload)
        case .stopCodexSharedServer: return handleStopCodexSharedServerRequest()
        default: preconditionFailure("Only agent-hook commands run on the agent-hook queue.")
        }
    }

    #if canImport(Network) && canImport(Security)
        /// Hops onto `targetQueue`, runs `handler`, and marshals its result back onto `queue` for
        /// `completion`. The one async dispatch every fixed-queue lane's triple uses (see `queue(for:)`
        /// for which lanes those are); `.terminalControl` and `.workspaceGit` keep their own dispatch below
        /// instead of routing through here, because either would change what happens if `self` has already
        /// deallocated by the time `targetQueue` runs `handler` — `.terminalControl`'s lane must still be
        /// released, and `.workspaceGit`'s queue is resolved (and possibly minted) before this ever runs.
        private func dispatchAsync(
            on targetQueue: DispatchQueue, handler: @escaping (SpacesDeviceAPIServer) throws -> SpacesDeviceAPIResponse,
            completion: @escaping @Sendable (Result<SpacesDeviceAPIResponse, any Error>) -> Void
        ) {
            targetQueue.async { [weak self] in
                guard let self else { return }
                let result = Result { try handler(self) }
                self.queue.async { completion(result) }
            }
        }
    #endif

    #if os(Linux) && canImport(OpenSSL)
        /// Runs `handler` synchronously on `targetQueue`. The Linux counterpart to `dispatchAsync` above,
        /// for the same set of fixed-queue lanes and the same reason `.terminalControl`/`.workspaceGit`
        /// stay out of it.
        private func dispatchSync(on targetQueue: DispatchQueue, handler: (SpacesDeviceAPIServer) throws -> SpacesDeviceAPIResponse) throws
            -> SpacesDeviceAPIResponse
        { try targetQueue.sync { try handler(self) } }
    #endif

    #if canImport(Network) && canImport(Security)
        private func handleAgentHookRequestAsync(
            _ request: SpacesDeviceAPIRequest, completion: @escaping @Sendable (Result<SpacesDeviceAPIResponse, any Error>) -> Void
        ) { dispatchAsync(on: queue(for: .agentHook), handler: { try $0.handleAgentHookRequest(request) }, completion: completion) }
    #endif

    #if os(Linux) && canImport(OpenSSL)
        private func handleAgentHookRequestOnWorkerQueue(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
            try dispatchSync(on: queue(for: .agentHook)) { try $0.handleAgentHookRequest(request) }
        }
    #endif

    /// Runs one workspace-teardown command (descriptor lane `.workspaceTeardown`; see
    /// `SpacesDeviceAPICommandDescriptor`).
    ///
    /// The `RequestContext` is created here rather than passed in from `handleRequest` so its store and
    /// orchestrator are opened and used only on `workspaceTeardownQueue`, per the confinement rule: a
    /// `SQLiteStore` belongs to the queue that opened it. The workspace lifecycle lock inside the
    /// orchestrator still serializes this command against any other action on the same workspace.
    private func handleWorkspaceTeardownRequest(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
        let context = RequestContext { [self] store in deviceOrchestrator(store: store) }
        switch request.command {
        case .deleteProject(let payload): return try handleDeleteProjectRequest(payload, context: context)
        case .archiveWorkspace(let payload): return try handleArchiveWorkspaceRequest(payload, context: context)
        default: preconditionFailure("Only workspace-teardown commands (archive, delete) run on the workspace-teardown queue.")
        }
    }

    /// Runs `.stopWorkspace` (descriptor lane `.workspaceStop`; see `SpacesDeviceAPICommandDescriptor`) on
    /// its own serial queue, confined the same
    /// way `handleWorkspaceTeardownRequest` and `handleWorkspaceSetupRequest` confine their stores: a
    /// request handled on one queue must not touch a `SQLiteStore` opened on another.
    private func handleWorkspaceStopRequest(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
        let context = RequestContext { [self] store in deviceOrchestrator(store: store) }
        switch request.command {
        case .stopWorkspace(let payload): return try handleStopWorkspaceRequest(payload, context: context)
        default: preconditionFailure("Only `.stopWorkspace` runs on the workspace-stop queue.")
        }
    }

    /// Runs `.runWorkspaceSetup` (descriptor lane `.workspaceSetup`; see `SpacesDeviceAPICommandDescriptor`)
    /// on its own serial queue, confined the
    /// same way `handleWorkspaceTeardownRequest` confines its store and orchestrator, and for the same
    /// reason: setup and teardown never share a `RequestContext`, since a request handled on one queue
    /// must not touch a `SQLiteStore` opened on the other.
    private func handleWorkspaceSetupRequest(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
        let context = RequestContext { [self] store in deviceOrchestrator(store: store) }
        switch request.command {
        case .runWorkspaceSetup(let payload): return try handleRunWorkspaceSetupRequest(payload, context: context)
        default: preconditionFailure("Only `.runWorkspaceSetup` runs on the workspace-setup queue.")
        }
    }

    /// Runs `.startWorkspaceCommandSession` and `.resumeLostShell` (descriptor lane `.workspaceTerminalLaunch`;
    /// see `SpacesDeviceAPICommandDescriptor`) on their own serial
    /// queue, confined the same way `handleWorkspaceSetupRequest` confines its store and orchestrator.
    private func handleWorkspaceTerminalLaunchRequest(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
        let context = RequestContext { [self] store in deviceOrchestrator(store: store) }
        switch request.command {
        case .startWorkspaceCommandSession(let payload): return try handleStartWorkspaceCommandSessionRequest(payload, context: context)
        case .resumeLostShell(let payload): return try handleResumeLostShellRequest(payload, context: context)
        case .resumePinnedThread(let payload): return try handleResumePinnedThreadRequest(payload, context: context)
        case .resumeAgentSession(let payload): return try handleResumeAgentSessionRequest(payload, context: context)
        default:
            preconditionFailure(
                "Only `.startWorkspaceCommandSession`, `.resumeLostShell`, `.resumePinnedThread` and `.resumeAgentSession` run on the workspace-terminal-launch queue."
            )
        }
    }

    /// Runs `.createWorkspace` (descriptor lane `.workspaceCreate`; see
    /// `SpacesDeviceAPICommandDescriptor`) on its own serial queue, confined the same way the handlers
    /// above confine their store and orchestrator: a request handled on one queue must not touch a
    /// `SQLiteStore` opened on another. The project lifecycle gate inside `Orchestrator.createWorkspace`
    /// still serializes this against a delete of the same project, and the deferred setup script this
    /// command starts already runs on its own background queue with its own store.
    private func handleWorkspaceCreateLaneRequest(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
        let context = RequestContext { [self] store in deviceOrchestrator(store: store) }
        switch request.command {
        case .createWorkspace(let payload): return try handleCreateWorkspaceRequest(payload, context: context)
        default: preconditionFailure("Only `.createWorkspace` runs on the workspace-create queue.")
        }
    }

    /// Runs the two commands that clone from a git remote (descriptor lane `.projectClone`; see
    /// `SpacesDeviceAPICommandDescriptor`) on `projectCloneQueue`, confined the same way the handlers
    /// above confine their store.
    private func handleProjectCloneRequest(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
        let context = RequestContext { [self] store in deviceOrchestrator(store: store) }
        switch request.command {
        case .createProject(let payload): return try handleCreateProjectRequest(payload, context: context)
        case .previewGitProject(let payload): return try handleGitPreviewRequest(payload, context: context)
        default: preconditionFailure("Only the git project create/preview commands run on the project-clone queue.")
        }
    }

    /// Runs the project `spaces.yaml` import/export commands (descriptor lane `.projectConfigFile`; see
    /// `SpacesDeviceAPICommandDescriptor`) on `projectConfigFileQueue`, confined the same way the handlers
    /// above confine their store.
    private func handleProjectConfigFileRequest(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
        let context = RequestContext { [self] store in deviceOrchestrator(store: store) }
        switch request.command {
        case .importProject(let payload): return try handleImportProjectRequest(payload, context: context)
        case .exportProject(let payload): return try handleExportProjectRequest(payload, context: context)
        default: preconditionFailure("Only the project spaces.yaml import/export commands run on the project-config-file queue.")
        }
    }

    /// Runs one workspace file-read/write/create-directory/rename/delete/diff/file-list/ref-list command
    /// (descriptor lane `.workspaceGit`; see `SpacesDeviceAPICommandDescriptor`) on
    /// `workspaceGitQueue`, confined the same way the other per-family handlers above confine their store:
    /// a request handled on one queue must not touch a `SQLiteStore` opened on another.
    private func handleWorkspaceGitRequest(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
        let context = RequestContext { [self] store in deviceOrchestrator(store: store) }
        switch request.command {
        case .workspaceFileRead(let payload): return try handleWorkspaceFileReadRequest(payload, context: context)
        case .workspaceRevisionFileRead(let payload): return try handleWorkspaceRevisionFileReadRequest(payload, context: context)
        case .workspaceFileWrite(let payload): return try handleWorkspaceFileWriteRequest(payload, context: context)
        case .workspaceFileCreateDirectory(let payload): return try handleWorkspaceFileCreateDirectoryRequest(payload, context: context)
        case .workspaceFileRename(let payload): return try handleWorkspaceFileRenameRequest(payload, context: context)
        case .workspaceFileDelete(let payload): return try handleWorkspaceFileDeleteRequest(payload, context: context)
        case .workspaceDiffManifestChunk(let payload): return try handleWorkspaceDiffManifestChunkRequest(payload, context: context)
        case .workspaceDiffManifestRelease(let payload): return handleWorkspaceDiffManifestReleaseRequest(payload)
        case .workspaceDiffFileChunk(let payload): return try handleWorkspaceDiffFileChunkRequest(payload, context: context)
        case .workspaceFileList(let payload): return try handleWorkspaceFileListRequest(payload, context: context)
        case .workspaceRefList(let payload): return try handleWorkspaceRefListRequest(payload, context: context)
        default:
            preconditionFailure(
                "Only workspace file-read/write/create-directory/rename/delete/diff/file-list/ref-list commands run on the workspace-git queue.")
        }
    }

    /// Publishes `workspaceIDs` as being torn down for the duration of `teardown`, so an overview built
    /// while it runs reports them (see `SpacesDeviceOverviewPayload.workspaceIDsWithTeardownInFlight`).
    /// Registered before any teardown work starts and released in a `defer`, so a teardown that throws
    /// cannot leave a workspace reported as forever deleting.
    ///
    /// Registration happens inside the handler, after `workspaceTeardownQueue` dequeues the request, so a
    /// teardown queued behind an in-flight one waits without its ids registered and is absent from
    /// overviews until it starts. Accepted: the client that issued it marks the row locally for the whole
    /// mutation regardless, and the only misread is another client's timed-out request reconciling the
    /// still-listed workspace as a failed delete. That un-marks a row which disappears from the very next
    /// overview once the queued teardown runs, so it self-heals.
    private func withTeardownRegistered<T>(workspaceIDs: [String], teardown: () throws -> T) rethrows -> T {
        workspaceTeardownRegistry.register(workspaceIDs: workspaceIDs)
        defer { workspaceTeardownRegistry.release(workspaceIDs: workspaceIDs) }
        return try teardown()
    }

    #if canImport(Network) && canImport(Security)
        private func handleWorkspaceTeardownRequestAsync(
            _ request: SpacesDeviceAPIRequest, completion: @escaping @Sendable (Result<SpacesDeviceAPIResponse, any Error>) -> Void
        ) { dispatchAsync(on: queue(for: .workspaceTeardown), handler: { try $0.handleWorkspaceTeardownRequest(request) }, completion: completion) }

        private func handleWorkspaceStopRequestAsync(
            _ request: SpacesDeviceAPIRequest, completion: @escaping @Sendable (Result<SpacesDeviceAPIResponse, any Error>) -> Void
        ) { dispatchAsync(on: queue(for: .workspaceStop), handler: { try $0.handleWorkspaceStopRequest(request) }, completion: completion) }

        private func handleWorkspaceSetupRequestAsync(
            _ request: SpacesDeviceAPIRequest, completion: @escaping @Sendable (Result<SpacesDeviceAPIResponse, any Error>) -> Void
        ) { dispatchAsync(on: queue(for: .workspaceSetup), handler: { try $0.handleWorkspaceSetupRequest(request) }, completion: completion) }

        private func handleStartWorkspaceCommandSessionAsync(
            _ request: SpacesDeviceAPIRequest, completion: @escaping @Sendable (Result<SpacesDeviceAPIResponse, any Error>) -> Void
        ) {
            dispatchAsync(
                on: queue(for: .workspaceTerminalLaunch), handler: { try $0.handleWorkspaceTerminalLaunchRequest(request) }, completion: completion)
        }

        private func handleWorkspaceCreateRequestAsync(
            _ request: SpacesDeviceAPIRequest, completion: @escaping @Sendable (Result<SpacesDeviceAPIResponse, any Error>) -> Void
        ) { dispatchAsync(on: queue(for: .workspaceCreate), handler: { try $0.handleWorkspaceCreateLaneRequest(request) }, completion: completion) }

        private func handleProjectCloneRequestAsync(
            _ request: SpacesDeviceAPIRequest, completion: @escaping @Sendable (Result<SpacesDeviceAPIResponse, any Error>) -> Void
        ) { dispatchAsync(on: queue(for: .projectClone), handler: { try $0.handleProjectCloneRequest(request) }, completion: completion) }

        private func handleProjectConfigFileRequestAsync(
            _ request: SpacesDeviceAPIRequest, completion: @escaping @Sendable (Result<SpacesDeviceAPIResponse, any Error>) -> Void
        ) { dispatchAsync(on: queue(for: .projectConfigFile), handler: { try $0.handleProjectConfigFileRequest(request) }, completion: completion) }

        private func handleTerminalTranscriptRequestAsync(
            _ request: SpacesDeviceAPIRequest, completion: @escaping @Sendable (Result<SpacesDeviceAPIResponse, any Error>) -> Void
        ) {
            dispatchAsync(
                on: queue(for: .terminalTranscript), handler: { try $0.handleTerminalTranscriptLaneRequest(request) }, completion: completion)
        }

        private func handleListeningPortsRequestAsync(
            _ request: SpacesDeviceAPIRequest, completion: @escaping @Sendable (Result<SpacesDeviceAPIResponse, any Error>) -> Void
        ) { dispatchAsync(on: queue(for: .listeningPorts), handler: { try $0.handleListListeningPortsRequest() }, completion: completion) }

        private func handleWorkspaceGitRequestAsync(
            _ request: SpacesDeviceAPIRequest, completion: @escaping @Sendable (Result<SpacesDeviceAPIResponse, any Error>) -> Void
        ) {
            let workspaceID = workspaceGitQueueWorkspaceID(for: request)
            let exists: Bool
            do { exists = try workspaceExistsForGitQueueRouting(workspaceID: workspaceID) } catch {
                completion(.failure(error))
                return
            }
            guard exists else {
                // Answered here, before `workspaceGitQueue(for:)` runs, so a nonexistent/spoofed workspace
                // id never mints an entry in `workspaceGitQueuesByWorkspaceID` (see that dictionary's doc
                // comment for the accepted remainder this still leaves for a genuinely-deleted workspace).
                completion(.success(SpacesDeviceAPIServer.failureResponse(for: Self.workspaceNotFoundError(workspaceID: workspaceID))))
                return
            }
            // Called already confined to `queue` (see `processBufferedLines`), so resolving (and, on first
            // use, creating) the per-workspace queue here is safe before hopping off `queue` to run the git
            // work itself. The queue is resolved dynamically per-workspace, so this can't route through
            // `dispatchAsync`'s fixed `queue(for:)` lookup; only the final hop matches that shape.
            dispatchAsync(on: workspaceGitQueue(for: workspaceID), handler: { try $0.handleWorkspaceGitRequest(request) }, completion: completion)
        }
    #endif

    #if os(Linux) && canImport(OpenSSL)
        private func handleWorkspaceTeardownRequestOnWorkerQueue(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
            try dispatchSync(on: queue(for: .workspaceTeardown)) { try $0.handleWorkspaceTeardownRequest(request) }
        }

        private func handleWorkspaceStopRequestOnWorkerQueue(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
            try dispatchSync(on: queue(for: .workspaceStop)) { try $0.handleWorkspaceStopRequest(request) }
        }

        private func handleWorkspaceSetupRequestOnWorkerQueue(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
            try dispatchSync(on: queue(for: .workspaceSetup)) { try $0.handleWorkspaceSetupRequest(request) }
        }

        private func handleStartWorkspaceCommandSessionOnWorkerQueue(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
            try dispatchSync(on: queue(for: .workspaceTerminalLaunch)) { try $0.handleWorkspaceTerminalLaunchRequest(request) }
        }

        private func handleWorkspaceCreateRequestOnWorkerQueue(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
            try dispatchSync(on: queue(for: .workspaceCreate)) { try $0.handleWorkspaceCreateLaneRequest(request) }
        }

        private func handleProjectCloneRequestOnWorkerQueue(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
            try dispatchSync(on: queue(for: .projectClone)) { try $0.handleProjectCloneRequest(request) }
        }

        private func handleProjectConfigFileRequestOnWorkerQueue(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
            try dispatchSync(on: queue(for: .projectConfigFile)) { try $0.handleProjectConfigFileRequest(request) }
        }

        private func handleTerminalTranscriptRequestOnWorkerQueue(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
            try dispatchSync(on: queue(for: .terminalTranscript)) { try $0.handleTerminalTranscriptLaneRequest(request) }
        }

        private func handleListeningPortsRequestOnWorkerQueue() throws -> SpacesDeviceAPIResponse {
            try dispatchSync(on: queue(for: .listeningPorts)) { try $0.handleListListeningPortsRequest() }
        }

        private func handleWorkspaceGitRequestOnWorkerQueue(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
            let workspaceID = workspaceGitQueueWorkspaceID(for: request)
            guard try workspaceExistsForGitQueueRouting(workspaceID: workspaceID) else {
                // Answered here, before `workspaceGitQueue(for:)` runs, so a nonexistent/spoofed workspace
                // id never mints an entry in `workspaceGitQueuesByWorkspaceID` (see that dictionary's doc
                // comment for the accepted remainder this still leaves for a genuinely-deleted workspace).
                return SpacesDeviceAPIServer.failureResponse(for: Self.workspaceNotFoundError(workspaceID: workspaceID))
            }
            // Unlike the macOS path above, this runs off `queue` (see the caller), so resolving the
            // per-workspace queue must itself hop onto `queue` rather than touching the dictionary directly.
            let targetQueue = try syncOnQueue { workspaceGitQueue(for: workspaceID) }
            return try dispatchSync(on: targetQueue) { try $0.handleWorkspaceGitRequest(request) }
        }
    #endif

    /// Runs one engine-blocking terminal command or Code pane review-comment mutation (descriptor lane
    /// `.terminalControl`; see `SpacesDeviceAPICommandDescriptor`). Terminal handlers read session files and
    /// talk to a control socket;
    /// review-comment handlers open their own `SQLiteStore` because this request bypasses the
    /// queue-confined `RequestContext` created by `handleRequest`.
    private func handleTerminalControlLaneRequest(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
        switch request.command {
        case .terminalControl(let payload): return try handleTerminalControlRequest(payload)
        case .terminalPasteImage(let payload): return try handleTerminalPasteImageRequest(payload)
        case .sendTerminalInput(let payload): return try handleSendTerminalInputRequest(payload)
        case .state(let payload): return try handleStateRequest(payload)
        case .workspaceReviewCommentsSend(let payload): return try handleWorkspaceReviewCommentsSendRequest(payload)
        case .workspaceReviewCommentUpsert(let payload): return try handleWorkspaceReviewCommentUpsertRequest(payload)
        case .workspaceReviewCommentDelete(let payload): return try handleWorkspaceReviewCommentDeleteRequest(payload)
        default: preconditionFailure("Only engine-blocking terminal commands and review-comment mutations run on a terminal-control lane.")
        }
    }

    #if canImport(Network) && canImport(Security)
        // Bespoke, not routed through `dispatchAsync`: the retained lane must be released even if `self`
        // has deallocated by the time it runs, so the release has to live in a `defer` that closes over
        // `terminalControlLanes` independently of `self` — `dispatchAsync`'s `guard let self else { return }`
        // runs the handler only when `self` is still alive and has no way to run a caller-supplied cleanup
        // on the nil-self path.
        private func handleTerminalControlRequestAsync(
            _ request: SpacesDeviceAPIRequest, completion: @escaping @Sendable (Result<SpacesDeviceAPIResponse, any Error>) -> Void
        ) {
            let sessionID = request.sessionID
            let lane = terminalControlLanes.retain(forSessionID: sessionID)
            let enqueuedAt = Self.laneWaitClock()
            lane.async { [weak self, terminalControlLanes] in
                // Released before anything can throw or return early, so a lane can never be stranded
                // holding a count for a request that already finished.
                defer { terminalControlLanes.release(forSessionID: sessionID) }
                guard let self else { return }
                self.logTerminalControlLaneWait(request, enqueuedAt: enqueuedAt)
                let result = Result { try self.handleTerminalControlLaneRequest(request) }
                self.queue.async { completion(result) }
            }
        }
    #endif

    #if os(Linux) && canImport(OpenSSL)
        private func handleTerminalControlRequestOnWorkerQueue(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
            let sessionID = request.sessionID
            let lane = terminalControlLanes.retain(forSessionID: sessionID)
            defer { terminalControlLanes.release(forSessionID: sessionID) }
            let enqueuedAt = Self.laneWaitClock()
            return try lane.sync {
                logTerminalControlLaneWait(request, enqueuedAt: enqueuedAt)
                return try handleTerminalControlLaneRequest(request)
            }
        }
    #endif

    /// The enqueue instant a lane-wait metric is measured from, and zero when the perf log is off. Reading
    /// the clock is the only cost this metric would impose on a normal build, and it sits on the path every
    /// keystroke takes, so a build that will never emit the metric does not pay for it.
    private static func laneWaitClock() -> UInt64 { TerminalPerformance.isEnabled ? DispatchTime.now().uptimeNanoseconds : 0 }

    /// How long this request waited for its session's control lane, measured enqueue-to-dequeue.
    ///
    /// Handler duration alone cannot tell a slow engine from a queued keystroke, and the queueing is what
    /// the per-session lanes exist to remove, so the wait is what has to be measurable to attribute a
    /// before/after. DEBUG-gated through `TerminalPerformance` like every other perf metric; the wait is
    /// routinely sub-millisecond, so the microsecond figure rides in `detail` where the millisecond field
    /// would round it to zero.
    private func logTerminalControlLaneWait(_ request: SpacesDeviceAPIRequest, enqueuedAt: UInt64) {
        guard TerminalPerformance.isEnabled else { return }
        let waitNanoseconds = DispatchTime.now().uptimeNanoseconds &- enqueuedAt
        TerminalPerformance.logMetric(
            "device_api_control_lane_wait", target: request.sessionID ?? "-", elapsedMS: Int(waitNanoseconds / 1_000_000), success: true,
            detail: "command=\(request.commandName) wait_us=\(waitNanoseconds / 1000)")
    }

    /// Idempotently installs Spaces lifecycle hooks for the requested agents into this daemon's home
    /// directory, then returns fresh status for every supported agent. Rejects an empty request.
    ///
    /// A per-agent failure is reported inside the payload rather than as a rejected request: agents are
    /// installed independently, and the caller has to learn which ones landed so it can record them and
    /// retry only the rest. Only a missing `spaces` CLI, which makes every hook unwritable, throws.
    private func handleInstallAgentHooksRequest(_ payload: SpacesDeviceInstallAgentHooksRequest) throws -> SpacesDeviceAPIResponse {
        guard !payload.kinds.isEmpty else {
            return SpacesDeviceAPIResponse(ok: false, message: "No coding agents specified.", errorCode: .invalidArgument)
        }
        let outcome = try agentHookInstallHandler(payload.kinds)
        let message =
            outcome.failures.isEmpty
            ? "Installed agent hooks." : "Installed agent hooks, except: \(outcome.failures.map(\.message).joined(separator: " "))"
        return SpacesDeviceAPIResponse(ok: true, message: message, result: .agentHooksInstall(outcome))
    }

    /// Records the agent's trust in the Spaces hooks installed in this daemon's home, through the agent
    /// itself, then returns fresh status for every supported agent. The agent's refusal is reported
    /// inside the payload, like an install's per-agent failure, so the caller still gets the status it
    /// left behind; only a missing `spaces` CLI, which leaves no hook to match, throws.
    private func handleTrustAgentHooksRequest(_ payload: SpacesDeviceTrustAgentHooksRequest) throws -> SpacesDeviceAPIResponse {
        let outcome = try agentHookTrustHandler(payload.kind)
        let message =
            outcome.failures.isEmpty ? "Trusted agent hooks." : "Did not trust agent hooks: \(outcome.failures.map(\.message).joined(separator: " "))"
        return SpacesDeviceAPIResponse(ok: true, message: message, result: .agentHooksInstall(outcome))
    }

    /// Stops Codex's shared background server in this daemon's home, then returns fresh status for every
    /// supported agent. Codex's refusal is reported inside the payload, like a trust's, so the caller
    /// still gets the status the attempt left behind.
    private func handleStopCodexSharedServerRequest() -> SpacesDeviceAPIResponse {
        let outcome = codexSharedServerStopHandler()
        let message =
            outcome.failures.isEmpty
            ? "Stopped Codex's shared server." : "Did not stop Codex's shared server: \(outcome.failures.map(\.message).joined(separator: " "))"
        return SpacesDeviceAPIResponse(ok: true, message: message, result: .agentHooksInstall(outcome))
    }

    /// Refuses a request that reached its dispatch point after the server stopped. Must be called on the
    /// Device API queue, in the same critical section as the work it guards — `stop()` and
    /// `resetPairingsAndStop()` publish `acceptingRequests` there, so a check taken on any other queue,
    /// or in a separate hop, is only a snapshot of a state that can change before the work runs.
    ///
    /// The refusal reaches the client as a coded failure rather than a bare socket close: both transports
    /// already flatten a thrown error into `(ok: false, message:)` and then drop the connection, so this
    /// closes the connection exactly as the pre-dispatch admission check does while telling the client
    /// why. It maps through `errorCode(for:)`'s default to `.internalError`, which is the right shape: the
    /// request was well formed and the client should redial, not correct it.
    func admitOnQueue() throws { guard acceptingRequests else { throw AdmissionRefused() } }

    /// Thrown by `admitOnQueue`. A named type rather than a coded `NSError` because one transport has to
    /// recognize it: on Linux a plain request socket is never registered with the stop sweep, so its own
    /// thread must close it when admission is refused (see `LinuxServer.handleClient`). Everywhere else it
    /// is just another thrown error that the flatten points turn into a failure response.
    struct AdmissionRefused: LocalizedError { var errorDescription: String? { "The Spaces Device API stopped accepting requests." } }

    private func authorize(_ request: SpacesDeviceAPIRequest) throws {
        guard !request.command.isPairingCommand else { return }
        do { try pairingStore.authorize(clientApp: request.clientApp, authToken: request.authToken) } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            throw NSError(domain: "SpacesDeviceAPIServer", code: 401, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    #if os(Linux) && canImport(OpenSSL)
        /// Admits and authorizes on `queue`, in the one hop every worker-queue lane but `.mainQueue` takes
        /// before handing off to its own handler (`.mainQueue` folds this same check into the single
        /// `syncOnQueue` call that also runs `handleRequest`, so it does not call this). Riding both checks
        /// in one hop, rather than two, keeps a teardown from landing between the check and the work (see
        /// `admitOnQueue`'s doc comment). The Darwin transport never needs this: it admits/authorizes once
        /// on `queue` before it ever branches on lane (see `dispatchOnDeviceAPIQueue`), so its worker-queue
        /// handlers only need to hop, not re-check.
        private func admitAndAuthorizeOnQueue(_ request: SpacesDeviceAPIRequest) throws {
            try syncOnQueue {
                try admitOnQueue()
                try authorize(request)
            }
        }
    #endif

    /// Maps a thrown error to its wire failure category at the top-level flatten points, where a typed
    /// error collapses into `(ok:false, message:)`. `authorize` and `resolvedRunningProcessID` rewrap
    /// failures as `NSError(domain: "SpacesDeviceAPIServer")` carrying the HTTP-like status in `code`,
    /// so those codes drive the mapping directly; `SpacesDevicePairingError` and `AgentHookInstallerError`
    /// are likewise Device API-specific pre-checks. The classification shared with the profile transport
    /// (`SpacesDaemonErrorClassification.errorCode(_:)`, so a client sees one code for one cause regardless
    /// of transport) lives in `SpacesDeviceWireErrorClassification`.
    static func errorCode(for error: any Error) -> SpacesDeviceErrorCode {
        let nsError = error as NSError
        if nsError.domain == "SpacesDeviceAPIServer" {
            switch nsError.code {
            case 401: return .unauthorized
            case 400: return .invalidArgument
            case 404: return .notFound
            default: return .internalError
            }
        }
        if error is SpacesDevicePairingError { return .unauthorized }
        // The daemon's host has no installed Spaces CLI, which every hook command needs; the request was well
        // formed, so this is the host lacking a capability rather than a client mistake.
        if error is AgentHookInstallerError { return .capabilityMissing }
        return SpacesDeviceWireErrorClassification.errorCode(error)
    }

    static func failureResponse(for error: any Error) -> SpacesDeviceAPIResponse {
        let nsError = error as NSError
        // The "SpacesDeviceAPIServer" domain is this file's own typed-error convention (see
        // `errorCode(for:)`): every throw site in that domain sets `NSLocalizedDescriptionKey` to the exact
        // client-facing string it wants surfaced. Read that directly rather than falling through to
        // `String(describing:)`, whose default `NSError` rendering wraps the message in
        // `Error Domain=... Code=... "message" UserInfo={...}` instead of returning it bare. This only
        // narrows the fallback for our own domain — other error types (`LocalizedError` conformers, plain
        // Swift errors with no domain-specific convention) are unaffected and keep their existing rendering.
        let message: String
        if nsError.domain == "SpacesDeviceAPIServer", let explicit = nsError.userInfo[NSLocalizedDescriptionKey] as? String {
            message = explicit
        } else {
            message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
        return SpacesDeviceAPIResponse(ok: false, message: message, errorCode: errorCode(for: error))
    }

    /// True for the two failures that end a request connection instead of leaving it open for the next
    /// request: an authorization failure means the client cannot be trusted with anything else it sends
    /// until it re-pairs, and `AdmissionRefused` means this server has stopped accepting requests at all.
    /// Every other thrown request error is an ordinary, recoverable failure (bad argument, missing
    /// session, and so on) that both transports answer and then keep the connection open for. Both
    /// transports ask this one predicate so they cannot drift on which failures end a connection.
    static func closesConnectionOnFailure(_ error: any Error) -> Bool { error is AdmissionRefused || errorCode(for: error) == .unauthorized }

    private func handleTerminalControlRequest(_ payload: SpacesDeviceTerminalControlRequest) throws -> SpacesDeviceAPIResponse {
        let sessionID = payload.sessionID
        let clientID = Self.normalizedClientID(payload.clientID)
        trace(
            "terminal_control_request source_session=\(sessionID) target_session=\(sessionID) client=\(clientID ?? payload.client?.id ?? "-") command=\(payload.action.rawValue)"
        )
        let terminalCommand = Self.terminalControlCommand(from: payload, clientID: clientID)
        if terminalCommand.requiresOwnerClientID, clientID == nil {
            return SpacesDeviceAPIResponse(ok: false, message: "Missing device client ID.", errorCode: .invalidArgument)
        }

        let startedAt = Date()
        let paths = try TerminalSessionPaths.forSession(id: sessionID)
        if let runtimeState = try? TerminalSessionPersistence.readRuntimeState(paths: paths), !runtimeState.state.isInteractive {
            return SpacesDeviceAPIResponse(ok: false, message: "Terminal session '\(sessionID)' is not running.", errorCode: .sessionNotRunning)
        }
        guard FileManager.default.fileExists(atPath: paths.controlSocketPath) else {
            return SpacesDeviceAPIResponse(ok: false, message: "Terminal session '\(sessionID)' is not available.", errorCode: .sessionNotAvailable)
        }

        let attributes: [String: String] = [
            "action": payload.action.rawValue, "client_id": clientID ?? "nil", "owner_epoch": payload.ownerEpoch.map(String.init) ?? "nil",
        ]
        let terminalRequest = TerminalControlRequest(command: terminalCommand)
        let dispatchStartedAt = Date()
        logDeviceAPIPerformance(sessionID: sessionID, name: "terminal_control_dispatch_begin", attributes: attributes)
        let response = try TerminalControlClient.send(request: terminalRequest, socketPath: paths.controlSocketPath)
        let dispatchMS = TerminalPerformance.elapsedMS(since: dispatchStartedAt)
        var responseAttributes = attributes
        responseAttributes["ok"] = response.ok ? "1" : "0"
        responseAttributes["control_socket_ms"] = String(dispatchMS)
        logDeviceAPIPerformance(sessionID: sessionID, name: "terminal_control_dispatch_end", elapsedMS: dispatchMS, attributes: responseAttributes)
        TerminalPerformance.logMetric(
            "device_api_\(payload.action.rawValue)", target: "session=\(sessionID)", elapsedMS: TerminalPerformance.elapsedMS(since: startedAt),
            success: response.ok)
        // The Device API answers a heartbeat with session state, which the local control-socket contract
        // (`TerminalControlCommand.includesSessionStateOnSuccess`) does not: a remote viewer's heartbeat is
        // the round trip it makes when it returns from the background, so carrying state on it is what lets
        // that resume skip a second request. Local panes heartbeat on a timer and want no state at all.
        //
        // Every Device API heartbeat answers with state; there is no request-side opt-in. What the state
        // carries follows `includesRenderUpdate`: a heartbeat that wants the screen (a viewer resuming from
        // the background) gets it, or metadata only when its held frame is still current; a keep-alive that
        // only needs the lease verdict sets it false and gets metadata alone, with no snapshot export.
        let includesSessionState = terminalCommand.includesSessionStateOnSuccess || payload.action == .heartbeat
        // The reader says whether its acknowledgment carries the screen, exactly as a `.state` request does,
        // because the two clients that take a session over need different answers and the action alone
        // cannot tell them apart. The iOS viewer asks for none on a takeover: it holds its first paint until
        // a frame at its own grid arrives, and it takes the transfer's frame from the `attachment_state`
        // broadcast the daemon sends every subscriber. The Mac's paired-device pane keeps the screen,
        // because `DeviceTerminalSessionStateModel.apply` orders every payload by `emittedAt`, so a
        // frameless acknowledgment that outran that broadcast would make the pane discard the broadcast as
        // older and leave it with no frame for the new owner epoch.
        let stateRead: TerminalOneShotStateRead = payload.includesRenderUpdate ? .screen(heldFrame: payload.heldFrameIdentity) : .metadataOnly
        let sessionState = response.ok && includesSessionState ? try? loadCurrentState(sessionID: sessionID, read: stateRead) : nil
        responseAttributes["include_session_state"] = sessionState == nil ? "0" : "1"
        logDeviceAPIPerformance(
            sessionID: sessionID, name: "terminal_control_response_ready", elapsedMS: TerminalPerformance.elapsedMS(since: startedAt),
            attributes: responseAttributes)
        let result = sessionState.map(SpacesDeviceAPIResult.terminalState)
        return SpacesDeviceAPIResponse(ok: response.ok, message: response.message, errorCode: response.errorCode, result: result)
    }

    private static func terminalControlCommand(from payload: SpacesDeviceTerminalControlRequest, clientID: String?) -> TerminalControlCommand {
        switch payload.action {
        case .attach:
            .attach(TerminalControlAttachPayload(client: payload.client, attachmentMode: payload.attachmentMode, appearance: payload.appearance))
        case .detach: .detach(TerminalControlClientPayload(clientID: clientID))
        case .heartbeat: .heartbeat(TerminalControlClientPayload(clientID: clientID))
        case .takeover: .takeover(TerminalControlClientPayload(clientID: clientID))
        case .send:
            .send(
                TerminalControlSendPayload(
                    text: payload.text, bytes: nil, clientID: clientID, ownerEpoch: payload.ownerEpoch, appendNewline: payload.appendNewline,
                    asPaste: payload.asPaste))
        case .key: .key(TerminalControlKeyPayload(key: payload.key, clientID: clientID, ownerEpoch: payload.ownerEpoch))
        case .clearScreen: .clearScreen(TerminalControlOwnerPayload(clientID: clientID, ownerEpoch: payload.ownerEpoch))
        case .scrollToBottom: .scrollToBottom(TerminalControlOwnerPayload(clientID: clientID, ownerEpoch: payload.ownerEpoch))
        case .resize:
            .resize(
                TerminalControlResizePayload(
                    clientID: clientID, columns: payload.columns, rows: payload.rows, ownerEpoch: payload.ownerEpoch,
                    resizeSerial: payload.resizeSerial))
        case .scroll:
            .scroll(
                TerminalControlScrollPayload(
                    clientID: clientID, ownerEpoch: payload.ownerEpoch, scrollHorizontal: payload.scrollHorizontal,
                    scrollVertical: payload.scrollVertical, scrollMods: payload.scrollMods, scrollPointerX: payload.scrollPointerX,
                    scrollPointerY: payload.scrollPointerY, scrollPointerMods: payload.scrollPointerMods))
        case .mouseButton:
            .mouseButton(
                TerminalControlMouseButtonPayload(
                    clientID: clientID, ownerEpoch: payload.ownerEpoch, button: payload.mouseButton, pressed: payload.mousePressed,
                    pointerX: payload.mousePointerX, pointerY: payload.mousePointerY, pointerMods: payload.mousePointerMods))
        case .mouseMotion:
            .mouseMotion(
                TerminalControlMouseMotionPayload(
                    clientID: clientID, ownerEpoch: payload.ownerEpoch, pointerX: payload.mousePointerX, pointerY: payload.mousePointerY,
                    pointerMods: payload.mousePointerMods))
        case .setAppearance: .setAppearance(TerminalControlSetAppearancePayload(clientID: clientID, appearance: payload.appearance))
        }
    }

    /// Agent-facing one-shot input: token-authorized like every command but deliberately not
    /// attachment- or owner-epoch-gated, because orchestrator agents write into sessions they never
    /// attach to or render. Mirrors the local profile `terminalSend` contract.
    private func handleSendTerminalInputRequest(_ payload: SpacesDeviceTerminalInputRequest) throws -> SpacesDeviceAPIResponse {
        let sessionID = payload.sessionID
        let hasText = payload.text != nil
        let hasBytes = payload.bytes != nil
        guard hasText || hasBytes else {
            return SpacesDeviceAPIResponse(ok: false, message: "text or bytes is required.", errorCode: .invalidArgument)
        }
        guard !(hasText && hasBytes) else {
            return SpacesDeviceAPIResponse(ok: false, message: "Provide text or bytes, not both.", errorCode: .invalidArgument)
        }

        let paths = try TerminalSessionPaths.forSession(id: sessionID)
        if let runtimeState = try? TerminalSessionPersistence.readRuntimeState(paths: paths), !runtimeState.state.isInteractive {
            return SpacesDeviceAPIResponse(ok: false, message: "Terminal session '\(sessionID)' is not running.", errorCode: .sessionNotRunning)
        }
        guard FileManager.default.fileExists(atPath: paths.controlSocketPath) else {
            return SpacesDeviceAPIResponse(ok: false, message: "Terminal session '\(sessionID)' is not available.", errorCode: .sessionNotAvailable)
        }
        let response = try TerminalControlClient.send(
            request: TerminalControlRequest(
                command: .send(
                    TerminalControlSendPayload(
                        text: payload.text, bytes: payload.bytes, clientID: nil, ownerEpoch: nil, appendNewline: payload.appendNewline))),
            socketPath: paths.controlSocketPath)
        return SpacesDeviceAPIResponse(ok: response.ok, message: response.message, errorCode: response.errorCode)
    }

    /// Agent-facing rendered tail of the session's output log, mirroring the local profile
    /// `terminalTail` contract (VT replay through `TerminalOutputTail`).
    private func handleTailTerminalOutputRequest(_ payload: SpacesDeviceTerminalTailRequest) throws -> SpacesDeviceAPIResponse {
        let sessionID = payload.sessionID
        let lineCount = max(payload.lines ?? 20, 1)
        let paths = try TerminalSessionPaths.forSession(id: sessionID)
        guard FileManager.default.fileExists(atPath: paths.outputPath) else {
            return SpacesDeviceAPIResponse(ok: false, message: "Terminal session '\(sessionID)' has no output yet.", errorCode: .sessionNotAvailable)
        }
        let output = try TerminalOutputTail.tail(path: paths.outputPath, lineCount: lineCount)
        return SpacesDeviceAPIResponse(ok: true, message: "Read terminal output.", result: .terminalOutput(.init(text: output)))
    }

    /// Runs the `terminalTranscript` command (descriptor lane `.terminalTranscript`; see
    /// `SpacesDeviceAPICommandDescriptor`) on `terminalTranscriptQueue`, off the shared state queue the
    /// preamble replay would otherwise stall.
    /// Lists the loopback-reachable TCP listeners on this device, each attributed to the live terminal it
    /// runs in when there is one. The daemon and (on macOS) its router are left out, the same two
    /// processes the resources stream reports as "Spaces itself".
    private func handleListListeningPortsRequest() throws -> SpacesDeviceAPIResponse {
        let terminals = try liveTerminalSessions().compactMap { entry -> SpacesDeviceListeningPortResolver.TerminalShell? in
            guard let childPID = entry.runtimeState.childPID, childPID > 0 else { return nil }
            return SpacesDeviceListeningPortResolver.TerminalShell(
                sessionID: entry.sessionID, workspaceID: entry.workspaceID, shellProcessID: Int32(childPID))
        }
        var excludedProcessIDs: Set<Int32> = [getpid()]
        #if os(macOS)
            if let routerProcessID = CaddyRouterProcessLocator().currentProcessID() { excludedProcessIDs.insert(routerProcessID) }
        #endif
        let ports = SpacesDeviceListeningPortResolver.resolve(
            sockets: ListeningTCPSocketEnumerator.listeningSockets(), terminals: terminals, excludedProcessIDs: excludedProcessIDs)
        return SpacesDeviceAPIResponse(
            ok: true, message: "Listed listening ports.", result: .listeningPorts(SpacesDeviceListeningPortsResult(ports: ports)))
    }

    private func handleTerminalTranscriptLaneRequest(_ request: SpacesDeviceAPIRequest) throws -> SpacesDeviceAPIResponse {
        switch request.command {
        case .terminalTranscript(let payload): return try handleTerminalTranscriptRequest(payload)
        default: preconditionFailure("Only the terminalTranscript command runs on the terminal-transcript queue.")
        }
    }

    /// Read-only range of the session's persisted output transcript, for client-local scrollback replay.
    /// Not interactivity-gated: it exposes the same append-only `output.log` bytes `tailTerminalOutput`
    /// already renders, and an ended session is one of the cases that needs it.
    ///
    /// The bytes are returned as a raw DEFLATE stream: terminal output is highly redundant text, and a
    /// megabyte page of it crosses a phone's link several times faster compressed.
    private func handleTerminalTranscriptRequest(_ payload: SpacesDeviceTerminalTranscriptRequest) throws -> SpacesDeviceAPIResponse {
        let sessionID = payload.sessionID
        // A non-positive cap has no valid suffix or continuation to serve: `terminalTranscriptRead` would
        // clamp it to zero bytes and still fall onto the suffix path, where `statePreamble` replays the
        // entire transcript to describe a cut it never makes, burning the shared transcript queue for a
        // response the client asked to be empty.
        guard payload.maxBytes > 0 else {
            return SpacesDeviceAPIResponse(ok: false, message: "maxBytes must be positive.", errorCode: .invalidArgument)
        }
        let paths = try TerminalSessionPaths.forSession(id: sessionID)
        guard FileManager.default.fileExists(atPath: paths.outputPath) else {
            return SpacesDeviceAPIResponse(ok: false, message: "Terminal session '\(sessionID)' has no output yet.", errorCode: .sessionNotAvailable)
        }
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: paths.outputPath))
        defer { try? handle.close() }
        // Taken from the open descriptor, so it names the file these bytes come from even if a trim
        // renames a replacement over the path a moment later. Serving it back is what lets the client's
        // next continuation be verified (see `continuationTranscriptData`).
        let fileIdentity = try TerminalTranscriptFileIdentity.of(handle)
        let totalBytes = try handle.seekToEnd()
        // The preamble grid (columns/rows) only shapes how a suffix rebuild renders; a session that has
        // never reported one (no runtime row yet) gets the conventional 80x24, the same shape every other
        // grid-less reader assumes. Reading it before the bytes is safe because a stale grid from a
        // relaunch just reflows the replay, it does not mislabel it, so this read does not need to wait
        // for the identity ordering below.
        let gridState = try? TerminalSessionPersistence.readRuntimeState(paths: paths)
        let read = try Self.terminalTranscriptRead(
            handle: handle, totalBytes: totalBytes, fileIdentity: fileIdentity, payload: payload, columns: gridState?.columns ?? 80,
            rows: gridState?.rows ?? 24)
        // Carries the current run's identity so the client can reject a fetch that straddled a relaunch:
        // a relaunch truncates `output.log`, so `read.data` above could belong to a newer run than the one
        // the client's replay was armed against. `nil` when no runtime state exists yet.
        //
        // Read AFTER `read.data` is pinned, never before: a relaunch between the two writes a new runtime
        // row and truncates the transcript, so reading the identity first can pair an old identity with
        // bytes a relaunch already replaced underneath it, which is exactly the mismatch this field exists
        // to catch. Taken in this order the only possible stale pairing is the harmless one - the newer
        // run's identity over the older run's bytes, which the client rejects and reads again.
        //
        // Accepted window: the relaunch truncates `output.log` before the new runtime row is committed
        // (the row is written behind the in-memory state), so a read landing in those milliseconds can
        // still pair the previous identity with the new run's first bytes, and a client armed to that
        // identity installs them. It cannot last: the state payload carrying the new run key follows
        // within the same relaunch, and both clients discard the replay on a run-key change.
        let identityState = try? TerminalSessionPersistence.readRuntimeState(paths: paths)
        // `deflate` rejects empty input, so a read that returned nothing stays an empty field the client
        // never inflates.
        let compressed = read.data.isEmpty ? Data() : try GhosttyRenderUpdateBodyCompression.deflate(read.data)
        return SpacesDeviceAPIResponse(
            ok: true, message: "Read terminal transcript.",
            result: .terminalTranscript(
                .init(
                    compressedData: compressed, byteCount: read.data.count, startByteOffset: read.startByteOffset, totalBytes: totalBytes,
                    fileIdentity: fileIdentity, runIdentity: identityState?.runIdentity, isSuffixRebuild: read.isSuffixRebuild)))
    }

    /// The bytes a `terminalTranscript` request asks for, read from an already-open handle, where in
    /// `output.log` they start, and whether they are a continuation or a rebuild.
    ///
    /// `fromByteOffset` is a continuation read: the client already replayed everything before that
    /// offset, so the range is returned exactly as it sits in the log, with neither a cut nor a preamble
    /// (either would corrupt the replay it continues). An offset at the end returns nothing, which is how
    /// a client learns its replay is already current. A continuation is served only when it is provably
    /// still a continuation and still bounded; when it is neither, the answer is a fresh suffix flagged
    /// `isSuffixRebuild`, which is exactly what the client would otherwise have to ask for in a second
    /// round trip.
    ///
    /// Without `fromByteOffset` the request is a suffix read, capped at the smaller of the requested size
    /// and the scrollback budget.
    private static func terminalTranscriptRead(
        handle: FileHandle, totalBytes: UInt64, fileIdentity: UInt64, payload: SpacesDeviceTerminalTranscriptRequest, columns: Int, rows: Int
    ) throws -> (data: Data, startByteOffset: UInt64, isSuffixRebuild: Bool) {
        let cap = min(max(payload.maxBytes, 0), TerminalScrollbackBudget.defaultMaxBytes)
        if let fromByteOffset = payload.fromByteOffset {
            let continuation = try continuationTranscriptData(
                handle: handle, totalBytes: totalBytes, fileIdentity: fileIdentity, cap: cap, payload: payload, from: fromByteOffset)
            if let continuation { return (continuation, UInt64(max(fromByteOffset, 0)), false) }
            let suffix = try suffixTranscriptRead(handle: handle, totalBytes: totalBytes, cap: cap, columns: columns, rows: rows)
            return (suffix.data, suffix.startByteOffset, true)
        }
        let suffix = try suffixTranscriptRead(handle: handle, totalBytes: totalBytes, cap: cap, columns: columns, rows: rows)
        return (suffix.data, suffix.startByteOffset, false)
    }

    /// The exact `[fromByteOffset, end)` range, or nil when that range cannot be served as a
    /// continuation of what the client holds.
    ///
    /// Four things disqualify it, and all four are answered the same way (a fresh suffix the client
    /// rebuilds from), because in all four the client's own bytes are not the prefix of what would be
    /// returned:
    ///
    /// - The request names a different transcript file than the one being read. The daemon head-trims a
    ///   long-running session's transcript by rewriting it and renaming the rewrite over `output.log`
    ///   (`TerminalTranscriptTrim.commit`), so every offset in the file then names different content
    ///   while the file keeps its path. The identity is the file itself, so it separates the rewritten
    ///   file from the appended one outright, where comparing the bytes around the offset can be
    ///   defeated by a transcript that repeats itself (identical log or progress lines, cut at a line
    ///   boundary) and comparing sizes only works while the trimmed file is still shorter than where the
    ///   client's bytes ended. A relaunch, which truncates the same file in place rather than replacing
    ///   it, keeps the identity and is caught by `runIdentity` instead.
    /// - The request carries no identity, so nothing about the offset can be verified.
    /// - The offset lies past the end of the file, so there is no such range to serve.
    /// - The gap from the offset to the end is wider than the page the client asked for. A client that
    ///   left its replay idle through a burst of output would otherwise be sent tens of megabytes it
    ///   never asked for, on the same link the paging is sized for.
    private static func continuationTranscriptData(
        handle: FileHandle, totalBytes: UInt64, fileIdentity: UInt64, cap: Int, payload: SpacesDeviceTerminalTranscriptRequest,
        from fromByteOffset: Int
    ) throws -> Data? {
        guard payload.fileIdentity == fileIdentity else { return nil }
        let startOffset = UInt64(max(fromByteOffset, 0))
        guard startOffset <= totalBytes else { return nil }
        guard totalBytes - startOffset <= UInt64(cap) else { return nil }
        guard startOffset < totalBytes else { return Data() }
        try handle.seek(toOffset: startOffset)
        return try readExactly(handle: handle, count: Int(totalBytes - startOffset))
    }

    /// Reads exactly `count` bytes from `handle`'s current position, looping across `FileHandle.read
    /// (upToCount:)` calls instead of trusting one call to satisfy the whole request.
    ///
    /// `read(upToCount:)` may legally return fewer bytes than asked (a short read) even on a regular
    /// file. Every transcript range this server returns is paired with a `totalBytes` or
    /// `startByteOffset` the client uses to advance its replay position past what it was just sent; a
    /// caller that took a short read at face value would hand back fewer bytes than the response claims,
    /// and the client would skip the difference forever, since nothing re-requests bytes it believes it
    /// already has. This is the same fix `TerminalTranscriptTrim.commit` applies to its own delta read,
    /// mirrored here for every range this server reads off `output.log`.
    ///
    /// Internal rather than private so `TerminalTranscriptServerTests` can drive it directly through a
    /// pipe, which is the only way to force a real short read in a test.
    static func readExactly(handle: FileHandle, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var result = Data(capacity: count)
        var remaining = count
        while remaining > 0 {
            guard let chunk = try handle.read(upToCount: remaining), !chunk.isEmpty else { throw POSIXError(.EIO) }
            result.append(chunk)
            remaining -= chunk.count
        }
        return result
    }

    /// The newest `cap` bytes of the transcript, cut where the VT parser can pick up and prefixed with the
    /// terminal state the bytes below the cut established.
    ///
    /// A suffix starts at an arbitrary byte, which can split a UTF-8 character or an escape sequence, and
    /// it drops everything that set the terminal up: an alternate screen, a scrolling region, a charset
    /// designation, a persistent color. Replayed raw it renders a wrong screen rather than a shorter one.
    /// So the cut is placed at a parser-safe boundary and the dropped head is replayed through a throwaway
    /// vt session to produce a state preamble, exactly as a transcript head-trim does (see
    /// `TerminalTranscriptPrefix`, which owns both halves). A transcript short enough to return whole needs
    /// neither: it already starts where the session did.
    ///
    /// When the bounded scan finds no parser-safe boundary at all (a single sequence or plain-text run
    /// longer than a megabyte), the cut falls on the nominal start and the parser resynchronizes over the
    /// partial sequence, costing at most the oldest visible scrollback line. The preamble in front of it
    /// is correct either way, since it describes the state at the cut.
    ///
    /// The preamble cannot be skipped when the vt library fails to produce one: the read throws instead, so
    /// a client sees a failed fetch it can retry rather than a silently wrong screen.
    ///
    /// Internal rather than private so a test can drive it with a handle whose path was replaced
    /// underneath, which is the head-trim race the single-handle read exists to close.
    static func suffixTranscriptRead(handle: FileHandle, totalBytes: UInt64, cap: Int, columns: Int, rows: Int) throws -> (
        data: Data, startByteOffset: UInt64
    ) {
        // Bound the read to the size snapshot: `output.log` is append-only between trims, so this range
        // always exists, and a still-running session appending past `totalBytes` cannot grow the response
        // beyond the cap (this command is deliberately not interactivity-gated).
        guard totalBytes > UInt64(cap) else {
            try handle.seek(toOffset: 0)
            return (try readExactly(handle: handle, count: Int(totalBytes)), 0)
        }
        let nominalStart = totalBytes - UInt64(cap)
        let cutOffset =
            try TerminalTranscriptPrefix.parserSafeCutOffset(readHandle: handle, nominalStart: nominalStart, endOffset: totalBytes) ?? nominalStart
        // The preamble replays the head through the SAME handle the tail is read from. A trim can replace
        // `output.log` with a fresh inode at any moment, so a preamble built by reopening the path would
        // describe a different file than the tail it prefixes.
        //
        // Known limit, shared with the daemon's own head trim: the preamble serializes the modes and the
        // ACTIVE screen's grid at the cut. When the cut lands inside an alternate-screen run, the primary
        // grid the program covered is not carried, so a `1049 l` later in the tail restores a blank primary
        // screen in the replay. Bounded to one screenful at the seam of a capped page; the fix is a fork
        // change to serialize both screens, tracked as GitHub issue #766.
        let preamble = try TerminalTranscriptPrefix.statePreamble(readHandle: handle, cutOffset: cutOffset, columns: columns, rows: rows)
        try handle.seek(toOffset: cutOffset)
        let tail = try readExactly(handle: handle, count: Int(totalBytes - cutOffset))
        return (preamble + tail, cutOffset)
    }

    private func handleTerminalPasteImageRequest(_ payload: SpacesDeviceTerminalPasteImageRequest) throws -> SpacesDeviceAPIResponse {
        let startedAt = Date()
        let sessionID = payload.sessionID
        let clientID = Self.normalizedClientID(payload.clientID)
        guard let clientID else { return SpacesDeviceAPIResponse(ok: false, message: "Missing device client ID.", errorCode: .invalidArgument) }
        guard !payload.imageData.isEmpty else {
            return SpacesDeviceAPIResponse(ok: false, message: "Missing image payload.", errorCode: .invalidArgument)
        }
        guard payload.imageData.count <= Self.terminalPasteImageMaxBytes else {
            return SpacesDeviceAPIResponse(ok: false, message: "Image payload exceeds the 10 MiB limit.", errorCode: .payloadTooLarge)
        }
        let fileExtension = Self.normalizedPasteImageExtension(payload.fileExtension)
        guard let fileExtension else {
            return SpacesDeviceAPIResponse(ok: false, message: "Unsupported image file extension.", errorCode: .unsupportedFormat)
        }

        let paths = try TerminalSessionPaths.forSession(id: sessionID)
        if let runtimeState = try? TerminalSessionPersistence.readRuntimeState(paths: paths), !runtimeState.state.isInteractive {
            return SpacesDeviceAPIResponse(ok: false, message: "Terminal session '\(sessionID)' is not running.", errorCode: .sessionNotRunning)
        }
        guard FileManager.default.fileExists(atPath: paths.controlSocketPath) else {
            return SpacesDeviceAPIResponse(ok: false, message: "Terminal session '\(sessionID)' is not available.", errorCode: .sessionNotAvailable)
        }

        let remotePath = "/tmp/spaces-paste-\(UUID().uuidString).\(fileExtension)"
        try Self.writeUserOnlyPasteImage(payload.imageData, toPath: remotePath)
        // Ownership and the owner epoch are gated by the session host's in-memory `send` handler
        // (`ownerRequestRejection`), the same check every other terminal control command goes through, not
        // by a read here: a takeover updates that in-memory state immediately and only enqueues its durable
        // mirror, so for a moment after a takeover a DB read still names the previous owner and epoch and
        // would refuse the new owner's paste.
        let terminalRequest = TerminalControlRequest(
            command: .send(
                TerminalControlSendPayload(
                    text: remotePath, bytes: nil, clientID: clientID, ownerEpoch: payload.ownerEpoch, appendNewline: false, asPaste: true)))
        let response: TerminalControlResponse
        do { response = try TerminalControlClient.send(request: terminalRequest, socketPath: paths.controlSocketPath) } catch {
            try? FileManager.default.removeItem(atPath: remotePath)
            throw error
        }
        if !response.ok { try? FileManager.default.removeItem(atPath: remotePath) }
        TerminalPerformance.logMetric(
            "device_api_terminalPasteImage", target: "session=\(sessionID)", elapsedMS: TerminalPerformance.elapsedMS(since: startedAt),
            success: response.ok, detail: "bytes=\(payload.imageData.count) extension=\(fileExtension)")
        return SpacesDeviceAPIResponse(ok: response.ok, message: response.ok ? "Pasted image path." : response.message, errorCode: response.errorCode)
    }

    private static func normalizedClientID(_ value: String?) -> String? {
        guard let clientID = value?.trimmingCharacters(in: .whitespacesAndNewlines), !clientID.isEmpty else { return nil }
        return clientID
    }

    private static func normalizedPasteImageExtension(_ value: String) -> String? {
        let normalized = value.trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespacesAndNewlines)).lowercased()
        guard !normalized.isEmpty, terminalPasteImageExtensions.contains(normalized) else { return nil }
        return normalized
    }

    private static func writeUserOnlyPasteImage(_ data: Data, toPath path: String) throws {
        let fileDescriptor = open(path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fileDescriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                var offset = 0
                while offset < rawBuffer.count {
                    let written = write(fileDescriptor, baseAddress.advanced(by: offset), rawBuffer.count - offset)
                    guard written > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    offset += written
                }
            }
            close(fileDescriptor)
        } catch {
            close(fileDescriptor)
            try? FileManager.default.removeItem(atPath: path)
            throw error
        }
    }

    // Frozen-core daemon status: wire protocol numbers plus the restart-impact counts a daemon
    // restart would destroy. This standalone path runs its own store scan so it works even when the
    // rest of the protocol is incompatible (the only time a client issues it). The compatible steady
    // state never reaches here — the same status rides inline on the overview (see `loadOverview`).
    private func loadDaemonStatus() throws -> TerminalServiceDaemonStatus {
        let store = try SQLiteStore(path: DatabaseLocator.defaultPath())
        var impact = RestartImpactCounts()
        for project in try store.projects() {
            for workspace in try store.workspaces(projectID: project.id) {
                impact.accumulate(
                    runningProcesses: try store.runningProcesses(workspaceID: workspace.id),
                    agentWindows: try store.agentWindows(workspaceID: workspace.id))
            }
        }
        let liveTerminals = ((try? liveTerminalSessions()) ?? []).count
        return makeDaemonStatus(activeSessionCount: liveTerminals, impact: impact, restorableSessions: try store.restorableSessions().map(\.summary))
    }

    /// Returns a rejection message when a pairing client's wire-protocol version does not match this
    /// daemon's, or nil when it matches. Keeps the pairing gate symmetric with the client's
    /// pre-redeem check: whichever side is older is told to update.
    static func pairingVersionRejection(clientProtocolVersion: Int?) -> String? {
        let clientProtocolVersion = clientProtocolVersion ?? 0
        guard clientProtocolVersion != SpacesWireProtocol.version else { return nil }
        if clientProtocolVersion < SpacesWireProtocol.version {
            return "This device runs Spaces \(AppVersion.short); update Spaces on the pairing device to match, then pair again."
        }
        return "This device runs Spaces \(AppVersion.short), which is older than the pairing device; update Spaces on this device, then pair again."
    }

    // Instance method (not static) so it can read `self.host`: the daemon status this server reports
    // must advertise the same addresses a pairing link opened from this server would offer, derived
    // from the identical `pairingLinkHosts(boundHost:)` call.
    private func makeDaemonStatus(activeSessionCount: Int, impact: RestartImpactCounts, restorableSessions: [RestorableSessionSummary])
        -> TerminalServiceDaemonStatus
    {
        SpacesDeviceOverviewLoader.makeDaemonStatus(
            activeSessionCount: activeSessionCount, impact: impact, restorableSessions: restorableSessions,
            deviceAPIAddresses: advertisedAddressesProvider(host))
    }

    /// Builds the device overview. Request handlers pass their shared per-request `store` so a
    /// mutation reuses one store end-to-end; the off-request overview-stream `lineProvider` passes
    /// no store and opens its own on the `overviewStreamQueue`.
    private func loadOverview(store providedStore: SQLiteStore? = nil, clientApp: SpacesDeviceClientApp? = nil) throws -> SpacesDeviceOverviewPayload
    {
        if let overviewLoaderForTesting { return try overviewLoaderForTesting(clientApp) }
        let store = try providedStore ?? SQLiteStore(path: DatabaseLocator.defaultPath())
        return try SpacesDeviceOverviewLoader(
            store: store, orchestrator: deviceOrchestrator(store: store), liveInMemorySessions: liveInMemoryTerminalSessionsProvider?() ?? [],
            workspaceIDsWithTeardownInFlight: workspaceTeardownRegistry.snapshot(), deviceAPIAddresses: advertisedAddressesProvider(host)
        ).load()
    }

    /// The live-session listing every Device API endpoint below reads instead of calling
    /// `TerminalSessionCatalog.listLiveSessions()` directly, so all of them see the same in-memory merge.
    /// The merge itself lives on `TerminalSessionCatalog` (spacesterminalcore) rather than here so
    /// `SpacesdMain`, which imports `spacesdeviceapi` only conditionally, can share it too.
    private func liveTerminalSessions() throws -> [TerminalSessionCatalogEntry] {
        TerminalSessionCatalog.mergingLiveInMemorySessions(
            try TerminalSessionCatalog.listLiveSessions(), inMemory: liveInMemoryTerminalSessionsProvider?() ?? [])
    }

    /// One row per product record that holds a terminal session — a `running_processes`, `agent_sessions`,
    /// or terminal `runtime_targets` row — carrying that session's full catalog entry.
    ///
    /// `catalogEntry` is the persisted lookup (`terminalCatalogEntry`) used whenever `sessions`, the live
    /// interactive catalog, does not carry the session. That is what keeps a session describable after it
    /// exits: its entry is what `sessions` publishes, and a pane cannot be opened for a session whose
    /// launch configuration nothing reports. All three record kinds resolve through it, so all three keep
    /// their ended sessions openable for exactly as long as the retention rule
    /// (`SpacesDeviceOverviewPayload.retainedTerminalSessionIDs`) holds them — the behavior `docs/spec.md`
    /// describes for an exited target, whichever kind of row backs it.
    ///
    /// `endedWindowSessions` is the batched counterpart for the terminal-window walk below
    /// (`endedTerminalWindowSessions`): every candidate it needs is known before the walk starts, so they
    /// are read together instead of one row at a time.
    ///
    /// Static and taking both lookups as parameters so the whole rule is exercisable without a running
    /// daemon or on-disk sessions.
    static func workspaceTerminalRows(
        workspaces: [SpacesDeviceOverviewBuilder.WorkspaceDescriptor], sessions: [TerminalSessionCatalogEntry],
        sessionIDsWithFinalRender: Set<String>, catalogEntry: (String) -> TerminalSessionCatalogEntry?,
        endedWindowSessions: [String: TerminalSessionCatalogEntry]
    ) -> [SpacesDeviceOverviewBuilder.WorkspaceTerminalRow] {
        var rows: [SpacesDeviceOverviewBuilder.WorkspaceTerminalRow] = []
        var representedSessionIDs = Set<String>()
        let sessionsByID = Dictionary(sessions.map { ($0.sessionID, $0) }, uniquingKeysWith: { existing, _ in existing })
        for descriptor in workspaces {
            let processesBySlot = Dictionary(grouping: descriptor.runningProcesses, by: { processSlotKey($0) })
            for process in processesBySlot.values.compactMap(preferredProcessRecord).sorted(by: {
                $0.templateName.localizedStandardCompare($1.templateName) == .orderedAscending
            }) {
                guard process.terminalApp == TerminalHost.spaces.appName, let sessionID = normalizedTerminalSessionID(process.terminalTrackingID)
                else { continue }
                guard representedSessionIDs.insert(sessionID).inserted else { continue }
                guard let entry = sessionsByID[sessionID] ?? catalogEntry(sessionID) else { continue }
                rows.append(
                    SpacesDeviceOverviewBuilder.WorkspaceTerminalRow(
                        entry: entry, workspace: descriptor, title: process.templateName, rowKind: .process, rowSourceID: process.id,
                        hasFinalRender: sessionIDsWithFinalRender.contains(sessionID)))
            }

            let agentsBySlot = Dictionary(grouping: descriptor.agentWindows, by: { agentSlotKey($0) })
            for agent in agentsBySlot.values.compactMap(preferredAgentRecord).sorted(by: {
                ($0.effectiveLabel ?? "").localizedStandardCompare($1.effectiveLabel ?? "") == .orderedAscending
            }) {
                guard agent.provider == .spaces, let sessionID = normalizedTerminalSessionID(agent.terminalTrackingID) else { continue }
                guard representedSessionIDs.insert(sessionID).inserted else { continue }
                guard let entry = sessionsByID[sessionID] ?? catalogEntry(sessionID) else { continue }
                rows.append(
                    SpacesDeviceOverviewBuilder.WorkspaceTerminalRow(
                        entry: entry, workspace: descriptor, title: agent.effectiveLabel ?? entry.name, rowKind: .agent, rowSourceID: agent.id,
                        hasFinalRender: sessionIDsWithFinalRender.contains(sessionID)))
            }

            // A terminal window's own row. Only sessions the live catalog does not already carry: a live
            // one is published as an ad hoc summary, which is where a shell's `liveTitle` reaches clients
            // (a window row's summary carries none), so claiming it here would drop what the program
            // prints. What is left is the ended-but-held session, the case the process and agent loops
            // above already cover through the same lookup.
            for window in descriptor.windows where window.roleValue == .terminal {
                guard let sessionID = normalizedTerminalSessionID(window.terminalTrackingID), sessionsByID[sessionID] == nil else { continue }
                guard representedSessionIDs.insert(sessionID).inserted else { continue }
                guard let entry = endedWindowSessions[sessionID] else { continue }
                rows.append(
                    SpacesDeviceOverviewBuilder.WorkspaceTerminalRow(
                        entry: entry, workspace: descriptor, title: entry.name, rowKind: .liveSession, rowSourceID: window.id,
                        hasFinalRender: sessionIDsWithFinalRender.contains(sessionID)))
            }
        }
        return rows
    }

    private static func preferredProcessRecord(_ records: [RunningProcessRecord]) -> RunningProcessRecord? {
        records.max { lhs, rhs in
            let lhsRank = processRecordRank(lhs)
            let rhsRank = processRecordRank(rhs)
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            return (lhs.startedAt ?? lhs.exitedAt ?? "") < (rhs.startedAt ?? rhs.exitedAt ?? "")
        }
    }

    private static func processRecordRank(_ record: RunningProcessRecord) -> Int {
        switch record.status {
        case .running: return 3
        case .idle: return 2
        case .exited: return 1
        }
    }

    private static func preferredAgentRecord(_ records: [AgentWindowRecord]) -> AgentWindowRecord? {
        records.max { lhs, rhs in
            let lhsRank = agentRecordRank(lhs)
            let rhsRank = agentRecordRank(rhs)
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            return lhs.updatedAt < rhs.updatedAt
        }
    }

    private static func agentRecordRank(_ record: AgentWindowRecord) -> Int {
        if record.provider == .spaces, let sessionID = normalizedTerminalSessionID(record.terminalTrackingID),
            let paths = try? TerminalSessionPaths.forSession(id: sessionID),
            (try? TerminalSessionPersistence.readRuntimeState(paths: paths))?.state.isInteractive == true
        {
            return 4
        }
        switch record.status {
        case .spinning: return 3
        case .waiting: return 2
        case .idle: return 1
        // Exited agents (process gone, terminal alive) sort to the bottom alongside done.
        case .done, .exited: return 0
        }
    }

    private static func processSlotKey(_ record: RunningProcessRecord) -> String {
        if let templateID = record.templateID?.trimmingCharacters(in: .whitespacesAndNewlines), !templateID.isEmpty {
            return "process-id:\(templateID)"
        }
        return "process:\(normalizedSlotName(record.templateName))"
    }

    private static func agentSlotKey(_ record: AgentWindowRecord) -> String {
        // The slot name has to be the name the row displays: a rename frees the raw label for a new agent
        // to register under, and keying on it would collapse two live agents into one slot.
        "agent:\(normalizedSlotName(record.effectiveLabel ?? record.id))"
    }

    private static func normalizedSlotName(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    static func normalizedTerminalSessionID(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    /// The window opener is a no-op for every Device API request: the caller may be an iPhone, another
    /// Mac, or the local app itself, and a request arriving over the wire is never authority to open a
    /// pane on this machine's desktop. Clients that want a pane ask for one themselves once the
    /// mutation's refreshed overview comes back. A restart's relaunch of a configured process never asks
    /// this opener (or the closer) for anything at all: its row keeps naming the process across the swap,
    /// so every client retargets the pane itself from the overview diff (`TerminalSessionReplacementDiff`).
    private func deviceOrchestrator(store: SQLiteStore) -> WorkspaceOrchestrator {
        WorkspaceOrchestrator(
            store: store, builtInTerminalWindowOpener: { _, _, _ in }, builtInTerminalSessionTerminator: builtInTerminalSessionTerminator,
            builtInTerminalSessionLauncher: builtInTerminalSessionLauncher)
    }

    private func finishReservedWorkspaceTerminalLaunchInBackground(_ reservation: WorkspaceOrchestrator.WorkspaceTerminalLaunchReservation) {
        let launcher = builtInTerminalSessionLauncher
        let terminator = builtInTerminalSessionTerminator
        let traceEnabled = traceEnabled
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let store = try SQLiteStore(path: DatabaseLocator.defaultPath())
                let orchestrator = WorkspaceOrchestrator(
                    store: store, builtInTerminalWindowOpener: { _, _, _ in }, builtInTerminalSessionTerminator: terminator,
                    builtInTerminalSessionLauncher: launcher)
                try orchestrator.finishReservedWorkspaceTerminalLaunch(reservation)
            } catch {
                guard traceEnabled else { return }
                let message = String(describing: error).replacingOccurrences(of: "\n", with: "\\n")
                FileHandle.standardOutput.write(
                    Data(
                        "spaces-device-api-trace workspace_terminal_background_launch_error session=\(reservation.sessionID) error=\(message)\n".utf8)
                )
            }
        }
    }

    private func handleWorkspaceCreateOptionsRequest(_ request: SpacesDeviceWorkspaceCreateOptionsRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let store = try context.store()
        let orchestrator = try context.orchestrator()
        // Hidden projects are not offered for workspace creation: a workspace created under one would
        // be invisible on every browsing surface the moment it exists. The Workspaces dialog is where
        // a hidden project comes back; creation under it becomes available again once it is unhidden.
        //
        // The home project is not offered either. It owns exactly one workspace, the home directory
        // itself, and can never hold a second, so picking it would be a choice that does nothing.
        let projects = try store.projects().filter { !$0.isHidden && $0.kind != .home }.map {
            SpacesDeviceProjectSummary(
                id: $0.id, name: $0.name, dir: $0.dir, isGitRepo: $0.isGitRepo, defaultBranch: $0.defaultBranch, kind: $0.kind, isHidden: $0.isHidden)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        // Resolve the requested selection against the offered list, so a stale client request naming a
        // hidden (or deleted) project falls back to a visible default instead of pre-selecting a
        // project the picker does not show.
        let requestedProjectID = normalizedString(request.projectID)
        let selectedProjectID = requestedProjectID.flatMap { id in projects.contains(where: { $0.id == id }) ? id : nil } ?? projects.first?.id
        let branchOptions: [String]
        if let selectedProjectID, let project = try store.project(id: selectedProjectID), project.isGitRepo {
            branchOptions = try orchestrator.gitBranchOptions(projectID: selectedProjectID)
        } else {
            branchOptions = []
        }
        return SpacesDeviceAPIResponse(
            ok: true, message: "Loaded workspace create options.",
            result: .workspaceCreateOptions(
                SpacesDeviceWorkspaceCreateOptions(projects: projects, selectedProjectID: selectedProjectID, branchOptions: branchOptions)))
    }

    private func handlePreviewProjectRequest(_ request: SpacesDeviceProjectPreviewRequest, context: RequestContext) throws -> SpacesDeviceAPIResponse
    {
        guard let dir = normalizedString(request.dir) else {
            return SpacesDeviceAPIResponse(ok: false, message: "Provide a project directory.", errorCode: .invalidArgument)
        }
        let project = try context.orchestrator().previewProject(dir: dir)
        let preview = SpacesDeviceProjectPreview(
            name: project.name, dir: project.dir, isGitRepo: project.isGitRepo, defaultBranch: project.defaultBranch,
            config: SpacesDeviceOverviewBuilder.projectConfig(from: project))
        return SpacesDeviceAPIResponse(ok: true, message: "Loaded project preview.", result: .projectPreview(preview))
    }

    private func handleListDirectoriesRequest(_ request: SpacesDeviceDirectoryListRequest) throws -> SpacesDeviceAPIResponse {
        let paths = Self.directorySuggestions(forPartialPath: request.path)
        return SpacesDeviceAPIResponse(
            ok: true, message: "Loaded directory suggestions.", result: .directorySuggestions(SpacesDeviceDirectorySuggestions(paths: paths)))
    }

    static func directorySuggestions(forPartialPath partial: String, limit: Int = 20) -> [String] {
        let trimmed = partial.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return [] }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let usesTilde = trimmed == "~" || trimmed.hasPrefix("~/")
        let home = NSHomeDirectory()
        let parentDir: String
        let prefix: String
        if trimmed.hasSuffix("/") {
            parentDir = expanded
            prefix = ""
        } else {
            parentDir = (expanded as NSString).deletingLastPathComponent
            prefix = (expanded as NSString).lastPathComponent
        }
        let listDir = parentDir.isEmpty ? "/" : parentDir
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(atPath: listDir) else { return [] }
        let matches = entries.filter { name in
            guard !name.hasPrefix(".") || prefix.hasPrefix(".") else { return false }
            guard prefix.isEmpty || name.localizedCaseInsensitiveCompare(prefix) == .orderedSame || name.lowercased().hasPrefix(prefix.lowercased())
            else { return false }
            var isDirectory: ObjCBool = false
            let full = (listDir as NSString).appendingPathComponent(name)
            return fileManager.fileExists(atPath: full, isDirectory: &isDirectory) && isDirectory.boolValue
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return matches.prefix(limit).map { name in
            let full = (listDir as NSString).appendingPathComponent(name)
            if usesTilde, full == home { return "~" }
            if usesTilde, full.hasPrefix(home + "/") { return "~" + full.dropFirst(home.count) }
            return full
        }
    }

    private func handleCreateProjectRequest(_ request: SpacesDeviceProjectCreateRequest, context: RequestContext) throws -> SpacesDeviceAPIResponse {
        let projectDir = normalizedString(request.projectDir)
        let gitURL = normalizedString(request.gitURL)
        guard (projectDir == nil) != (gitURL == nil) else {
            return SpacesDeviceAPIResponse(ok: false, message: "Provide exactly one project directory or Git URL.", errorCode: .invalidArgument)
        }

        let store = try context.store()
        let orchestrator = try context.orchestrator()
        // A create carrying the configuration the user reviewed in the add-project form applies that
        // configuration in place of the repository's `spaces.yaml`, so it never reports an import.
        let created: CreatedProject
        if let projectDir {
            if let config = request.config {
                let project = try orchestrator.addReviewedProject(dir: projectDir) { project in applyProjectConfig(config, to: &project) }
                created = CreatedProject(project: project, spacesYAMLImported: false)
            } else {
                created = try orchestrator.createProject(dir: projectDir)
            }
        } else if let gitURL {
            if let config = request.config {
                created = try createReviewedGitProject(
                    gitURL: gitURL, config: config, replaceExistingManagedDirectories: request.replaceExistingManagedDirectories,
                    orchestrator: orchestrator)
            } else {
                created = try orchestrator.createProject(gitURL: gitURL, replaceExistingManagedDirectories: request.replaceExistingManagedDirectories)
            }
        } else {
            return SpacesDeviceAPIResponse(ok: false, message: "Provide exactly one project directory or Git URL.", errorCode: .invalidArgument)
        }
        let project = created.project
        let defaultWorkspaceID = try store.workspaces(projectID: project.id).first(where: \.isDefault)?.id
        return try refreshedMutationResponse(
            context: context, message: "Created project '\(project.name)'.", projectID: project.id, workspaceID: defaultWorkspaceID,
            spacesYAMLImported: created.spacesYAMLImported)
    }

    /// Clones the repository now (deferred from the add-project preview, which only fetched spaces.yaml)
    /// and applies the reviewed config unconditionally, where `createProject(gitURL:)` would keep the
    /// repository's own spaces.yaml and drop the edits the user made in the form.
    private func createReviewedGitProject(
        gitURL: String, config: SpacesDeviceProjectConfig, replaceExistingManagedDirectories: Bool, orchestrator: WorkspaceOrchestrator
    ) throws -> CreatedProject {
        let prepared = try orchestrator.prepareGitProject(gitURL: gitURL, replaceExistingManagedDirectories: replaceExistingManagedDirectories)
        do {
            let project = try orchestrator.addPreparedGitProject(prepared) { project in applyProjectConfig(config, to: &project) }
            return CreatedProject(project: project, spacesYAMLImported: false)
        } catch {
            try? orchestrator.discardPreparedGitProject(prepared)
            throw error
        }
    }

    /// Loads a git repository's `spaces.yaml` for the add-project preview by fetching only that single
    /// file (no clone), returning the detected config to populate the add form plus any managed
    /// directories a later Create would replace. The full clone is deferred to `createProject`.
    private func handleGitPreviewRequest(_ request: SpacesDeviceGitProjectPreviewRequest, context: RequestContext) throws -> SpacesDeviceAPIResponse {
        guard let gitURL = normalizedString(request.gitURL) else {
            return SpacesDeviceAPIResponse(ok: false, message: "Git repository URL is required.", errorCode: .invalidArgument)
        }
        let preview = try context.orchestrator().previewGitProject(gitURL: gitURL)
        let candidates = preview.replacementCandidates.map { SpacesDeviceManagedDirectoryReplacementCandidate(kind: $0.kind.rawValue, path: $0.path) }
        return SpacesDeviceAPIResponse(
            ok: true, message: "Loaded git project preview.",
            result: .gitProjectPreview(
                SpacesDeviceGitProjectPreview(
                    config: SpacesDeviceOverviewBuilder.projectConfig(from: preview.project), replacementCandidates: candidates,
                    spacesYAMLFound: preview.spacesYAMLFound)))
    }

    private func handleDeleteProjectRequest(_ request: SpacesDeviceProjectReference, context: RequestContext) throws -> SpacesDeviceAPIResponse {
        let store = try context.store()
        let orchestrator = try context.orchestrator()
        guard let project = try store.project(id: request.projectID) else {
            return SpacesDeviceAPIResponse(ok: false, message: "Project not found.", errorCode: .notFound)
        }
        // Every workspace of the project is torn down by this, so every one of them is reported as
        // deleting — a client watching any of them sees the same fact an archive publishes.
        //
        // Accepted risk: this snapshot is read before `removeProject` claims the project gate, so a
        // workspace created in the gap is deleted by the gated re-read inside `removeProject` without
        // ever being registered here. Registering the gated set instead would mean registering after
        // teardown work has begun, giving every overview built in that window an unreported teardown —
        // a worse trade than a race that needs a same-moment create-vs-delete of one project across
        // clients and costs only a row that stays ordinary until the next overview drops it.
        let workspaceIDs = try store.workspaces(projectID: project.id).map(\.id)
        try withTeardownRegistered(workspaceIDs: workspaceIDs) { try orchestrator.removeProject(id: project.id) }
        return try refreshedMutationResponse(context: context, message: "Deleted project '\(project.name)'.")
    }

    private func handleImportProjectRequest(_ request: SpacesDeviceProjectImportRequest, context: RequestContext) throws -> SpacesDeviceAPIResponse {
        _ = try context.orchestrator().importSpacesYAML(projectID: request.projectID, updateAllWorkspaces: request.updateAllWorkspaces)
        return try refreshedMutationResponse(context: context, message: "Imported spaces.yaml.", projectID: request.projectID)
    }

    private func handleExportProjectRequest(_ request: SpacesDeviceProjectReference, context: RequestContext) throws -> SpacesDeviceAPIResponse {
        let url = try context.orchestrator().exportSpacesYAML(projectID: request.projectID)
        return try refreshedMutationResponse(context: context, message: "Exported spaces.yaml to \(url.path).", projectID: request.projectID)
    }

    private func handleCreateWorkspaceRequest(_ request: SpacesDeviceWorkspaceCreateRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let projectID = request.projectID
        let store = try context.store()
        let orchestrator = try context.orchestrator()
        let project = try store.project(id: projectID)
        // Create the workspace record and worktree synchronously, but leave the setup script
        // deferred (status `.pending`). A long-running setup script (e.g. a full build) would
        // otherwise block this request well past the client's request timeout, leaving the New
        // Workspace form stuck on "Creating...". Running setup in the background lets the response
        // return immediately so the UI can navigate to the workspace and stream its setup log.
        let workspace = try orchestrator.createWorkspace(
            projectID: projectID, branch: normalizedString(request.branch), baseBranch: normalizedString(request.baseBranch),
            directoryName: normalizedString(request.directoryName), runSetupScript: false, allowRemoteBranchLookup: true,
            allowExistingBranchReuse: request.allowExistingBranchReuse)
        if let notes = normalizedOptionalString(request.notes) { try orchestrator.updateWorkspaceNotes(workspaceID: workspace.id, notes: notes) }
        runWorkspaceSetupInBackground(workspaceID: workspace.id)
        let message = "Created workspace '\(workspace.displayName)'\(project.map { " in \($0.name)" } ?? "")."
        return try refreshedMutationResponse(context: context, message: message, workspaceID: workspace.id)
    }

    /// Runs a newly created workspace's deferred setup script on a background queue.
    ///
    /// Mirrors `finishReservedWorkspaceTerminalLaunchInBackground`: a fresh store and orchestrator
    /// are created inside the closure so only the `Sendable` workspace ID is captured. The setup
    /// state machine (`.pending` -> `.running` -> `.succeeded`/`.failed`) and the setup log are
    /// owned by `runWorkspaceSetup`, so progress and failures remain observable through the normal
    /// workspace setup detail UI without this request blocking on completion.
    private func runWorkspaceSetupInBackground(workspaceID: String) {
        let launcher = builtInTerminalSessionLauncher
        let terminator = builtInTerminalSessionTerminator
        let traceEnabled = traceEnabled
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let store = try SQLiteStore(path: DatabaseLocator.defaultPath())
                let orchestrator = WorkspaceOrchestrator(
                    store: store, builtInTerminalWindowOpener: { _, _, _ in }, builtInTerminalSessionTerminator: terminator,
                    builtInTerminalSessionLauncher: launcher)
                try orchestrator.runWorkspaceSetup(workspaceID: workspaceID)
            } catch {
                guard traceEnabled else { return }
                let message = String(describing: error).replacingOccurrences(of: "\n", with: "\\n")
                FileHandle.standardOutput.write(
                    Data("spaces-device-api-trace workspace_background_setup_error workspace=\(workspaceID) error=\(message)\n".utf8))
            }
        }
    }

    private func handleLaunchWorkspaceRequest(_ request: SpacesDeviceWorkspaceLifecycleRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let outcome = try context.orchestrator().launchWorkspace(workspaceID: request.workspaceID)
        return try refreshedMutationResponse(
            context: context, message: "Launched workspace.", workspaceID: request.workspaceID, notice: outcome.notice)
    }

    private func handleStopWorkspaceRequest(_ request: SpacesDeviceWorkspaceLifecycleRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        _ = try context.orchestrator().stopWorkspace(workspaceID: request.workspaceID)
        return try refreshedMutationResponse(context: context, message: "Stopped workspace.", workspaceID: request.workspaceID)
    }

    private func handleRestartWorkspaceRequest(_ request: SpacesDeviceWorkspaceLifecycleRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let outcome = try context.orchestrator().upWorkspace(workspaceID: request.workspaceID, restartIfRunning: true, background: true)
        return try refreshedMutationResponse(
            context: context, message: "Restarted workspace.", workspaceID: request.workspaceID, notice: outcome.notice)
    }

    private func handleArchiveWorkspaceRequest(_ request: SpacesDeviceWorkspaceArchiveRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        // The outcome carries what happened to each branch the request asked to delete, which the user is
        // owed whether it succeeded, found nothing, skipped a protected branch, or failed.
        //
        // Registered as torn down for the whole archive: a client whose delete response was lost probes the
        // overview to find out what happened, and while this runs it must read "still being deleted" rather
        // than mistaking a slow stop script for a failed delete.
        let outcome = try withTeardownRegistered(workspaceIDs: [request.workspaceID]) {
            try context.orchestrator().archiveWorkspace(
                workspaceID: request.workspaceID, deleteLocalBranch: request.deleteLocalBranch, deleteRemoteBranch: request.deleteRemoteBranch)
        }
        return try refreshedMutationResponse(
            context: context, message: "Deleted workspace.", workspaceID: request.workspaceID, notice: outcome.notice)
    }

    private func handleRunWorkspaceSetupRequest(_ request: SpacesDeviceWorkspaceReference, context: RequestContext) throws -> SpacesDeviceAPIResponse
    {
        try context.orchestrator().runWorkspaceSetup(workspaceID: request.workspaceID)
        return try refreshedMutationResponse(context: context, message: "Ran workspace setup.", workspaceID: request.workspaceID)
    }

    /// Read/write cap for one file in `workspaceFileRead`/`workspaceFileWrite`, matching the existing
    /// `terminalPasteImageMaxBytes` precedent for a single-response (non-chunked) payload cap.
    static let workspaceFileMaxBytes = 10 * 1024 * 1024

    /// Reads `path`'s content for `workspaceFileRead`/`workspaceFileWrite`'s CAS, in place of
    /// `FileManager.contents(atPath:)`. Callers must reject a non-regular existing path (via
    /// `attributes[.type]` from the same `attributesOfItem` stat used for the size pre-check) before calling
    /// this: `attributesOfItem` never blocks, even against a FIFO or socket, but opening one of those for
    /// read does — a FIFO blocks until a writer appears, with no timeout, wedging this workspace's serial
    /// queue forever. That type guard is what keeps the blocking open from happening at all; this function
    /// only ever runs against a path already confirmed regular. The read is still bounded to `cap + 1` bytes
    /// rather than trusting the stat's size: the stat and this read are not atomic, so a file replaced or
    /// grown in between would otherwise let an unbounded read-to-EOF materialize an arbitrarily large
    /// payload despite the size guard having passed. Returns `nil` only when the path could not be opened, or
    /// the read itself threw (e.g. permissions) — never for an existing empty file: `FileHandle.read(upToCount:)`
    /// returning `nil` at EOF is a *successful* read of zero bytes, which this maps to empty `Data`, matching
    /// what `FileManager.contents(atPath:)` returns for an empty file. Callers keep their existing
    /// not-found/unreadable distinctions unchanged.
    private static func boundedReadWorkspaceFile(atPath path: String, cap: Int) -> Data? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        do { return try handle.read(upToCount: cap + 1) ?? Data() } catch { return nil }
    }

    /// Resolves `workspaceID` to its checkout directory, or throws the same `NSError(domain:
    /// "SpacesDeviceAPIServer", code: 404)` the rest of this file uses for a not-found target (mapped to
    /// `.notFound` by `errorCode(for:)`).
    private func resolveWorkspaceDirectory(workspaceID: String, context: RequestContext) throws -> String {
        try Self.resolveEditableWorkspace(workspaceID: workspaceID, store: context.store()).dir
    }

    /// The workspace every file, diff, ref, and review-comment surface works in, refusing a workspace whose
    /// project has no file surface at all.
    ///
    /// The home project's directory is the account's home. Listing it would walk everything the user owns
    /// with no ignore rules to bound it, and watching it would arm a file watcher over the same tree, so
    /// the daemon refuses rather than serving a listing nothing can usefully render. The refusal lives here
    /// because this is the one point every such handler resolves its workspace through, which is also why
    /// it is a `static` taking a store: the request handlers resolve through their `RequestContext`, while
    /// the signature subscriptions open a store of their own.
    static func resolveEditableWorkspace(workspaceID: String, store: SQLiteStore) throws -> WorkspaceRecord {
        guard let workspace = try store.workspace(id: workspaceID) else { throw workspaceNotFoundError(workspaceID: workspaceID) }
        guard try store.project(id: workspace.projectID)?.kind != .home else {
            throw NSError(
                domain: "SpacesDeviceAPIServer", code: 400, userInfo: [NSLocalizedDescriptionKey: "The home project has no file list or editor."])
        }
        return workspace
    }

    /// Reads a bounded regular checkout file. The revision-read endpoint shares this exact path so
    /// its returned CAS baseline has the same containment, type, and cap guarantees as a normal file read.
    private func workspaceFileReadResponse(
        relativePath: String, workspaceDir: String, comparisonBaseRevision: String? = nil, oldPath: String? = nil, requiresDirectPath: Bool = false
    ) -> SpacesDeviceAPIResponse {
        let resolvedPath: String
        do {
            resolvedPath =
                try
                (requiresDirectPath
                ? SpacesDeviceWorkspacePathResolver.resolveDirectPath(relativePath: relativePath, workspaceDir: workspaceDir)
                : SpacesDeviceWorkspacePathResolver.resolveContainedPath(relativePath: relativePath, workspaceDir: workspaceDir))
        } catch SpacesDeviceWorkspacePathResolver.PathError.containsSymbolicLink {
            return SpacesDeviceAPIResponse(ok: false, message: "Inline diff editing cannot follow symbolic links.", errorCode: .invalidArgument)
        } catch { return SpacesDeviceAPIResponse(ok: false, message: "Path escapes the workspace directory.", errorCode: .invalidArgument) }

        guard let attributes = try? FileManager.default.attributesOfItem(atPath: resolvedPath), let size = attributes[.size] as? Int else {
            return SpacesDeviceAPIResponse(ok: false, message: "File '\(relativePath)' was not found.", errorCode: .notFound)
        }
        // `attributesOfItem` (the stat above) never blocks, even against a FIFO or socket, but opening one of
        // those for read does — a FIFO in particular blocks until a writer appears, with no timeout, wedging
        // this workspace's serial queue forever. Refusing a non-regular path here means the blocking open in
        // `boundedReadWorkspaceFile` below never happens; this guard is the fix, not a timeout around the
        // read. Stat-then-read is also an inherent TOCTOU pair (the file could change between the two), which
        // is why the read below is bounded to `cap + 1` bytes rather than trusting this stat's size — see
        // `boundedReadWorkspaceFile`'s doc comment.
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            return SpacesDeviceAPIResponse(ok: false, message: "Path is not a regular file.", errorCode: .invalidArgument)
        }
        guard size <= Self.workspaceFileMaxBytes else {
            return SpacesDeviceAPIResponse(ok: false, message: "File exceeds the 10 MiB read limit.", errorCode: .payloadTooLarge)
        }
        guard let data = Self.boundedReadWorkspaceFile(atPath: resolvedPath, cap: Self.workspaceFileMaxBytes) else {
            // `attributesOfItem` above already succeeded (a plain `stat`, which only needs directory
            // search/execute permission), so the file is confirmed to exist; a nil bounded read here means it
            // could not be opened/read (e.g. permissions), never that it is missing. Reporting `.notFound`
            // would be a silent conflation an automated retry could misinterpret as "safe to create".
            return SpacesDeviceAPIResponse(ok: false, message: "File '\(relativePath)' exists but could not be read.", errorCode: .internalError)
        }
        guard data.count <= Self.workspaceFileMaxBytes else {
            // The stat-based check above is the cheap fast path; this is the guard that cannot be raced — the
            // file grew between the stat and this read.
            return SpacesDeviceAPIResponse(ok: false, message: "File exceeds the 10 MiB read limit.", errorCode: .payloadTooLarge)
        }
        let comparisonOldData: Data?
        if let comparisonBaseRevision {
            guard Self.isFullGitRevision(comparisonBaseRevision), oldPath.map(Self.isSafeGitRelativePath) ?? true else {
                return SpacesDeviceAPIResponse(
                    ok: false, message: "Comparison revision and path must be immutable and workspace-relative.", errorCode: .invalidArgument)
            }
            do {
                try SpacesDeviceWorkspaceDiffEngine.assertIsGitRepository(workspaceDir: workspaceDir, gitClient: workspaceGitClient)
                // An inline edit started from a diff row inside a submodule carries that submodule's own
                // commit as its comparison base, so the comparison side is read from the repository that
                // holds it. The worktree bytes read above need no adjustment: the file sits at the same
                // place on disk whichever repository tracks it.
                let owner = try owningRepository(relativePath: relativePath, workspaceDir: workspaceDir)
                let comparisonPath: String
                if let oldPath {
                    guard let mapped = owner.repoRelativeCompanion(oldPath) else {
                        return SpacesDeviceAPIResponse(
                            ok: false, message: "Comparison path must be in the same repository as the file.", errorCode: .invalidArgument)
                    }
                    comparisonPath = mapped
                } else {
                    comparisonPath = owner.relativePath
                }
                switch try gitTreePath(at: comparisonBaseRevision, relativePath: comparisonPath, workspaceDir: owner.repoDir) {
                case .missing: comparisonOldData = nil
                // A submodule replaced by a regular file at the same path (the reverse type change, source
                // mode 160000, destination a blob) is listed as an ordinary text patch by
                // `SpacesDeviceWorkspaceDiffEngine.parseRawZ` (the destination side decides), but at the
                // comparison revision the path is still a gitlink, so an inline edit started from that diff
                // row lands here and is refused with this message. The file stays editable in Editor mode,
                // which reads the worktree directly without a comparison revision. This is an accepted
                // limitation of a rare shape, deliberately not special-cased with a synthetic comparison side.
                case .nonRegular:
                    return SpacesDeviceAPIResponse(ok: false, message: "Comparison file is not a regular file.", errorCode: .invalidArgument)
                case .regularBlob:
                    comparisonOldData = try workspaceGitClient.runGitAndCaptureData(
                        ["-C", owner.repoDir, "cat-file", "--filters", "\(comparisonBaseRevision):./\(comparisonPath)"], timeout: 10,
                        maxOutputBytes: Self.workspaceFileMaxBytes)
                }
            } catch SpacesRuntimeError.outputExceededCap {
                return SpacesDeviceAPIResponse(ok: false, message: "File exceeds the 10 MiB read limit.", errorCode: .payloadTooLarge)
            } catch { return SpacesDeviceAPIResponse(ok: false, message: "Could not read the comparison file.", errorCode: .internalError) }
        } else {
            comparisonOldData = nil
        }
        return SpacesDeviceAPIResponse(
            ok: true, message: "Read workspace file.",
            result: .workspaceFileRead(
                .init(
                    base64Data: data.base64EncodedString(), sha256: SpacesDeviceWorkspaceGitHashing.sha256Hex(data), size: data.count,
                    isBinaryGuess: SpacesDeviceWorkspaceBinaryGuess.isLikelyBinary(data),
                    comparisonOldBase64Data: comparisonBaseRevision == nil ? nil : comparisonOldData?.base64EncodedString())))
    }

    private func handleWorkspaceFileReadRequest(_ request: SpacesDeviceWorkspaceFileReadRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let workspaceDir = try resolveWorkspaceDirectory(workspaceID: request.workspaceID, context: context)
        return workspaceFileReadResponse(
            relativePath: request.relativePath, workspaceDir: workspaceDir, comparisonBaseRevision: request.comparisonBaseRevision,
            oldPath: request.oldPath, requiresDirectPath: request.requiresDirectPath)
    }

    /// Reads one blob from an immutable commit, never from the working tree. The path is validated as a
    /// lexical workspace-relative Git path rather than resolved on disk: a last-commit file may have been
    /// renamed or deleted since that commit, so filesystem/symlink resolution would reject a valid object.
    private func handleWorkspaceRevisionFileReadRequest(_ request: SpacesDeviceWorkspaceRevisionFileReadRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        guard Self.isFullGitRevision(request.revision), Self.isSafeGitRelativePath(request.relativePath),
            request.oldPath.map(Self.isSafeGitRelativePath) ?? true
        else {
            return SpacesDeviceAPIResponse(
                ok: false, message: "Revision must be a full object id and path must be workspace-relative.", errorCode: .invalidArgument)
        }
        let workspaceDir = try resolveWorkspaceDirectory(workspaceID: request.workspaceID, context: context)
        try SpacesDeviceWorkspaceDiffEngine.assertIsGitRepository(workspaceDir: workspaceDir, gitClient: workspaceGitClient)
        // A file inside a checked-out submodule belongs to that submodule's repository, and so does the
        // revision the diff row named, so every object read below runs there. The worktree side keeps
        // working from the workspace root and the full path: its symlink and containment guards must see
        // the submodule prefix too, and the file is at the same place on disk either way.
        let owner = try owningRepository(relativePath: request.relativePath, workspaceDir: workspaceDir)
        let repoDir = owner.repoDir
        let oldRepoPath: String?
        if let oldPath = request.oldPath {
            guard let mapped = owner.repoRelativeCompanion(oldPath) else {
                return SpacesDeviceAPIResponse(
                    ok: false, message: "Comparison path must be in the same repository as the file.", errorCode: .invalidArgument)
            }
            oldRepoPath = mapped
        } else {
            oldRepoPath = nil
        }

        // A full-hex revision cannot be parsed as an option. The path is one object-expression argument
        // following the revision and `:./`, never a separate pathspec or command-line option.
        let resolved = try workspaceGitClient.runGitAndCapture(
            ["-C", repoDir, "rev-parse", "--verify", "--quiet", "\(request.revision)^{commit}"], timeout: 2, allowedExitCodes: [0, 1])
        guard !resolved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return SpacesDeviceAPIResponse(ok: false, message: "Revision was not found in this workspace.", errorCode: .invalidArgument)
        }
        let oldSideCommit: String?
        switch try lastCommitOldSide(owner: owner, revision: request.revision, workspaceDir: workspaceDir) {
        // A row whose revision the workspace's last commit no longer records is not part of the comparison
        // being served, which the client learns the same way it learns about a revision that is not there.
        case .revisionNotInLastCommit:
            return SpacesDeviceAPIResponse(ok: false, message: "Revision was not found in this workspace.", errorCode: .invalidArgument)
        case .none: oldSideCommit = nil
        case .commit(let commit): oldSideCommit = commit
        }
        let targetHash: String
        let targetIsExecutable: Bool
        switch try gitTreePath(at: request.revision, relativePath: owner.relativePath, workspaceDir: repoDir) {
        case .missing: return SpacesDeviceAPIResponse(ok: false, message: "File was not found at this revision.", errorCode: .notFound)
        case .nonRegular:
            return SpacesDeviceAPIResponse(ok: false, message: "File at this revision is not a regular file.", errorCode: .invalidArgument)
        case .regularBlob(let objectID, let mode):
            targetHash = objectID
            targetIsExecutable = mode == "100755"
        }
        // Last Commit can edit only the tracked path itself. The ordinary workspace reader follows
        // contained links by design, but accepting one here would let a reviewed regular file save
        // through a different leaf or directory. Resolving the workspace root itself remains valid.
        guard !lastCommitWorktreePathTraversesSymbolicLink(relativePath: request.relativePath, workspaceDir: workspaceDir) else {
            return SpacesDeviceAPIResponse(
                ok: false, message: "Last Commit editing requires a direct workspace file path.", errorCode: .invalidArgument)
        }
        // Read the editable worktree bytes before the equivalence check below. If checkout churns
        // between this read and `git diff`, the check reports false and the browser rejects this
        // baseline; if it churns after the check, the returned SHA remains the CAS write token.
        // The revision target is intentionally only existence/type checked above: it is never
        // transferred or size-capped, unlike this live baseline and the comparison side below.
        let worktreeRead = workspaceFileReadResponse(relativePath: request.relativePath, workspaceDir: workspaceDir)
        guard worktreeRead.ok, let worktreeFile = worktreeRead.workspaceFileRead else { return worktreeRead }
        // Hash the bytes just read through Git's clean-filter path, rather than `git diff`'s
        // index-aware working-tree scan: assume-unchanged/skip-worktree must not hide a real live
        // divergence. The temporary input is exactly the response's CAS baseline, so the equality
        // check cannot verify different bytes from those the editor would later save. Git tracks the
        // executable bit too, so exact equivalence needs both the filtered blob and direct leaf mode.
        let worktreeIsExecutable = lastCommitDirectWorktreeExecutable(relativePath: request.relativePath, workspaceDir: workspaceDir)
        let filteredWorktreeHash: String?
        if worktreeIsExecutable == targetIsExecutable {
            let baselineData = Data(base64Encoded: worktreeFile.base64Data)!
            filteredWorktreeHash = try gitFilteredHash(data: baselineData, relativePath: owner.relativePath, workspaceDir: repoDir)
        } else {
            filteredWorktreeHash = nil
        }
        let comparisonOldData: Data?
        if let parent = oldSideCommit {
            let oldPath = oldRepoPath ?? owner.relativePath
            do {
                switch try gitTreePath(at: parent, relativePath: oldPath, workspaceDir: repoDir) {
                case .missing: comparisonOldData = nil
                case .nonRegular:
                    return SpacesDeviceAPIResponse(ok: false, message: "Comparison file is not a regular file.", errorCode: .invalidArgument)
                case .regularBlob:
                    comparisonOldData = try workspaceGitClient.runGitAndCaptureData(
                        ["-C", repoDir, "cat-file", "--filters", "\(parent):./\(oldPath)"], timeout: 10, maxOutputBytes: Self.workspaceFileMaxBytes)
                }
            } catch SpacesRuntimeError.outputExceededCap {
                return SpacesDeviceAPIResponse(ok: false, message: "File exceeds the 10 MiB read limit.", errorCode: .payloadTooLarge)
            }
        } else {
            comparisonOldData = nil
        }
        return SpacesDeviceAPIResponse(
            ok: true, message: "Read workspace revision file.",
            result: .workspaceRevisionFileRead(
                .init(
                    worktreeFile: worktreeFile, isWorktreeEquivalentToRevision: filteredWorktreeHash == targetHash,
                    comparisonOldBase64Data: comparisonOldData?.base64EncodedString())))
    }

    /// Runs Git's configured clean filters over already-bounded checkout bytes. `hash-object --path`
    /// chooses attributes as if the data belonged at `relativePath`, while the private temporary file
    /// prevents a second read of a concurrently changing worktree path from weakening the CAS guard.
    private func gitFilteredHash(data: Data, relativePath: String, workspaceDir: String) throws -> String {
        let input = FileManager.default.temporaryDirectory.appendingPathComponent("spaces-git-filter-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: input.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw NSError(domain: "SpacesDeviceAPIServer", code: 500, userInfo: [NSLocalizedDescriptionKey: "Could not prepare Git filter input."])
        }
        defer { try? FileManager.default.removeItem(at: input) }
        return try workspaceGitClient.runGitAndCapture(["-C", workspaceDir, "hash-object", "--path=\(relativePath)", input.path], timeout: 10)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The repository that owns a workspace-relative path, and that path rewritten relative to it. A path
    /// outside every submodule is owned by the workspace's own repository, where `submoduleComponents` is
    /// empty and `relativePath` is the requested path itself.
    private struct OwningRepository {
        /// The directory git object commands for this path must run in.
        let repoDir: String
        /// Path components of `repoDir` relative to the workspace, empty at the top level.
        let submoduleComponents: [String]
        /// One entry per submodule descended into, each the gitlink path relative to the repository above
        /// it. Empty at the top level. This keeps the boundaries the flattened components lose: for
        /// `vendor/lib/src/file.c` where `vendor/lib` is one submodule, this holds a single `vendor/lib`.
        let gitlinkChain: [String]
        /// The requested path, relative to `repoDir`.
        let relativePath: String

        /// A second workspace-relative path (a rename's old path) rewritten relative to `repoDir`, or nil
        /// when it names something outside this repository. Git detects renames within one repository, so a
        /// pair that straddles a submodule boundary is a malformed request rather than a state to serve.
        func repoRelativeCompanion(_ path: String) -> String? {
            let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard components.count > submoduleComponents.count, Array(components.prefix(submoduleComponents.count)) == submoduleComponents else {
                return nil
            }
            return components.dropFirst(submoduleComponents.count).joined(separator: "/")
        }
    }

    /// Resolves which repository owns a workspace-relative file path: the deepest checked-out submodule
    /// whose gitlink is a prefix of the path, or the workspace's own repository when there is none.
    ///
    /// Clients only ever send workspace-relative paths, for every read and write, so this is where a
    /// submodule's own object ids (the revisions a nested diff row carries) get read from the repository
    /// that actually holds them. The chain is walked one component prefix at a time because a nested
    /// submodule's path is not a gitlink in the workspace's own index: for `A/B`, the workspace records
    /// `A`, and only `A`'s index records `B`. Each descent therefore has to be proven against the index of
    /// the level above it.
    ///
    /// Two conditions gate a descent, and a prefix that fails either is treated as an ordinary directory of
    /// the repository above it: the prefix is a checkout this daemon may run git in at all (the shared
    /// `isContainedGitlinkCheckout` rule, which every other submodule descent asks first, so a directory
    /// replaced by a symlink to an outside repository never becomes the owner of a path), and the index of
    /// the level above records the prefix as a gitlink (mode `160000`). The containment check is also what
    /// keeps this walk cheap: it is a stat, it runs first, and an ordinary directory fails it, so a path
    /// with no submodule above it spawns no git process at all. The index lookup then rejects a nested
    /// repository git does not track as a submodule. The final path component is never tested, since the
    /// file being read is not itself a repository.
    private func owningRepository(relativePath: String, workspaceDir: String) throws -> OwningRepository {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var repoDir = workspaceDir
        var descendedCount = 0
        var gitlinkChain: [String] = []
        var pending: [String] = []
        for (index, component) in components.dropLast().enumerated() {
            pending.append(component)
            let candidate = pending.joined(separator: "/")
            // Accepted: ownership is read from the LIVE index, so staging `git rm --cached <sub>` while a
            // Last Commit manifest still lists that submodule's nested files makes their revision reads
            // resolve to the superproject, which does not hold those object ids, and they fail as invalid
            // arguments until the removal is committed or restored. Staging a submodule removal in the
            // middle of reviewing a commit is rare, and the manifest is replaced on the next HEAD change
            // anyway. The alternative, reading ownership from the reviewed HEAD tree, would make the
            // Uncommitted and Last Commit scopes disagree about which repository a path even belongs to,
            // which is a worse thing to be wrong about than one scope's reads during a staged removal.
            guard SpacesDeviceWorkspacePathResolver.isContainedGitlinkCheckout(repoDir: repoDir, repoRelativePath: candidate),
                try isTrackedGitlink(repoDir: repoDir, relativePath: candidate)
            else { continue }
            repoDir = (repoDir as NSString).appendingPathComponent(candidate)
            descendedCount = index + 1
            gitlinkChain.append(candidate)
            pending = []
        }
        return OwningRepository(
            repoDir: repoDir, submoduleComponents: Array(components.prefix(descendedCount)), gitlinkChain: gitlinkChain,
            relativePath: components.dropFirst(descendedCount).joined(separator: "/"))
    }

    /// The old side of the Last Commit comparison for a file, expressed as the commit whose tree holds the
    /// file's previous content.
    private enum LastCommitOldSide {
        case commit(String)
        /// The file's repository has no previous state in this comparison: the workspace's own commit is a
        /// root commit, or the submodule holding the file was added by it. The comparison side is empty,
        /// exactly as it is for a newly added file.
        case none
        /// `revision` is not the commit the workspace's last commit moved this file's repository to, so the
        /// row being asked about is not part of the comparison the daemon streams for this scope.
        case revisionNotInLastCommit
    }

    /// Derives the Last Commit comparison's old side for `revision` at `owner`'s path.
    ///
    /// The request deliberately carries no base revision. The scope defines it: Last Commit compares the
    /// workspace's `HEAD^` against its `HEAD`, so the daemon can always compute the base itself, and
    /// accepting one from the client would let a caller request a comparison the daemon never streamed.
    ///
    /// For a file the workspace's own repository tracks, that base is simply the reviewed commit's parent.
    /// For a file inside a submodule it is not: `revision` is then the commit the parent's `HEAD` records
    /// for that submodule, and the previous state is whatever `HEAD^` recorded there, which a pointer bump
    /// is free to skip past, rewind to, or take from another branch. So the pointer pair is walked one
    /// gitlink level at a time, starting from the workspace's own `HEAD`/`HEAD^` pair, with each level's
    /// pointers read out of the level above. A submodule absent from the old side was added by this commit
    /// and has no old side at all.
    ///
    /// The walk also proves the request belongs to the comparison being served: the pointer `HEAD` records
    /// at the deepest level must be exactly `revision`. When it is not, the client is holding a row from a
    /// diff the workspace has since moved past, which is the same situation as naming a revision that is
    /// not there.
    private func lastCommitOldSide(owner: OwningRepository, revision: String, workspaceDir: String) throws -> LastCommitOldSide {
        guard !owner.gitlinkChain.isEmpty else {
            let parent = try workspaceGitClient.runGitAndCapture(
                ["-C", workspaceDir, "rev-parse", "--verify", "--quiet", "\(revision)^"], timeout: 2, allowedExitCodes: [0, 1]
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            return parent.isEmpty ? .none : .commit(parent)
        }
        var repoDir = workspaceDir
        var newTreeish = "HEAD"
        // Accepted: the walk starts from the live `HEAD`/`HEAD^` pair, not from the superproject commit the
        // open manifest was built at. If an unrelated commit lands in the superproject after that manifest
        // streamed and before the client refreshes, a nested revision read issued inside that window still
        // passes the check below (the new `HEAD` records the same pointer the untouched submodule had), but
        // derives the old side from the new `HEAD^`, which is the commit the manifest called `HEAD`, so the
        // pointer pair can come out as S2 to S2 instead of S1 to S2. The window closes on its own: the Last
        // Commit signature moves with `HEAD`, so the refresh that replaces the whole manifest is already on
        // its way within the 2s poll. The cost while it is open is one open of the inline editor showing an
        // empty or wrong comparison side; the streamed patch is unaffected (it was produced against the
        // manifest's own refs) and the worktree write is still guarded by its compare-and-swap baseline.
        // Pinning this read to the manifest's superproject commit would mean adding a client-carried
        // revision to a request that otherwise needs only a path and a target, and letting a client name
        // the comparison, to close a sub-2s race.
        let workspaceParent = try workspaceGitClient.runGitAndCapture(
            ["-C", workspaceDir, "rev-parse", "--verify", "--quiet", "HEAD^"], timeout: 2, allowedExitCodes: [0, 1]
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        var oldTreeish: String? = workspaceParent.isEmpty ? nil : workspaceParent
        for gitlink in owner.gitlinkChain {
            guard
                let newPointer = try SpacesDeviceWorkspaceDiffEngine.recordedGitlinkCommit(
                    repoDir: repoDir, treeish: newTreeish, repoRelativePath: gitlink, gitClient: workspaceGitClient, timeout: 10)
            else { return .revisionNotInLastCommit }
            // Accepted: the old side is looked up by the submodule's CURRENT path, so a commit that both
            // renamed a submodule and moved its pointer finds no gitlink at that path in `HEAD^` and the
            // level reads as newly added. An inline edit opened under such a submodule in Last Commit then
            // gets an added-file comparison side (no old text) even though the file existed under the old
            // name. The streamed patch itself is unaffected, because the plan builder resolves the rename
            // when it enumerates the diff, and the worktree write is still guarded by its own
            // compare-and-swap baseline, so nothing is lost or overwritten: only the inline editor's old
            // side is empty for that one review. Mapping each level back to its pre-rename path would mean
            // a `diff-tree -M` per level on every nested revision read, paid by every ordinary edit, for a
            // shape that is rare and that the row's own pointer text already describes.
            let oldPointer = try oldTreeish.flatMap {
                try SpacesDeviceWorkspaceDiffEngine.recordedGitlinkCommit(
                    repoDir: repoDir, treeish: $0, repoRelativePath: gitlink, gitClient: workspaceGitClient, timeout: 10)
            }
            repoDir = (repoDir as NSString).appendingPathComponent(gitlink)
            newTreeish = newPointer
            oldTreeish = oldPointer
        }
        guard newTreeish == revision else { return .revisionNotInLastCommit }
        guard let oldTreeish else { return .none }
        return .commit(oldTreeish)
    }

    /// Whether `relativePath` is recorded as a gitlink (git object mode `160000`) in `repoDir`'s index.
    private func isTrackedGitlink(repoDir: String, relativePath: String) throws -> Bool {
        let output = try workspaceGitClient.runGitAndCapture(
            ["-C", repoDir, "ls-files", "--stage", "-z", "--", ":(literal)\(relativePath)"], timeout: 10)
        for record in output.split(separator: "\0", omittingEmptySubsequences: true) {
            guard let tab = record.firstIndex(of: "\t") else { continue }
            let fields = record[..<tab].split(separator: " ", omittingEmptySubsequences: true)
            if fields.first == "160000" { return true }
        }
        return false
    }

    private enum GitTreePath {
        case missing
        case regularBlob(objectID: String, mode: String)
        case nonRegular
    }

    /// `ls-tree -z` is the structured authority for a revision path. It keeps normal absence
    /// separate from execution failures and locale-dependent diagnostics before a filtered blob
    /// read, while `:(literal)` preserves filenames such as `app/[slug].tsx` in a subtree workspace.
    private func gitTreePath(at revision: String, relativePath: String, workspaceDir: String) throws -> GitTreePath {
        let output = try workspaceGitClient.runGitAndCapture(
            ["-C", workspaceDir, "ls-tree", "-z", revision, "--", ":(literal)\(relativePath)"], timeout: 10)
        let entries = output.split(separator: "\0", omittingEmptySubsequences: true)
        guard entries.count <= 1 else {
            throw NSError(
                domain: "SpacesDeviceAPIServer", code: 500,
                userInfo: [NSLocalizedDescriptionKey: "Git tree lookup returned multiple entries for one literal path."])
        }
        guard let entry = entries.first else { return .missing }
        guard let tab = entry.firstIndex(of: "\t") else {
            throw NSError(
                domain: "SpacesDeviceAPIServer", code: 500, userInfo: [NSLocalizedDescriptionKey: "Git tree lookup returned malformed output."])
        }
        let fields = entry[..<tab].split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count == 3 else {
            throw NSError(
                domain: "SpacesDeviceAPIServer", code: 500, userInfo: [NSLocalizedDescriptionKey: "Git tree lookup returned malformed metadata."])
        }
        guard fields[1] == "blob" else { return .nonRegular }
        switch fields[0] {
        case "100644", "100755": return .regularBlob(objectID: String(fields[2]), mode: String(fields[0]))
        default: return .nonRegular
        }
    }

    /// Walks from the resolved workspace root, deliberately excluding a symlink that names the
    /// workspace itself but rejecting every user-controlled component below it. This Last Commit-only
    /// guard keeps its returned CAS path identical to the regular path Git's tree entry describes.
    private func lastCommitWorktreePathTraversesSymbolicLink(relativePath: String, workspaceDir: String) -> Bool {
        let root = URL(fileURLWithPath: workspaceDir, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        var candidate = root
        for component in relativePath.split(separator: "/", omittingEmptySubsequences: true) {
            candidate.appendPathComponent(String(component), isDirectory: false)
            var status = stat()
            // Let the shared worktree reader give missing/permission paths their established typed
            // result. A successful lstat here is enough to reject only an observed redirect.
            guard lstat(candidate.path, &status) == 0 else { return false }
            if (status.st_mode & S_IFMT) == S_IFLNK { return true }
        }
        return false
    }

    /// Returns the executable bit only for a direct regular leaf. A churned/missing/non-regular
    /// path cannot prove exact Last Commit equivalence and therefore returns nil.
    private func lastCommitDirectWorktreeExecutable(relativePath: String, workspaceDir: String) -> Bool? {
        let root = URL(fileURLWithPath: workspaceDir, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        let path = relativePath.split(separator: "/", omittingEmptySubsequences: true).reduce(root) {
            $0.appendingPathComponent(String($1), isDirectory: false)
        }
        var status = stat()
        guard lstat(path.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else { return nil }
        return (status.st_mode & S_IXUSR) != 0
    }

    private static func isFullGitRevision(_ revision: String) -> Bool {
        guard revision.utf8.count == 40 || revision.utf8.count == 64 else { return false }
        return revision.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 70) || ($0 >= 97 && $0 <= 102) }
    }

    private static func isSafeGitRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.utf8.contains(0) else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { component in
            !component.isEmpty && component != "." && component != ".."
        }
    }

    /// Lists every path in a workspace's checkout for the Editor pane's file tree/quick-open; see
    /// `SpacesDeviceWorkspaceFileListEngine.listFiles`. Read-only, so unlike the CAS file read/write handlers
    /// above there is no path-escape or size guard to apply, and unlike `handleWorkspaceDiffManifestRequest` there is
    /// no `assertIsGitRepository` gate here either: this endpoint deliberately serves both git and non-git
    /// workspaces, because a non-git workspace opens in the Editor like any other, where the Files tree
    /// and quick-open are its only way to open a file (docs/spec.md, "Editor > Editor window") — the tree
    /// and ⌘P quick-open ARE the file picker for it. `listFiles` itself picks the git-vs-filesystem
    /// listing strategy per call.
    private func handleWorkspaceFileListRequest(_ request: SpacesDeviceWorkspaceFileListRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let workspaceDir = try resolveWorkspaceDirectory(workspaceID: request.workspaceID, context: context)
        let result = try SpacesDeviceWorkspaceFileListEngine.listFiles(workspaceDir: workspaceDir, gitClient: workspaceGitClient)
        return SpacesDeviceAPIResponse(ok: true, message: "Listed workspace files.", result: .workspaceFileList(result))
    }

    /// Lists the branches and recent commits the Compare dialog's ref search offers; see
    /// `SpacesDeviceWorkspaceRefListEngine.listRefs`. Read-only, and like `handleWorkspaceFileListRequest`
    /// (its closest sibling) has no `assertIsGitRepository` gate of its own: a non-git workspace simply has
    /// nothing to list, which the engine itself already reports as empty, untruncated lists rather than an
    /// error.
    private func handleWorkspaceRefListRequest(_ request: SpacesDeviceWorkspaceRefListRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let deadlineStart = Date()
        // Resolved through the same gate as every other file and diff request, so the home project is
        // refused here too rather than answering with the empty ref list a non-git workspace legitimately
        // has.
        let workspace = try Self.resolveEditableWorkspace(workspaceID: request.workspaceID, store: try context.store())
        let result = try SpacesDeviceWorkspaceRefListEngine.listRefs(
            workspaceDir: workspace.dir, baseBranch: workspace.baseBranch, gitClient: workspaceGitClient, deadlineStart: deadlineStart)
        return SpacesDeviceAPIResponse(ok: true, message: "Listed workspace refs.", result: .workspaceRefList(result))
    }

    /// Compare-and-swap write. `expectedSHA256` is compared against the current disk content's hash
    /// (`nil` on both sides only when the file does not exist yet); a mismatch is reported as a typed
    /// `SpacesDeviceWorkspaceFileWriteResult` conflict (`ok: true`, `didWrite: false`), not a transport
    /// error, per the spec: the client runs its own three-way merge and retries rather than treating this
    /// as a failure. round-13 Fix 4: a mismatch whose current bytes already equal the requested `newData` is
    /// not a conflict — it is a retry of a write that already landed — and is reported as an idempotent
    /// success (`didWrite: true`) instead; see the guard below.
    ///
    /// `purpose == .createFile` is the one write that never takes part in any of that: it is an exclusive
    /// create, refused outright when anything already sits at the resolved path. See the guard below for
    /// why the compare-and-swap rules alone cannot express it.
    private func handleWorkspaceFileWriteRequest(_ request: SpacesDeviceWorkspaceFileWriteRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let workspaceDir = try resolveWorkspaceDirectory(workspaceID: request.workspaceID, context: context)
        let resolvedPath: String
        do {
            resolvedPath =
                try
                (request.purpose == .editor
                ? SpacesDeviceWorkspacePathResolver.resolveContainedPath(relativePath: request.relativePath, workspaceDir: workspaceDir)
                : SpacesDeviceWorkspacePathResolver.resolveDirectPath(relativePath: request.relativePath, workspaceDir: workspaceDir))
        } catch SpacesDeviceWorkspacePathResolver.PathError.containsSymbolicLink {
            // Direct resolution covers both inline diff saves and the Files tree's New file, so this
            // states the rule rather than naming one of the two callers.
            return SpacesDeviceAPIResponse(ok: false, message: "Path passes through a symbolic link.", errorCode: .invalidArgument)
        } catch { return SpacesDeviceAPIResponse(ok: false, message: "Path escapes the workspace directory.", errorCode: .invalidArgument) }
        guard let newData = Data(base64Encoded: request.base64Data) else {
            return SpacesDeviceAPIResponse(ok: false, message: "File content is not valid base64.", errorCode: .invalidArgument)
        }
        guard newData.count <= Self.workspaceFileMaxBytes else {
            return SpacesDeviceAPIResponse(ok: false, message: "File exceeds the 10 MiB write limit.", errorCode: .payloadTooLarge)
        }
        // A strict create, and the filesystem is what decides it. The compare-and-swap rules below cannot
        // express "must not exist": an empty file already at this path hashes differently from `nil` but
        // holds bytes identical to the empty content New file sends, so the idempotent-retry branch would
        // report `didWrite: true` for a file this request did not create, and the atomic rename would
        // replace whatever a check had just found absent. `O_CREAT | O_EXCL` collapses both into one step
        // that cannot be raced, and it refuses a directory or a dangling symlink at the path just as it
        // refuses a regular file, the same rule `handleWorkspaceFileCreateDirectoryRequest` applies.
        if request.purpose == .createFile {
            do { try Self.exclusivelyCreateWorkspaceFile(newData, at: resolvedPath) } catch let error as POSIXError where error.code == .EEXIST {
                return SpacesDeviceAPIResponse(ok: false, message: "'\(request.relativePath)' already exists.", errorCode: .conflict)
            } catch {
                return SpacesDeviceAPIResponse(
                    ok: false,
                    message: "Failed to write workspace file: \((error as? LocalizedError)?.errorDescription ?? String(describing: error))",
                    errorCode: .internalError)
            }
            return SpacesDeviceAPIResponse(
                ok: true, message: "Wrote workspace file.",
                result: .workspaceFileWrite(.init(didWrite: true, sha256: SpacesDeviceWorkspaceGitHashing.sha256Hex(newData))))
        }
        // Mirror the read handler's size guard before touching the current on-disk content: an oversized
        // file makes the whole save flow unusable regardless of what the client sent (the read path refuses
        // it too), so this is a hard error, not a CAS conflict result. Checking size first also avoids
        // hashing a huge file just to compare it against `expectedSHA256`.
        let existingAttributes = try? FileManager.default.attributesOfItem(atPath: resolvedPath)
        if let existingAttributes, let size = existingAttributes[.size] as? Int, size > Self.workspaceFileMaxBytes {
            return SpacesDeviceAPIResponse(
                ok: false, message: "File on disk exceeds the 10 MiB limit and cannot be read for a compare-and-swap write.",
                errorCode: .payloadTooLarge)
        }
        // See `handleWorkspaceFileReadRequest`'s guard for the FIFO-wedge/TOCTOU rationale — the same
        // `attributesOfItem`-never-blocks-but-open-does hazard applies to this handler's CAS read of the
        // current content below. A nonexistent path (`existingAttributes == nil`) keeps its current create
        // semantics; only an EXISTING non-regular path (a directory, socket, FIFO) is refused here, since a
        // CAS write over one is never meaningful.
        if let existingAttributes, existingAttributes[.type] as? FileAttributeType != .typeRegular {
            return SpacesDeviceAPIResponse(ok: false, message: "Path is not a regular file.", errorCode: .invalidArgument)
        }

        let currentData = Self.boundedReadWorkspaceFile(atPath: resolvedPath, cap: Self.workspaceFileMaxBytes)
        if currentData == nil, existingAttributes != nil {
            // A bounded read returning nil despite the path existing (per the stat above) means it could not
            // be opened/read (e.g. permissions). Left unguarded, an unreadable existing file would present as
            // `expectedSHA256 == nil` (create), let a create-write pass the CAS guard below, and silently
            // overwrite content nobody could compare against — no compare-and-swap decision is actually
            // possible here, so this must be a hard error rather than either CAS branch.
            return SpacesDeviceAPIResponse(
                ok: false, message: "File '\(request.relativePath)' exists but could not be read for a compare-and-swap write.",
                errorCode: .internalError)
        }
        if let currentData, currentData.count > Self.workspaceFileMaxBytes {
            // The stat-based check above is the cheap fast path; this is the guard that cannot be raced — the
            // file grew between the stat and this read.
            return SpacesDeviceAPIResponse(
                ok: false, message: "File on disk exceeds the 10 MiB limit and cannot be read for a compare-and-swap write.",
                errorCode: .payloadTooLarge)
        }
        let currentSHA256 = currentData.map { SpacesDeviceWorkspaceGitHashing.sha256Hex($0) }
        // This compare-and-swap is advisory, not a lock: nothing stops an external writer (an editor, a
        // coding agent, `git checkout`) from touching `resolvedPath` in the window between the hash above and
        // `atomicallyWriteWorkspaceFile`'s rename below, since none of those participate in any lock this
        // handler could take. The coarse case this guards — the file changed since the client last read it,
        // e.g. a save from a stale tab — is caught here every time; only the sub-millisecond hash-to-rename
        // window against a concurrent external writer is not, and closing that would require every external
        // writer to honor a lock this process cannot impose. Accepted: a write lost to that window is
        // recoverable via git, and the window this narrow is unlikely to matter in practice.
        guard currentSHA256 == request.expectedSHA256 else {
            // round-13 Fix 4: a stale `expectedSHA256` is only a genuine conflict when the bytes actually
            // differ. A retry of an already-landed write — its original response lost to a transport drop or
            // the client hibernating mid-round-trip — replays the same `newData` against a now-stale
            // `expectedSHA256`, since the client never learned the first write succeeded. Reporting that as
            // `.conflict` would be a false positive: nothing raced, the content on disk already matches what
            // the caller is asking to write. Treat identical bytes as an idempotent success instead, and only
            // fall through to the conflict report below for content that genuinely differs.
            if let currentData, currentData == newData {
                return SpacesDeviceAPIResponse(
                    ok: true, message: "Workspace file already matches the requested content.",
                    result: .workspaceFileWrite(.init(didWrite: true, sha256: currentSHA256)))
            }
            return SpacesDeviceAPIResponse(
                ok: true, message: "Workspace file changed since it was last read.",
                result: .workspaceFileWrite(
                    .init(didWrite: false, currentBase64Data: currentData?.base64EncodedString(), currentSHA256: currentSHA256)))
        }

        do { try Self.atomicallyWriteWorkspaceFile(newData, to: resolvedPath) } catch {
            return SpacesDeviceAPIResponse(
                ok: false, message: "Failed to write workspace file: \((error as? LocalizedError)?.errorDescription ?? String(describing: error))",
                errorCode: .internalError)
        }
        return SpacesDeviceAPIResponse(
            ok: true, message: "Wrote workspace file.",
            result: .workspaceFileWrite(.init(didWrite: true, sha256: SpacesDeviceWorkspaceGitHashing.sha256Hex(newData))))
    }

    /// Either a resolved absolute path inside the workspace, or the refusal to answer the request with.
    private enum WorkspaceFileMutationPath {
        case resolved(String)
        case refused(SpacesDeviceAPIResponse)
    }

    /// Resolves `relativePath` for the three Files-tree mutation handlers below (create directory, rename,
    /// delete). All three use `resolveDirectPath`, never `resolveContainedPath`: a mutation must act on
    /// exactly the path the Files tree shows, so a symlink component (or a symlink leaf) is refused rather
    /// than followed. That is what keeps a delete or a rename from acting on a link's target somewhere
    /// else instead of the entry the user selected. `resolveDirectPath` already rejects an empty path, an
    /// absolute path, and any `.`/`..` component, and resolves the workspace root itself, so containment is
    /// the same guard the read and write handlers use.
    private func resolveWorkspaceFileMutationPath(relativePath: String, workspaceDir: String) -> WorkspaceFileMutationPath {
        do {
            return .resolved(try SpacesDeviceWorkspacePathResolver.resolveDirectPath(relativePath: relativePath, workspaceDir: workspaceDir))
        } catch SpacesDeviceWorkspacePathResolver.PathError.containsSymbolicLink {
            return .refused(SpacesDeviceAPIResponse(ok: false, message: "Path passes through a symbolic link.", errorCode: .invalidArgument))
        } catch { return .refused(SpacesDeviceAPIResponse(ok: false, message: "Path escapes the workspace directory.", errorCode: .invalidArgument)) }
    }

    /// Creates an empty directory in the Files tree. Refuses any path that already exists, and `mkdir(2)`
    /// is that refusal: it creates the directory only if the name is free and reports `EEXIST` otherwise,
    /// in one step nothing can slip between. It refuses a file, and a dangling symlink, at the path the
    /// same way it refuses a directory, which is what keeps New folder from adopting something already
    /// there. Missing parents are created first, so naming a folder inside one the user just typed works;
    /// only the leaf is the exclusive create.
    private func handleWorkspaceFileCreateDirectoryRequest(_ request: SpacesDeviceWorkspaceFileCreateDirectoryRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let workspaceDir = try resolveWorkspaceDirectory(workspaceID: request.workspaceID, context: context)
        let resolvedPath: String
        switch resolveWorkspaceFileMutationPath(relativePath: request.relativePath, workspaceDir: workspaceDir) {
        case .resolved(let path): resolvedPath = path
        case .refused(let response): return response
        }
        do {
            try FileManager.default.createDirectory(atPath: (resolvedPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        } catch {
            return SpacesDeviceAPIResponse(
                ok: false, message: "Failed to create directory: \((error as? LocalizedError)?.errorDescription ?? String(describing: error))",
                errorCode: .internalError)
        }
        guard mkdir(resolvedPath, 0o755) == 0 else {
            // Captured before anything else can touch `errno`, since both arms below read it.
            let failure = errno
            if failure == EEXIST {
                return SpacesDeviceAPIResponse(ok: false, message: "'\(request.relativePath)' already exists.", errorCode: .conflict)
            }
            return SpacesDeviceAPIResponse(
                ok: false, message: "Failed to create directory: \(String(cString: strerror(failure)))", errorCode: .internalError)
        }
        return SpacesDeviceAPIResponse(ok: true, message: "Created directory.")
    }

    /// Refuses a Files-tree mutation whose SOURCE `relativePath` is a submodule checkout, or a directory
    /// containing one. A raw filesystem move or delete of a checkout breaks the superproject's gitlink and
    /// the submodule's own relative `.git` file: neither the destination side of a rename nor an ordinary
    /// file or folder needs this check, only the entry actually being moved or deleted. `submodulePaths`
    /// is the same per-repository submodule discovery `workspaceFileList` uses to populate
    /// `SpacesDeviceWorkspaceFileListResult.submodules`, so this reports exactly the checkouts the Files
    /// tree itself labels as submodules.
    ///
    /// The client does no pre-check for this: the refusal surfaces in the in-page Files-tree menu the same
    /// way every other daemon refusal does, rather than the client trying to special-case submodule rows
    /// up front.
    private func workspaceSubmoduleRefusal(relativePath: String, workspaceDir: String) throws -> SpacesDeviceAPIResponse? {
        let submodulePaths = try SpacesDeviceWorkspaceFileListEngine.submodulePaths(workspaceDir: workspaceDir, gitClient: workspaceGitClient)
        guard submodulePaths.contains(where: { $0 == relativePath || $0.hasPrefix(relativePath + "/") }) else { return nil }
        return SpacesDeviceAPIResponse(
            ok: false, message: "Path is or contains a git submodule; move or delete it with git.", errorCode: .invalidArgument)
    }

    /// Renames or moves one Files-tree entry. Serves both Rename and Move: the destination is just a path,
    /// and whether only its last component or an ancestor differs from the source is not distinguished
    /// here. Refuses to overwrite an existing destination, and refuses moving a directory into itself.
    ///
    /// A rename whose source and destination differ only by case on a case-insensitive filesystem (e.g.
    /// default APFS) still reads as an existing destination via `attributesOfItem` and is refused here.
    /// Accepted, not special-cased: true case-only renaming needs a two-step (rename to a temporary name,
    /// then to the final one) that this single-shot command does not attempt.
    private func handleWorkspaceFileRenameRequest(_ request: SpacesDeviceWorkspaceFileRenameRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let workspaceDir = try resolveWorkspaceDirectory(workspaceID: request.workspaceID, context: context)
        let sourcePath: String
        switch resolveWorkspaceFileMutationPath(relativePath: request.relativePath, workspaceDir: workspaceDir) {
        case .resolved(let path): sourcePath = path
        case .refused(let response): return response
        }
        let destinationPath: String
        switch resolveWorkspaceFileMutationPath(relativePath: request.destinationRelativePath, workspaceDir: workspaceDir) {
        case .resolved(let path): destinationPath = path
        case .refused(let response): return response
        }
        guard (try? FileManager.default.attributesOfItem(atPath: sourcePath)) != nil else {
            return SpacesDeviceAPIResponse(ok: false, message: "'\(request.relativePath)' was not found.", errorCode: .notFound)
        }
        guard (try? FileManager.default.attributesOfItem(atPath: destinationPath)) == nil else {
            return SpacesDeviceAPIResponse(ok: false, message: "'\(request.destinationRelativePath)' already exists.", errorCode: .conflict)
        }
        if let refusal = try workspaceSubmoduleRefusal(relativePath: request.relativePath, workspaceDir: workspaceDir) { return refusal }
        // A move must not place the source inside itself. Compared as resolved lexical paths with a
        // trailing separator on the source so a sibling that merely shares the source's name as a prefix
        // (e.g. moving "foo" into "foo-bar") is not rejected. A destination equal to the source needs no
        // arm here: the existing-destination check above has already refused it as a conflict.
        guard !destinationPath.hasPrefix(sourcePath + "/") else {
            return SpacesDeviceAPIResponse(ok: false, message: "Cannot move a folder into itself.", errorCode: .invalidArgument)
        }
        do {
            try FileManager.default.createDirectory(
                atPath: (destinationPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try FileManager.default.moveItem(atPath: sourcePath, toPath: destinationPath)
        } catch {
            return SpacesDeviceAPIResponse(
                ok: false, message: "Failed to move workspace entry: \((error as? LocalizedError)?.errorDescription ?? String(describing: error))",
                errorCode: .internalError)
        }
        return SpacesDeviceAPIResponse(ok: true, message: "Renamed workspace entry.")
    }

    /// Deletes one Files-tree entry, and everything under it when it is a directory. Confirming a
    /// non-empty folder's deletion with the user is the client's concern, not the daemon's: this command
    /// simply performs the deletion it is asked for.
    private func handleWorkspaceFileDeleteRequest(_ request: SpacesDeviceWorkspaceFileDeleteRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let workspaceDir = try resolveWorkspaceDirectory(workspaceID: request.workspaceID, context: context)
        let resolvedPath: String
        switch resolveWorkspaceFileMutationPath(relativePath: request.relativePath, workspaceDir: workspaceDir) {
        case .resolved(let path): resolvedPath = path
        case .refused(let response): return response
        }
        guard (try? FileManager.default.attributesOfItem(atPath: resolvedPath)) != nil else {
            return SpacesDeviceAPIResponse(ok: false, message: "'\(request.relativePath)' was not found.", errorCode: .notFound)
        }
        if let refusal = try workspaceSubmoduleRefusal(relativePath: request.relativePath, workspaceDir: workspaceDir) { return refusal }
        do { try FileManager.default.removeItem(atPath: resolvedPath) } catch {
            return SpacesDeviceAPIResponse(
                ok: false, message: "Failed to delete workspace entry: \((error as? LocalizedError)?.errorDescription ?? String(describing: error))",
                errorCode: .internalError)
        }
        return SpacesDeviceAPIResponse(ok: true, message: "Deleted workspace entry.")
    }

    /// Writes `data` to `path` via `Data.write(options: .atomic)`, which writes an auxiliary file in the
    /// same directory and renames it into place — the temp-file-plus-rename atomicity the spec asks for,
    /// without hand-rolling it. Creates any missing intermediate directories first, since `expectedSHA256
    /// == nil` (create) is the one case `path`'s parent might not exist yet.
    ///
    /// This runs on the request's per-workspace `workspaceGitQueue(for:)`, which is not gated against
    /// `workspaceTeardownQueue` (archive/delete). A write racing a workspace's archive or its project's
    /// deletion can therefore recreate part of a just-removed worktree directory via `createDirectory`
    /// above, or report a successful write for content that is deleted moments later. Accepted rather than
    /// gated: deleting a workspace closes its panes first, so hitting this requires a save landing in the
    /// same instant as a delete, and the recreated directory is inert (nothing paired with it) once the
    /// deletion has actually completed.
    ///
    /// The rename-into-place this performs replaces the target file's inode, which drops any custom
    /// extended attributes an existing file carried (Finder tags, quarantine flags, etc.) — empirically
    /// confirmed on macOS. Accepted, with no preservation code: every file here lives in a git worktree,
    /// and git neither tracks nor restores xattrs on checkout or branch switch, so any xattr on one of
    /// these files is already ephemeral regardless of this endpoint — preserving it would mean
    /// platform-divergent copy code in service of metadata with no durability in this domain. POSIX
    /// permissions are a different matter: git does track the exec bit, so this captures an existing
    /// file's mode before the write and restores it after. That restore is required on Linux: Foundation's
    /// atomic write preserves the replaced file's mode on macOS, but swift-corelibs-foundation's atomic
    /// write is a separate implementation that does not — it recreates the file at a default mode instead
    /// (confirmed empirically; see `WorkspaceFileWriteModePreservationTests`, which runs on both platforms).
    /// A newly created file has no prior mode to restore, so it keeps whatever the write gives it.
    ///
    /// `internal` rather than `private`: the existing `workspaceFileWrite` coverage in
    /// `WorkspaceGitServerTests` drives this through the real TLS request/response path, but that harness
    /// needs `Network`/`Security`, which the Linux daemon build does not have — so the mode-preservation
    /// regression test calls this directly instead, the only way to exercise the real write path (not a
    /// reimplementation of it) on both platforms.
    static func atomicallyWriteWorkspaceFile(_ data: Data, to path: String) throws {
        let directory = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let existingPermissions = (try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        if let existingPermissions { try FileManager.default.setAttributes([.posixPermissions: existingPermissions], ofItemAtPath: path) }
    }

    /// Creates the file the Files tree's New file names, and refuses any path that already exists.
    /// `O_CREAT | O_EXCL` is the refusal: the kernel decides "the path was free and is now mine" in one
    /// step, so nothing can appear between deciding and creating, and the open never follows a symlink at
    /// the final component. `EEXIST` reaches the caller as the conflict the user sees.
    ///
    /// Missing parent directories are created first, exactly as `atomicallyWriteWorkspaceFile` does for the
    /// ordinary write path, since a new file's folder can be one the client just created. A create that
    /// then fails leaves those directories behind, which is what an interrupted New folder would leave too.
    private static func exclusivelyCreateWorkspaceFile(_ data: Data, at path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let fileDescriptor = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard fileDescriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                var offset = 0
                while offset < rawBuffer.count {
                    let written = write(fileDescriptor, baseAddress.advanced(by: offset), rawBuffer.count - offset)
                    guard written > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    offset += written
                }
            }
            close(fileDescriptor)
        } catch {
            close(fileDescriptor)
            try? FileManager.default.removeItem(atPath: path)
            throw error
        }
    }

    private func handleWorkspaceDiffManifestChunkRequest(_ request: SpacesDeviceWorkspaceDiffManifestChunkRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        guard request.fileIndex >= 0 else {
            return SpacesDeviceAPIResponse(ok: false, message: "fileIndex must not be negative.", errorCode: .invalidArgument)
        }
        guard !(request.lastCommit && SpacesDeviceWorkspaceDiffEngine.normalizedRefName(request.refName) != nil) else {
            return SpacesDeviceAPIResponse(ok: false, message: "lastCommit and refName are mutually exclusive.", errorCode: .invalidArgument)
        }
        let scope = WorkspaceDiffScope(workspaceID: request.workspaceID, refName: request.refName, lastCommit: request.lastCommit)
        let manifestID: String
        let manifest: WorkspaceDiffTransferStore.ManifestSession
        if let requestedManifestID = request.manifestID, !requestedManifestID.isEmpty {
            manifestID = requestedManifestID
            switch workspaceDiffTransfers.lookupManifest(manifestID: manifestID, scope: scope) {
            case .found(let session): manifest = session
            case .missing:
                return SpacesDeviceAPIResponse(ok: false, message: "Workspace diff manifest expired or was released.", errorCode: .notFound)
            case .mismatched:
                return SpacesDeviceAPIResponse(
                    ok: false, message: "Workspace diff manifest does not match this workspace or scope.", errorCode: .invalidArgument)
            }
        } else {
            guard request.fileIndex == 0 else {
                return SpacesDeviceAPIResponse(
                    ok: false, message: "manifestID is required after the initial metadata chunk.", errorCode: .invalidArgument)
            }
            let deadlineStart = Date()
            let workspaceDir = try resolveWorkspaceDirectory(workspaceID: request.workspaceID, context: context)
            try SpacesDeviceWorkspaceDiffEngine.assertIsGitRepository(workspaceDir: workspaceDir, gitClient: workspaceGitClient)
            if !scope.lastCommit, let refName = scope.refName {
                try SpacesDeviceWorkspaceDiffEngine.assertRefIsResolvable(
                    workspaceDir: workspaceDir, refName: refName, gitClient: workspaceGitClient, deadlineStart: deadlineStart)
            }
            let snapshot = try SpacesDeviceWorkspaceDiffEngine.buildDiffPlanSnapshot(
                workspaceDir: workspaceDir, refName: scope.refName, lastCommit: scope.lastCommit, gitClient: workspaceGitClient,
                deadlineStart: deadlineStart)
            let createdManifest = workspaceDiffTransfers.createManifest(scope: scope, snapshot: snapshot)
            manifestID = createdManifest.manifestID
            let session = createdManifest.session
            // The store may evict this manifest as another workspace request creates a generation before
            // the response is encoded. Use the atomically returned session rather than looking it up again;
            // the session is still valid for this response and retains the store's TTL/capacity decision.
            manifest = session
        }
        return try workspaceDiffManifestChunkResponse(manifestID: manifestID, snapshot: manifest.snapshot, fileIndex: request.fileIndex)
    }

    /// Includes the Device API envelope in the cap, not just the metadata array. Individual file metadata
    /// is encoded once to account for its exact JSON escaping; the empty-envelope baseline with `Int.max`
    /// reserves the largest possible cursor encoding, so this linear pass never underestimates response size.
    private static let workspaceDiffManifestChunkByteCap = 4 * 1024 * 1024

    func workspaceDiffManifestChunkResponse(manifestID: String, snapshot: SpacesDeviceWorkspaceDiffEngine.DiffPlanSnapshot, fileIndex: Int) throws
        -> SpacesDeviceAPIResponse
    {
        guard fileIndex <= snapshot.plans.count else {
            return SpacesDeviceAPIResponse(ok: false, message: "fileIndex is outside this workspace diff manifest.", errorCode: .invalidArgument)
        }
        let empty = SpacesDeviceAPIResponse(
            ok: true, message: "Loaded workspace diff manifest metadata chunk.",
            result: .workspaceDiffManifestChunk(
                .init(manifestID: manifestID, scopeSignature: snapshot.scopeSignature, files: [], nextFileIndex: Int.max)))
        // The wire is line-framed, so include its trailing newline in the public 4 MiB bound too.
        var encodedByteCount = try SpacesDeviceAPICodec.encodeResponseLine(empty).count
        var chunk: [SpacesDeviceWorkspaceDiffManifestFile] = []
        let metadataEncoder = JSONEncoder()
        var nextIndex = fileIndex
        while nextIndex < snapshot.plans.count {
            let plan = snapshot.plans[nextIndex]
            let file = SpacesDeviceWorkspaceDiffManifestFile(
                path: plan.path, oldPath: plan.oldPath, status: plan.status, comparisonBaseRevision: plan.comparisonBaseRevision,
                isSubmodule: plan.isSubmodule, submodulePath: plan.submodulePath)
            let encodedFileByteCount = try metadataEncoder.encode(file).count
            let delimiterByteCount = chunk.isEmpty ? 0 : 1
            guard encodedByteCount + delimiterByteCount + encodedFileByteCount <= Self.workspaceDiffManifestChunkByteCap else { break }
            encodedByteCount += delimiterByteCount + encodedFileByteCount
            chunk.append(file)
            nextIndex += 1
        }
        guard !chunk.isEmpty || fileIndex == snapshot.plans.count else {
            return SpacesDeviceAPIResponse(
                ok: false, message: "One workspace diff manifest file identity exceeds the metadata response limit.", errorCode: .payloadTooLarge)
        }
        let response = SpacesDeviceAPIResponse(
            ok: true, message: "Loaded workspace diff manifest metadata chunk.",
            result: .workspaceDiffManifestChunk(
                .init(
                    manifestID: manifestID, scopeSignature: snapshot.scopeSignature, files: chunk,
                    nextFileIndex: nextIndex < snapshot.plans.count ? nextIndex : nil)))
        let encodedResponse = try SpacesDeviceAPICodec.encodeResponseLine(response)
        precondition(
            encodedResponse.count <= Self.workspaceDiffManifestChunkByteCap, "Workspace diff manifest metadata response exceeded its byte cap.")
        return response
    }

    private func handleWorkspaceDiffManifestReleaseRequest(_ request: SpacesDeviceWorkspaceDiffManifestReleaseRequest) -> SpacesDeviceAPIResponse {
        guard !request.manifestID.isEmpty else {
            return SpacesDeviceAPIResponse(ok: false, message: "manifestID is required to release a diff manifest.", errorCode: .invalidArgument)
        }
        guard !(request.lastCommit && SpacesDeviceWorkspaceDiffEngine.normalizedRefName(request.refName) != nil) else {
            return SpacesDeviceAPIResponse(ok: false, message: "lastCommit and refName are mutually exclusive.", errorCode: .invalidArgument)
        }
        let scope = WorkspaceDiffScope(workspaceID: request.workspaceID, refName: request.refName, lastCommit: request.lastCommit)
        switch workspaceDiffTransfers.releaseManifest(manifestID: request.manifestID, scope: scope) {
        case .found: return SpacesDeviceAPIResponse(ok: true, message: "Released workspace diff manifest.")
        case .missing:
            // Release is an idempotent cleanup request. A client may retry after the daemon accepted the
            // first release but lost its response, or release after TTL did the same work.
            return SpacesDeviceAPIResponse(ok: true, message: "Workspace diff manifest was already released or expired.")
        case .mismatched:
            return SpacesDeviceAPIResponse(
                ok: false, message: "Workspace diff manifest does not match this workspace or scope.", errorCode: .invalidArgument)
        }
    }

    private func handleWorkspaceDiffFileChunkRequest(_ request: SpacesDeviceWorkspaceDiffFileChunkRequest, context _: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        guard request.byteOffset >= 0 else {
            return SpacesDeviceAPIResponse(ok: false, message: "byteOffset must not be negative.", errorCode: .invalidArgument)
        }
        guard !request.manifestID.isEmpty else {
            return SpacesDeviceAPIResponse(
                ok: false, message: "manifestID is required for a workspace diff patch range.", errorCode: .invalidArgument)
        }
        guard !(request.lastCommit && SpacesDeviceWorkspaceDiffEngine.normalizedRefName(request.refName) != nil) else {
            return SpacesDeviceAPIResponse(ok: false, message: "lastCommit and refName are mutually exclusive.", errorCode: .invalidArgument)
        }
        let scope = WorkspaceDiffScope(workspaceID: request.workspaceID, refName: request.refName, lastCommit: request.lastCommit)

        if request.cancel {
            guard let transferID = request.transferID, !transferID.isEmpty else {
                return SpacesDeviceAPIResponse(ok: false, message: "transferID is required to cancel a patch transfer.", errorCode: .invalidArgument)
            }
            switch workspaceDiffTransfers.lookupPatch(
                manifestID: request.manifestID, transferID: transferID, scope: scope, relativePath: request.relativePath)
            {
            case .found:
                _ = workspaceDiffTransfers.removePatch(transferID: transferID)
                return SpacesDeviceAPIResponse(ok: true, message: "Cancelled workspace diff patch transfer.")
            case .missing:
                // Cancellation is also idempotent: its only product effect is releasing a private file.
                return SpacesDeviceAPIResponse(ok: true, message: "Workspace diff patch transfer was already cancelled or expired.")
            case .mismatched:
                return SpacesDeviceAPIResponse(
                    ok: false, message: "Workspace diff patch transfer does not match this manifest, workspace, scope, or file.",
                    errorCode: .invalidArgument)
            }
        }

        if request.byteOffset == 0 {
            guard request.transferID == nil else {
                return SpacesDeviceAPIResponse(
                    ok: false, message: "The initial workspace diff patch range must not include transferID.", errorCode: .invalidArgument)
            }
            let manifest: WorkspaceDiffTransferStore.ManifestSession
            switch workspaceDiffTransfers.lookupManifest(manifestID: request.manifestID, scope: scope) {
            case .found(let session): manifest = session
            case .missing:
                return SpacesDeviceAPIResponse(ok: false, message: "Workspace diff manifest expired or was released.", errorCode: .notFound)
            case .mismatched:
                return SpacesDeviceAPIResponse(
                    ok: false, message: "Workspace diff manifest does not match this workspace or scope.", errorCode: .invalidArgument)
            }

            if let existing = workspaceDiffTransfers.lookupPatchForInitialRange(
                manifestID: request.manifestID, scope: scope, relativePath: request.relativePath)
            {
                let transfer = SpacesDeviceWorkspaceDiffEngine.FilePatchTransfer(
                    scopeSignature: existing.patch.scopeSignature, file: existing.patch.file, patchByteCount: existing.patch.byteCount)
                return try workspaceDiffPatchChunkResponse(
                    transferID: existing.transferID, transfer: transfer, byteOffset: 0, outputURL: existing.patch.outputURL)
            }

            let outputURL = try makeWorkspaceDiffPatchTransferFile()
            var retainedByTransfer = false
            defer { if !retainedByTransfer { try? FileManager.default.removeItem(at: outputURL.deletingLastPathComponent()) } }
            guard
                let transfer = try SpacesDeviceWorkspaceDiffEngine.writeDiffFilePatch(
                    snapshot: manifest.snapshot, relativePath: request.relativePath, outputURL: outputURL, gitClient: workspaceGitClient,
                    deadlineStart: Date())
            else {
                return SpacesDeviceAPIResponse(
                    ok: false, message: "The requested file is not changed in this workspace diff manifest.", errorCode: .notFound)
            }

            // Binary, empty, and submodule-pointer patches have complete metadata but no byte stream: a
            // gitlink's "content" is a commit id, not text, so the Editor renders `transfer.file.submodule`
            // as a read-only pointer summary rather than a unified diff, and the (tiny, two-line) patch text
            // git actually produced for it is discarded here rather than streamed. Do not create a transfer
            // that a client could only discover is already complete on a needless second request.
            // An Editor client predating the `submodule` metadata would see a non-binary entry with no
            // patch bytes; the `SpacesWireProtocol.version` bump that came with this field keeps such a
            // client from pairing with this daemon at all, so no older-shape bytes are streamed.
            guard !transfer.file.isBinary, transfer.file.submodule == nil, transfer.patchByteCount > 0 else {
                return SpacesDeviceAPIResponse(
                    ok: true, message: "Loaded workspace diff patch metadata.",
                    result: .workspaceDiffFileChunk(.init(scopeSignature: transfer.scopeSignature, file: transfer.file)))
            }

            let transferID = workspaceDiffTransfers.createPatch(
                manifestID: request.manifestID, scope: scope, relativePath: request.relativePath, scopeSignature: transfer.scopeSignature,
                file: transfer.file, outputURL: outputURL, byteCount: transfer.patchByteCount)
            retainedByTransfer = true
            do { return try workspaceDiffPatchChunkResponse(transferID: transferID, transfer: transfer, byteOffset: 0, outputURL: outputURL) } catch {
                _ = workspaceDiffTransfers.removePatch(transferID: transferID)
                throw error
            }
        }

        guard let transferID = request.transferID, !transferID.isEmpty else {
            return SpacesDeviceAPIResponse(
                ok: false, message: "transferID is required after the initial workspace diff patch range.", errorCode: .invalidArgument)
        }
        switch workspaceDiffTransfers.lookupPatch(
            manifestID: request.manifestID, transferID: transferID, scope: scope, relativePath: request.relativePath)
        {
        case .found(let session):
            let transfer = SpacesDeviceWorkspaceDiffEngine.FilePatchTransfer(
                scopeSignature: session.scopeSignature, file: session.file, patchByteCount: session.byteCount)
            do {
                return try workspaceDiffPatchChunkResponse(
                    transferID: transferID, transfer: transfer, byteOffset: request.byteOffset, outputURL: session.outputURL)
            } catch {
                _ = workspaceDiffTransfers.removePatch(transferID: transferID)
                throw error
            }
        case .missing: return SpacesDeviceAPIResponse(ok: false, message: "Workspace diff patch transfer or manifest expired.", errorCode: .notFound)
        case .mismatched:
            return SpacesDeviceAPIResponse(
                ok: false, message: "Workspace diff patch transfer does not match this manifest, workspace, scope, or file.",
                errorCode: .invalidArgument)
        }
    }

    /// Every line-framed Device API response, including base64 and its envelope, fits this transport bound.
    private static let workspaceDiffPatchResponseByteCap = 4 * 1024 * 1024

    private func workspaceDiffPatchChunkResponse(
        transferID: String, transfer: SpacesDeviceWorkspaceDiffEngine.FilePatchTransfer, byteOffset: Int, outputURL: URL
    ) throws -> SpacesDeviceAPIResponse {
        guard Int64(byteOffset) <= transfer.patchByteCount else {
            return SpacesDeviceAPIResponse(ok: false, message: "byteOffset is outside this workspace diff patch.", errorCode: .invalidArgument)
        }
        let rawByteCap = try workspaceDiffPatchInitialRawByteCap(transferID: transferID, transfer: transfer)
        var (bytes, nextByteOffset) = try readWorkspaceDiffPatchChunk(
            at: outputURL, byteOffset: byteOffset, byteCount: transfer.patchByteCount, rawByteCap: rawByteCap)
        var response = workspaceDiffPatchResponse(transferID: transferID, transfer: transfer, bytes: bytes, nextByteOffset: nextByteOffset)
        if try SpacesDeviceAPICodec.encodeResponseLine(response).count > Self.workspaceDiffPatchResponseByteCap {
            let fittedByteCount = try workspaceDiffPatchFittingByteCount(
                transferID: transferID, transfer: transfer, bytes: bytes, byteOffset: byteOffset)
            bytes = Data(bytes.prefix(fittedByteCount))
            nextByteOffset = Int64(byteOffset) + Int64(bytes.count) < transfer.patchByteCount ? byteOffset + bytes.count : nil
            response = workspaceDiffPatchResponse(transferID: transferID, transfer: transfer, bytes: bytes, nextByteOffset: nextByteOffset)
        }
        if nextByteOffset == nil { workspaceDiffTransfers.markPatchComplete(transferID: transferID) }
        let encodedResponseByteCount = try SpacesDeviceAPICodec.encodeResponseLine(response).count
        precondition(
            encodedResponseByteCount <= Self.workspaceDiffPatchResponseByteCap, "Workspace diff patch response exceeded its transport byte cap.")
        return response
    }

    private func workspaceDiffPatchResponse(
        transferID: String, transfer: SpacesDeviceWorkspaceDiffEngine.FilePatchTransfer, bytes: Data, nextByteOffset: Int?
    ) -> SpacesDeviceAPIResponse {
        let isComplete = nextByteOffset == nil
        return SpacesDeviceAPIResponse(
            ok: true, message: "Loaded workspace diff patch chunk.",
            result: .workspaceDiffFileChunk(
                .init(
                    scopeSignature: transfer.scopeSignature, file: transfer.file, transferID: isComplete ? nil : transferID,
                    patchBase64Data: bytes.base64EncodedString(), nextByteOffset: nextByteOffset)))
    }

    /// This first read reserves base64 expansion. The exact serialized response below verifies the
    /// complete transport representation and reduces the range through the same path when needed.
    private func workspaceDiffPatchInitialRawByteCap(transferID: String, transfer: SpacesDeviceWorkspaceDiffEngine.FilePatchTransfer) throws -> Int {
        let reserved = SpacesDeviceAPIResponse(
            ok: true, message: "Loaded workspace diff patch chunk.",
            result: .workspaceDiffFileChunk(
                .init(
                    scopeSignature: transfer.scopeSignature, file: transfer.file, transferID: transferID, patchBase64Data: "", nextByteOffset: Int.max
                )))
        let envelopeBytes = try SpacesDeviceAPICodec.encodeResponseLine(reserved).count
        let base64Groups = max(0, (Self.workspaceDiffPatchResponseByteCap - envelopeBytes) / 4)
        return base64Groups * 3
    }

    /// Finds the largest prefix whose actual encoded response fits. Most base64 payloads fit the initial
    /// budget without entering here; this handles any additional serialized representation overhead.
    private func workspaceDiffPatchFittingByteCount(
        transferID: String, transfer: SpacesDeviceWorkspaceDiffEngine.FilePatchTransfer, bytes: Data, byteOffset: Int
    ) throws -> Int {
        var lowerBound = 0
        var upperBound = bytes.count
        while lowerBound < upperBound {
            let candidateByteCount = (lowerBound + upperBound + 1) / 2
            let candidate = Data(bytes.prefix(candidateByteCount))
            let nextByteOffset = Int64(byteOffset) + Int64(candidateByteCount) < transfer.patchByteCount ? byteOffset + candidateByteCount : nil
            let response = workspaceDiffPatchResponse(transferID: transferID, transfer: transfer, bytes: candidate, nextByteOffset: nextByteOffset)
            if try SpacesDeviceAPICodec.encodeResponseLine(response).count <= Self.workspaceDiffPatchResponseByteCap {
                lowerBound = candidateByteCount
            } else {
                upperBound = candidateByteCount - 1
            }
        }
        return lowerBound
    }

    private func readWorkspaceDiffPatchChunk(at outputURL: URL, byteOffset: Int, byteCount: Int64, rawByteCap: Int) throws -> (Data, Int?) {
        guard let handle = FileHandle(forReadingAtPath: outputURL.path) else {
            throw NSError(
                domain: "SpacesDeviceAPIServer", code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Workspace diff patch transfer is no longer available."])
        }
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(byteOffset))
        let bytes = try handle.read(upToCount: rawByteCap) ?? Data()
        guard !bytes.isEmpty || Int64(byteOffset) == byteCount else {
            throw NSError(
                domain: "SpacesDeviceAPIServer", code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Workspace diff patch transfer was truncated before its expected end."])
        }
        let nextOffset = Int64(byteOffset) + Int64(bytes.count)
        return (bytes, nextOffset < byteCount ? Int(nextOffset) : nil)
    }

    /// Creates one 0700 UUID directory and one 0600 empty output file. `git diff --output` writes only to
    /// that private, daemon-minted path; no client path is ever used for the transfer artifact.
    private func makeWorkspaceDiffPatchTransferFile() throws -> URL {
        let fileManager = FileManager.default
        for _ in 0..<3 {
            let directory = fileManager.temporaryDirectory.appendingPathComponent("spaces-workspace-diff-\(UUID().uuidString)", isDirectory: true)
            do { try fileManager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) } catch {
                continue  // UUID collision or transient temp-dir race: mint another unique directory.
            }
            let outputURL = directory.appendingPathComponent("patch", isDirectory: false)
            if fileManager.createFile(atPath: outputURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) { return outputURL }
            try? fileManager.removeItem(at: directory)
        }
        throw NSError(
            domain: "SpacesDeviceAPIServer", code: 500,
            userInfo: [NSLocalizedDescriptionKey: "Could not create workspace diff patch transfer storage."])
    }

    private func handleUpdateProjectConfigRequest(_ request: SpacesDeviceProjectConfigUpdateRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        try context.orchestrator().updateProjectConfig(projectID: request.projectID, updateAllWorkspaces: request.updateAllWorkspaces) { config in
            config.setupScript = normalizedOptionalString(request.config.setupScript)
            config.stopScript = normalizedOptionalString(request.config.stopScript)
            config.ports = request.config.ports.map(workspacePort)
            config.processes = request.config.processes.map(workspaceProcess)
            config.browserSessions = request.config.browserSessions.map(workspaceBrowserSession)
        }
        return try refreshedMutationResponse(context: context, message: "Updated project settings.", projectID: request.projectID)
    }

    private func handleUpdateProjectMetadataRequest(_ request: SpacesDeviceProjectMetadataUpdateRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let orchestrator = try context.orchestrator()
        if request.updatesHidden {
            try context.store().withTransaction {
                try orchestrator.updateProjectHidden(projectID: request.projectID, isHidden: request.isHidden == true)
            }
        }
        return try refreshedMutationResponse(context: context, message: "Updated project metadata.", projectID: request.projectID)
    }

    private func handleUpdateWorkspaceConfigRequest(_ request: SpacesDeviceWorkspaceConfigUpdateRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        try context.orchestrator().updateWorkspaceSettings(workspaceID: request.workspaceID) { config in
            config.stopScript = normalizedOptionalString(request.config.stopScript)
            config.ports = request.config.ports.map(workspacePort)
            config.processes = request.config.processes.map(workspaceProcess)
            config.browserSessions = request.config.browserSessions.map(workspaceBrowserSession)
        }
        return try refreshedMutationResponse(context: context, message: "Updated workspace settings.", workspaceID: request.workspaceID)
    }

    private func handleUpdateWorkspaceMetadataRequest(_ request: SpacesDeviceWorkspaceMetadataUpdateRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let orchestrator = try context.orchestrator()
        if request.updatesBranch {
            try orchestrator.updateWorkspaceMetadata(workspaceID: request.workspaceID, branch: normalizedString(request.branch) ?? "")
        }
        if request.updatesNotes || request.updatesHidden {
            try context.store().withTransaction {
                if request.updatesNotes {
                    try orchestrator.updateWorkspaceNotes(workspaceID: request.workspaceID, notes: normalizedOptionalString(request.notes))
                }
                if request.updatesHidden {
                    try orchestrator.updateWorkspaceHidden(workspaceID: request.workspaceID, isHidden: request.isHidden == true)
                }
            }
        }
        return try refreshedMutationResponse(context: context, message: "Updated workspace metadata.", workspaceID: request.workspaceID)
    }

    private static func wireReviewCommentSide(_ side: WorkspaceReviewCommentSide) -> SpacesDeviceReviewCommentSide {
        switch side {
        case .old: .old
        case .new: .new
        }
    }

    private static func storeReviewCommentSide(_ side: SpacesDeviceReviewCommentSide) -> WorkspaceReviewCommentSide {
        switch side {
        case .old: .old
        case .new: .new
        }
    }

    private static func wireReviewComment(from record: WorkspaceReviewCommentRecord) -> SpacesDeviceReviewComment {
        SpacesDeviceReviewComment(
            id: record.id, filePath: record.filePath, side: wireReviewCommentSide(record.side), lineNumber: record.lineNumber,
            lineText: record.lineText, body: record.body, createdAt: record.createdAt, revision: record.revision)
    }

    /// round-13 Fix 3: stays on the main serial device-API queue and does not take `reviewCommentQueue` — it
    /// is a read-only draft list with no compare-then-write step to protect, unlike upsert/delete/send below
    /// (all diverted to a terminal-control lane; descriptor lane `.terminalControl`, see
    /// `SpacesDeviceAPICommandDescriptor`).
    private func handleWorkspaceReviewCommentListRequest(_ request: SpacesDeviceWorkspaceReviewCommentListRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        _ = try resolveWorkspaceDirectory(workspaceID: request.workspaceID, context: context)
        let drafts = try context.store().reviewCommentDrafts(workspaceID: request.workspaceID)
        return SpacesDeviceAPIResponse(
            ok: true, message: "Listed review comments.",
            result: .workspaceReviewCommentList(.init(comments: drafts.map(Self.wireReviewComment(from:)))))
    }

    /// Creates a draft when `request.id` is nil, or updates an existing one's body/anchor when it names a
    /// draft this workspace owns. Rejects an `id` naming another workspace's comment or an already-sent
    /// (archived) one, rather than silently creating an unrelated new draft under that id — and, the same
    /// way, rejects an `id` that names no comment at all (`.notFound`, mirroring
    /// `handleWorkspaceReviewCommentDeleteRequest`) rather than silently creating a fresh draft under a
    /// caller-supplied id the store never issued. Only a nil `id` is a create.
    ///
    /// Runs on a terminal-control lane (descriptor lane `.terminalControl`; see
    /// `SpacesDeviceAPICommandDescriptor`), which has no `RequestContext` of its own, so — mirroring
    /// `handleWorkspaceReviewCommentsSendRequest` — this opens
    /// its own `SQLiteStore` directly instead of depending on one. Its store read+write body still runs
    /// inside `reviewCommentQueue.sync` (see that queue's doc comment) so it cannot interleave with a
    /// `.workspaceReviewCommentsSend` mid-flight on the same draft.
    private func handleWorkspaceReviewCommentUpsertRequest(_ request: SpacesDeviceWorkspaceReviewCommentUpsertRequest) throws
        -> SpacesDeviceAPIResponse
    {
        guard !request.filePath.isEmpty else {
            return SpacesDeviceAPIResponse(ok: false, message: "filePath is required.", errorCode: .invalidArgument)
        }
        guard !request.body.isEmpty else { return SpacesDeviceAPIResponse(ok: false, message: "body is required.", errorCode: .invalidArgument) }
        return try reviewCommentQueue.sync {
            let store = try SQLiteStore(path: DatabaseLocator.defaultPath())
            // Same gate every other file/diff/review-comment surface resolves through: a home workspace
            // has no editor, so a draft can never be filed against it.
            _ = try Self.resolveEditableWorkspace(workspaceID: request.workspaceID, store: store)
            // Accepted risk (round-12): no revision check on this read-modify-write, so a concurrent
            // upsert of the same draft from another pane is last-write-wins — see the request struct's
            // doc comment in SpacesDeviceAPIProtocol.swift. Only `reviewCommentsSend` enforces a revision.
            var existing: WorkspaceReviewCommentRecord?
            if let id = request.id {
                guard let found = try store.reviewComment(id: id) else {
                    return SpacesDeviceAPIResponse(ok: false, message: "Comment '\(id)' was not found.", errorCode: .notFound)
                }
                if found.workspaceID != request.workspaceID {
                    return SpacesDeviceAPIResponse(
                        ok: false, message: "Comment '\(id)' does not belong to this workspace.", errorCode: .invalidArgument)
                }
                if found.sentAt != nil {
                    return SpacesDeviceAPIResponse(
                        ok: false, message: "Comment '\(id)' was already sent and cannot be edited.", errorCode: .invalidArgument)
                }
                existing = found
            }
            let now = TerminalSessionTimestamp.string(from: Date())
            // `revision` is bound only for the case `upsertReviewComment` treats as a fresh INSERT (no
            // `existing` row); its `ON CONFLICT` arm bumps the stored column itself (`revision =
            // ...revision + 1`) and ignores this bound value, so `existing?.revision` here is never actually
            // written on an update — it just satisfies the record's initializer.
            //
            // round-14 accepted risk: a create whose response is lost after `upsertReviewComment` below
            // commits (e.g. the connection drops between commit and delivery) leaves the client's card
            // stuck "provisional"; the client's natural retry-on-no-response then inserts a SECOND row
            // (`request.id` is nil on that retry too, so `UUID().uuidString` mints a new id) for what the
            // user perceives as one comment. Not fixed for v1: the window is narrow (response lost in that
            // specific gap, then a retry landing), the symptom is just a duplicate draft card the user can
            // delete like any other, and the real fix — client-selected ids with create-if-missing/upsert-
            // by-client-id semantics — would weaken the already-sent guard just above, which currently trusts
            // that an `id` naming an existing row is a real edit intent rather than a possibly-colliding
            // client-chosen id.
            let record = WorkspaceReviewCommentRecord(
                id: request.id ?? UUID().uuidString, workspaceID: request.workspaceID, filePath: request.filePath,
                side: Self.storeReviewCommentSide(request.side), lineNumber: request.lineNumber, lineText: request.lineText, body: request.body,
                createdAt: existing?.createdAt ?? now, updatedAt: now, revision: existing?.revision ?? 0, sentAt: nil)
            try store.upsertReviewComment(record)
            // Re-read rather than echo `record`: on an update, the store computed the actual persisted
            // `revision` itself (see above), so `record.revision` is not what's on disk — the client's local
            // mirror must get the real value or its next send would compare against a stale one and fail
            // `.conflict` on a draft it just saved successfully.
            guard let persisted = try store.reviewComment(id: record.id) else {
                preconditionFailure("Review comment '\(record.id)' vanished immediately after being upserted on the same request handler.")
            }
            return SpacesDeviceAPIResponse(
                ok: true, message: "Saved review comment.",
                result: .workspaceReviewCommentUpsert(.init(comment: Self.wireReviewComment(from: persisted))))
        }
    }

    /// Runs its store read+write body on `reviewCommentQueue` for the same reason as the upsert handler above:
    /// closes the window where a delete could remove a draft a concurrent send just validated against.
    ///
    /// Delete is a DRAFT-only operation: only a comment with `sentAt == nil` can be removed. The archive is
    /// append-only from the client's perspective — once a comment is sent, no client request can erase that
    /// durable record, matching the upsert handler's own already-sent protection against edits above.
    ///
    /// Like the upsert handler above, this runs on a terminal-control lane and so has no
    /// `RequestContext` — it opens its own `SQLiteStore` directly, mirroring `handleWorkspaceReviewCommentsSendRequest`.
    private func handleWorkspaceReviewCommentDeleteRequest(_ request: SpacesDeviceWorkspaceReviewCommentDeleteRequest) throws
        -> SpacesDeviceAPIResponse
    {
        return try reviewCommentQueue.sync {
            let store = try SQLiteStore(path: DatabaseLocator.defaultPath())
            // Same gate every other file/diff/review-comment surface resolves through: a home workspace
            // has no editor, so it can own no draft to delete.
            _ = try Self.resolveEditableWorkspace(workspaceID: request.workspaceID, store: store)
            guard let existing = try store.reviewComment(id: request.id), existing.workspaceID == request.workspaceID else {
                return SpacesDeviceAPIResponse(ok: false, message: "Comment '\(request.id)' was not found.", errorCode: .notFound)
            }
            guard existing.sentAt == nil else {
                return SpacesDeviceAPIResponse(
                    ok: false, message: "Comment '\(request.id)' was already sent and cannot be deleted.", errorCode: .invalidArgument)
            }
            try store.deleteReviewComment(id: request.id)
            return SpacesDeviceAPIResponse(ok: true, message: "Deleted review comment.")
        }
    }

    /// Writes `request.text` to `request.sessionID`'s terminal input using the same control-socket path
    /// `handleSendTerminalInputRequest` uses, then — only if that write succeeds — marks every entry in
    /// `request.comments` sent. Composing send-then-archive here rather than as two client calls is what
    /// guarantees a comment is never archived unless its text was actually sent (the daemon-side write and
    /// archive can't be split by a client crash between them the way two separate calls could); the
    /// converse — a comment that was sent always ends up archived — is not guaranteed (a daemon crash
    /// between the write and `markReviewCommentsSent` below would leave it sent-but-still-draft), an
    /// accepted low-probability gap since a client whose send timed out already has to reconcile by
    /// re-reading the draft list. See docs/implementation.md for the fuller rationale.
    ///
    /// Each entry's `revision` is checked against the draft's current one before anything is written:
    /// the client's local mirror was read at some point in the past and may be stale (another edit landed
    /// on the same draft — this client or another surface entirely — since then), and sending its
    /// possibly-outdated `text` composed from that stale body would silently discard the newer edit once
    /// the comment is archived. A mismatch is a version conflict, not a missing-argument or ownership
    /// problem, hence `.conflict` rather than `.invalidArgument` for that one check. `revision` (not
    /// `updatedAt`) is the token: `updatedAt` has whole-second resolution, so two edits inside the same
    /// second would leave it unchanged and this check would silently pass over genuinely stale text.
    ///
    /// Runs on a terminal-control lane (descriptor lane `.terminalControl`; see
    /// `SpacesDeviceAPICommandDescriptor`), which has no `RequestContext` of its own — mirrors
    /// `computeWorkspaceDiffScopeSignature`'s "a store belongs to the queue that opened
    /// it" confinement rule by opening its own `SQLiteStore` here rather than sharing one from `queue`.
    ///
    /// The entire body additionally runs inside `try reviewCommentQueue.sync` (see that queue's doc comment):
    /// every comment's `revision` is checked up front, but the session/runtime validation, the terminal-control
    /// write, and `markReviewCommentsSent` below all happen afterward — without this queue, an upsert could
    /// still land in that gap and get silently overwritten by the stale text this handler already validated as
    /// fresh. Blocking `reviewCommentQueue` for the control-socket round trip's duration is acceptable: it is a
    /// local unix-domain-socket call (not network), bounded by `TerminalControlClient.send`'s own timeout, and
    /// review-comment sends are always a direct user click, never a hot path — a few extra ms of queue
    /// contention on the rare concurrent edit buys out the TOCTOU. This nests `reviewCommentQueue.sync` inside
    /// the outer terminal-control lane that routed the request here; that is safe only because they are
    /// distinct queue objects and nothing this body calls — `SQLiteStore`, `TerminalControlClient.send`,
    /// `TerminalSessionPersistence` — dispatches back onto either queue (verified: none of the three uses
    /// `DispatchQueue` at all).
    private func handleWorkspaceReviewCommentsSendRequest(_ request: SpacesDeviceWorkspaceReviewCommentsSendRequest) throws -> SpacesDeviceAPIResponse
    {
        guard !request.comments.isEmpty else {
            return SpacesDeviceAPIResponse(ok: false, message: "comments is required.", errorCode: .invalidArgument)
        }
        return try reviewCommentQueue.sync {
            let store = try SQLiteStore(path: DatabaseLocator.defaultPath())
            // Same gate every other file/diff/review-comment surface resolves through: a home workspace
            // has no editor, so it can own no drafts to send.
            _ = try Self.resolveEditableWorkspace(workspaceID: request.workspaceID, store: store)
            for entry in request.comments {
                guard let comment = try store.reviewComment(id: entry.id), comment.workspaceID == request.workspaceID, comment.sentAt == nil else {
                    return SpacesDeviceAPIResponse(
                        ok: false, message: "Comment '\(entry.id)' is not a draft belonging to this workspace.", errorCode: .invalidArgument)
                }
                guard comment.revision == entry.revision else {
                    return SpacesDeviceAPIResponse(ok: false, message: "Comment '\(entry.id)' changed since it was last read.", errorCode: .conflict)
                }
            }

            // Validate the session belongs to this workspace and is running. `handleSendTerminalInputRequest`
            // (the general-purpose terminal-send endpoint this reuses below) does neither check — its callers
            // (agent tooling, client typing) already hold a session the caller is known to own — so this
            // composes both checks fresh from the session's persisted launch configuration and runtime state.
            let paths = try TerminalSessionPaths.forSession(id: request.sessionID)
            guard let launchConfiguration = try? TerminalSessionPersistence.readLaunchConfiguration(paths: paths),
                launchConfiguration.workspaceID == request.workspaceID
            else {
                return SpacesDeviceAPIResponse(
                    ok: false, message: "Terminal session '\(request.sessionID)' does not belong to this workspace.", errorCode: .invalidArgument)
            }
            guard let runtimeState = try? TerminalSessionPersistence.readRuntimeState(paths: paths), runtimeState.state.isInteractive else {
                return SpacesDeviceAPIResponse(
                    ok: false, message: "Terminal session '\(request.sessionID)' is not running.", errorCode: .sessionNotRunning)
            }
            guard FileManager.default.fileExists(atPath: paths.controlSocketPath) else {
                return SpacesDeviceAPIResponse(
                    ok: false, message: "Terminal session '\(request.sessionID)' is not available.", errorCode: .sessionNotAvailable)
            }
            // The interactive runtime can outlive the agent process as a bare shell. Re-read the agent
            // row immediately before writing so a session that has since exited cannot receive review text
            // merely because its launch configuration and control socket are still present.
            guard let agent = try store.agentWindowByTerminalSession(terminalSessionID: request.sessionID), agent.workspaceID == request.workspaceID,
                agent.status != .exited
            else {
                return SpacesDeviceAPIResponse(
                    ok: false, message: "Terminal session '\(request.sessionID)' is not an active coding agent.", errorCode: .invalidArgument)
            }

            // `appendNewline: true` is what makes `handleSendTerminalInputRequest`'s underlying PTY write
            // submit a bracketed-paste write with a separate CR (0x0D) afterward (see
            // `GhosttyEmbeddedSessionHost.controlResponseForSendRequest`) — embedded LFs inside a bracketed
            // paste are literal content to a TUI's line editor, not an Enter keypress, so this always
            // submits rather than leaving the comment sitting unsent in the agent's input buffer.
            let sendResponse = try TerminalControlClient.send(
                request: TerminalControlRequest(
                    command: .send(TerminalControlSendPayload(text: request.text, bytes: nil, clientID: nil, ownerEpoch: nil, appendNewline: true))),
                socketPath: paths.controlSocketPath)
            guard sendResponse.ok else { return SpacesDeviceAPIResponse(ok: false, message: sendResponse.message, errorCode: sendResponse.errorCode) }

            try store.markReviewCommentsSent(ids: request.comments.map(\.id), sentAt: TerminalSessionTimestamp.string(from: Date()))
            return SpacesDeviceAPIResponse(ok: true, message: "Sent review comments.")
        }
    }

    private func handleOpenWorkspaceTerminalRequest(_ request: SpacesDeviceWorkspaceReference, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let workspaceID = request.workspaceID
        let orchestrator = try context.orchestrator()
        let reservation = try orchestrator.reserveWorkspaceTerminalLaunch(workspaceID: workspaceID)
        let response: SpacesDeviceAPIResponse
        do {
            response = try refreshedMutationResponse(
                context: context, message: "Opened workspace terminal.", workspaceID: workspaceID, sessionID: reservation.sessionID)
        } catch {
            orchestrator.cancelReservedWorkspaceTerminalLaunch(reservation)
            throw error
        }
        finishReservedWorkspaceTerminalLaunchInBackground(reservation)
        return response
    }

    /// Starts an arbitrary command in a workspace-owned terminal. This is intentionally distinct from
    /// `spawnAgentSession`: the latter is a CLI/MCP contract that rejects unrecognized commands, whereas
    /// Editor's Start Agent dialog accepts the command the user supplies and waits for ordinary foreground
    /// detection to decide whether it becomes an addressable coding agent.
    private func handleStartWorkspaceCommandSessionRequest(_ request: SpacesDeviceStartWorkspaceCommandSessionRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        guard !request.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return SpacesDeviceAPIResponse(ok: false, message: "command is required.", errorCode: .invalidArgument)
        }
        let session = try context.orchestrator().createWorkspaceTerminalSession(
            workspaceID: request.workspaceID, title: nil, command: request.command)
        return try refreshedMutationResponse(
            context: context, message: "Started workspace command session.", workspaceID: request.workspaceID, sessionID: session.id,
            launchedTerminalSession: try launchedTerminalSessionSummary(session, workspaceID: request.workspaceID))
    }

    /// Replaces a shell lost without an exit; the orchestrator decides whether the session qualifies and
    /// makes a repeat request answer with the replacement the first one launched.
    private func handleResumeLostShellRequest(_ request: SpacesDeviceResumeLostShellRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let resumption = try context.orchestrator().resumeLostShell(sessionID: request.sessionID)
        return try refreshedMutationResponse(
            context: context, message: "Resumed lost shell.", workspaceID: resumption.workspaceID, sessionID: resumption.sessionID,
            replacedSessionID: resumption.replacedSessionID)
    }

    /// The sidebar's explicit Stop on a runtime target. The decision itself (automation run, coding agent,
    /// ad hoc terminal) belongs to `WorkspaceOrchestrator.stopWorkspaceTerminalSession`, which the profile
    /// socket's `spaces terminal stop` drives too; this handler only supplies the daemon's dependencies and
    /// phrases the outcome for the Device API. A missing dependency is the daemon's own defect, so it keeps
    /// its `internalError` classification rather than reaching the generic failure mapping.
    private func handleStopWorkspaceTerminalRequest(_ request: SpacesDeviceWorkspaceTerminalRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let workspaceID = request.workspaceID
        let outcome: WorkspaceTerminalStopOutcome
        do {
            outcome = try context.orchestrator().stopWorkspaceTerminalSession(
                workspaceID: workspaceID, sessionID: request.sessionID, automationOperations: automationOperations,
                killAgentSession: agentSessionKiller)
        } catch WorkspaceTerminalStopUnavailable.automations {
            return SpacesDeviceAPIResponse(ok: false, message: "Automations are unavailable on this daemon.", errorCode: .internalError)
        } catch WorkspaceTerminalStopUnavailable.agentStop {
            return SpacesDeviceAPIResponse(ok: false, message: "Agent stop is unavailable on this daemon.", errorCode: .internalError)
        }
        switch outcome {
        case .canceledAutomationRun:
            return try refreshedMutationResponse(context: context, message: "Canceled automation run.", workspaceID: workspaceID)
        case .stopped: return try refreshedMutationResponse(context: context, message: "Stopped workspace terminal.", workspaceID: workspaceID)
        case .alreadyStopped:
            return try refreshedMutationResponse(context: context, message: "Workspace terminal was already stopped.", workspaceID: workspaceID)
        }
    }

    /// Serves the close of the pane that owned an ad hoc terminal: the daemon decides whether the
    /// terminal is idle at a bare prompt and only then stops it (see
    /// `stopAdHocBuiltInTerminalSessionIfForegroundIsBareShell`). Both outcomes are a success (keeping a
    /// busy terminal is the point of the request, not a failure of it), so the response reports which one
    /// happened rather than an error code.
    private func handleStopWorkspaceTerminalIfBareShellRequest(_ request: SpacesDeviceWorkspaceTerminalRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let workspaceID = request.workspaceID
        let terminated = try context.orchestrator().stopAdHocBuiltInTerminalSessionIfForegroundIsBareShell(
            workspaceID: workspaceID, sessionID: request.sessionID)
        return try refreshedMutationResponse(
            context: context, message: terminated ? "Stopped workspace terminal." : "Kept workspace terminal.", workspaceID: workspaceID,
            terminatedTerminalSession: terminated)
    }

    private func handleRenameTerminalSessionRequest(_ request: SpacesDeviceTerminalSessionRenameRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let workspaceID = request.workspaceID
        let sessionID = request.sessionID
        // An empty title clears the rename, restoring the generated name (see
        // `SpacesDeviceTerminalSessionRenameRequest.title`).
        let title = normalizedString(request.title)
        guard try context.orchestrator().renameAdHocBuiltInTerminalSession(workspaceID: workspaceID, sessionID: sessionID, title: title ?? "") else {
            return SpacesDeviceAPIResponse(
                ok: false, message: "Terminal session '\(sessionID)' is not a renamable workspace terminal.", errorCode: .invalidArgument)
        }
        return try refreshedMutationResponse(
            context: context, message: title == nil ? "Cleared terminal session name." : "Renamed terminal session.", workspaceID: workspaceID,
            sessionID: sessionID)
    }

    private func handleRunWorkspaceProcessRequest(_ request: SpacesDeviceRunWorkspaceProcessRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let workspaceID = request.workspaceID
        let processKey = request.processKey
        let orchestrator = try context.orchestrator()
        let record =
            if let processTemplateID = normalizedString(request.processTemplateID) {
                try orchestrator.runConfiguredProcess(workspaceID: workspaceID, processTemplateID: processTemplateID, processKey: processKey)
            } else { try orchestrator.runConfiguredProcess(workspaceID: workspaceID, processKey: processKey) }
        return try refreshedMutationResponse(
            context: context, message: "Ran process '\(processKey)'.", workspaceID: workspaceID,
            sessionID: normalizedString(record.terminalTrackingID))
    }

    private func handleStopWorkspaceProcessRequest(_ request: SpacesDeviceWorkspaceProcessMutationRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let workspaceID = request.workspaceID
        let processID = try resolvedRunningProcessID(request: request, store: context.store())
        try context.orchestrator().stopWorkspaceProcess(workspaceID: workspaceID, processID: processID)
        return try refreshedMutationResponse(context: context, message: "Stopped process.", workspaceID: workspaceID)
    }

    private func handleRestartWorkspaceProcessRequest(_ request: SpacesDeviceWorkspaceProcessMutationRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let workspaceID = request.workspaceID
        let processID = try resolvedRunningProcessID(request: request, store: context.store())
        try context.orchestrator().restartWorkspaceProcess(workspaceID: workspaceID, processID: processID)
        return try refreshedMutationResponse(context: context, message: "Restarted process.", workspaceID: workspaceID)
    }

    private func handleStopCodingAgentRequest(_ request: SpacesDeviceCodingAgentMutationRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let workspaceID = request.workspaceID
        guard let agentID = normalizedString(request.agentID) else {
            return SpacesDeviceAPIResponse(ok: false, message: "Missing coding agent ID.", errorCode: .invalidArgument)
        }
        try context.orchestrator().stopCodingAgent(workspaceID: workspaceID, agentID: agentID)
        return try refreshedMutationResponse(context: context, message: "Stopped coding agent.", workspaceID: workspaceID)
    }

    /// Renames a coding-agent row, whose name is stored on its session. An empty title clears the rename,
    /// restoring the name the agent reports for itself (see `SpacesDeviceAgentSessionRenameRequest.title`);
    /// an id that names no agent session in the workspace throws from the orchestrator and is reported as a
    /// failure.
    private func handleRenameAgentSessionRequest(_ request: SpacesDeviceAgentSessionRenameRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let workspaceID = request.workspaceID
        guard let agentID = normalizedString(request.agentID) else {
            return SpacesDeviceAPIResponse(ok: false, message: "Missing coding agent ID.", errorCode: .invalidArgument)
        }
        let title = normalizedString(request.title)
        try context.orchestrator().renameAgentSession(workspaceID: workspaceID, agentID: agentID, title: title ?? "")
        return try refreshedMutationResponse(
            context: context, message: title == nil ? "Cleared coding agent name." : "Renamed coding agent.", workspaceID: workspaceID)
    }

    private func handlePinAgentSessionRequest(_ request: SpacesDevicePinAgentSessionRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        guard let agentID = normalizedString(request.agentID) else {
            return SpacesDeviceAPIResponse(ok: false, message: "Missing coding agent ID.", errorCode: .invalidArgument)
        }
        try context.orchestrator().pinAgentSession(workspaceID: request.workspaceID, agentID: agentID, name: request.name)
        return try refreshedMutationResponse(context: context, message: "Pinned coding agent.", workspaceID: request.workspaceID)
    }

    private func handleUnpinThreadRequest(_ request: SpacesDevicePinnedThreadRequest, context: RequestContext) throws -> SpacesDeviceAPIResponse {
        try context.orchestrator().unpinThread(workspaceID: request.workspaceID, pinID: request.pinID)
        return try refreshedMutationResponse(context: context, message: "Unpinned thread.", workspaceID: request.workspaceID)
    }

    private func handleRenamePinnedThreadRequest(_ request: SpacesDeviceRenamePinnedThreadRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        try context.orchestrator().renamePinnedThread(workspaceID: request.workspaceID, pinID: request.pinID, name: request.name)
        return try refreshedMutationResponse(context: context, message: "Renamed pinned thread.", workspaceID: request.workspaceID)
    }

    /// Resumes a pinned thread in a new terminal, answering like a started command session so the client
    /// can open the pane at once. A pin that is already running answers with its attached terminal and no
    /// launched session, since nothing was launched.
    private func handleResumePinnedThreadRequest(_ request: SpacesDevicePinnedThreadRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let resumption = try context.orchestrator().resumePinnedThread(workspaceID: request.workspaceID, pinID: request.pinID)
        return try refreshedMutationResponse(
            context: context, message: "Resumed pinned thread.", workspaceID: request.workspaceID, sessionID: resumption.sessionID,
            launchedTerminalSession: try resumption.launchedSession.map { try launchedTerminalSessionSummary($0, workspaceID: request.workspaceID) })
    }

    /// The alert mutations decide against a freshly built overview, hidden workspaces included, so what a
    /// client last saw never decides what is dismissed or cleared.
    private func handleDismissAlertsRequest(_ request: SpacesDeviceDismissAlertsRequest, context: RequestContext) throws -> SpacesDeviceAPIResponse {
        try context.orchestrator().dismissAlerts(keys: request.keys, in: try loadOverview(store: context.store()))
        return try refreshedMutationResponse(context: context, message: "Dismissed alerts.")
    }

    /// The caller is the phone whose pairing record authorization just matched, so the registration lands on
    /// that record and on no other. Only the iOS app registers: a Mac pairing has no APNs token to push to.
    private func handleRegisterPushNotificationsRequest(_ request: SpacesDeviceRegisterPushNotificationsRequest, clientApp: SpacesDeviceClientApp?)
        throws -> SpacesDeviceAPIResponse
    {
        guard let clientApp, clientApp.bundleID == SpacesDeviceFirstPartyPolicy.iosBundleID else {
            return SpacesDeviceAPIResponse(
                ok: false, message: "Only a paired phone can register for push notifications.", errorCode: .invalidArgument)
        }
        let capability = request.capability.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !capability.isEmpty else { return SpacesDeviceAPIResponse(ok: false, message: "Missing push capability.", errorCode: .invalidArgument) }
        try pairingStore.setPushRegistration(
            SpacesDevicePushRegistration(capability: capability, notifyBlocked: request.notifyBlocked, notifyFinished: request.notifyFinished),
            forInstallationID: clientApp.installationID)
        pushNotifier.registrationsChanged()
        return SpacesDeviceAPIResponse(ok: true, message: "Registered push notifications.")
    }

    private func handleUnregisterPushNotificationsRequest(clientApp: SpacesDeviceClientApp?) throws -> SpacesDeviceAPIResponse {
        guard let clientApp, clientApp.bundleID == SpacesDeviceFirstPartyPolicy.iosBundleID else {
            return SpacesDeviceAPIResponse(ok: false, message: "Only a paired phone has push notifications.", errorCode: .invalidArgument)
        }
        if let cleared = try pairingStore.clearPushRegistration(forInstallationID: clientApp.installationID, matchingCapability: nil) {
            pushNotifier.unregister(installationID: clientApp.installationID, capability: cleared.capability)
        }
        return SpacesDeviceAPIResponse(ok: true, message: "Unregistered push notifications.")
    }

    /// Tells the relay to drop this daemon's counts for each phone in `registrations`, which a revoke or reset
    /// has just removed from the pairing store.
    func unregisterPushNotifications(for registrations: [String: SpacesDevicePushRegistration]) {
        for (installationID, registration) in registrations {
            pushNotifier.unregister(installationID: installationID, capability: registration.capability)
        }
    }

    /// The registrations to unregister once `installationID` (or, with nil, every pairing) is removed. Read before
    /// the removal because the record that holds the capability goes with it.
    func pushRegistrationsToUnregister(installationID: String?) -> [String: SpacesDevicePushRegistration] {
        guard let all = try? pairingStore.pushRegistrations() else { return [:] }
        guard let installationID else { return all }
        return all.filter { $0.key == installationID }
    }

    private func handleVisitTerminalSessionRequest(_ request: SpacesDeviceVisitTerminalSessionRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        guard let sessionID = normalizedString(request.sessionID) else {
            return SpacesDeviceAPIResponse(ok: false, message: "Missing session ID.", errorCode: .invalidArgument)
        }
        try context.orchestrator().visitTerminalSession(
            sessionID: sessionID, focusedForSeconds: request.focusedForSeconds, keys: request.keys, in: try loadOverview(store: context.store()))
        return try refreshedMutationResponse(context: context, message: "Recorded visit.", sessionID: sessionID)
    }

    private func handleSetComeBackLaterRequest(_ request: SpacesDeviceSetComeBackLaterRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        guard let rowID = normalizedString(request.rowID) else {
            return SpacesDeviceAPIResponse(ok: false, message: "Missing row ID.", errorCode: .invalidArgument)
        }
        try context.orchestrator().setComeBackLater(
            rowKind: request.rowKind, rowID: rowID, isOn: request.isOn, in: try loadOverview(store: context.store()))
        return try refreshedMutationResponse(context: context, message: request.isOn ? "Flagged to come back later." : "Cleared the flag.")
    }

    /// Answers a search from the daemon's index, then adds what only this device's own state knows about
    /// each hit (the workspace a resume opens in, whether it is running or pinned, whether its folder is
    /// gone). The index knows nothing of workspaces, so the enrichment is computed per request from one
    /// read of the store rather than being stored in the index, where it would go stale.
    private func handleSearchAgentSessionsRequest(_ request: SpacesDeviceAgentSessionSearchRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        guard let agentSessionSearchOperations else {
            return SpacesDeviceAPIResponse(ok: false, message: "Session search is unavailable on this daemon.", errorCode: .internalError)
        }
        guard request.page >= 0 else { throw Self.invalidArgumentError("A search page cannot be negative.") }
        let orchestrator = try context.orchestrator()
        let folders = try request.projectID.map { projectID in
            // A project this device does not have matches nothing; `availableProjects` lets the client drop it.
            try orchestrator.agentSessionFolderFilter(forProjectID: projectID) ?? AgentSessionFolderFilter(includedFolders: [])
        }
        let projects = try context.store().projects()
        let availableProjects = (projects.filter { $0.kind != .home } + projects.filter { $0.kind == .home }).map {
            SpacesDeviceAgentSessionProject(id: $0.id, name: $0.name, isHome: $0.kind == .home)
        }
        let snapshot = try agentSessionSearchOperations.search(request.query, request.page, Set(request.agents ?? []), folders)
        let found = snapshot.page.results
        let contexts = try orchestrator.agentSessionContexts(
            for: found.map { AgentSessionReference(agent: $0.agent, sessionKey: $0.sessionKey, workingDirectory: $0.workingDirectory) })
        // The folder filter is exact except for pathological overlapping project roots; keeping only hits
        // that open in the requested project guarantees every row shown under a project opens in it. A page
        // may come back short, which is fine: offsets count index pages, so nothing repeats or is skipped.
        let matching = zip(found, contexts).filter { request.projectID == nil || $1.destination.projectID == request.projectID }
        let hits = matching.map { result, sessionContext in
            SpacesDeviceAgentSessionHit(
                agent: result.agent, sessionKey: result.sessionKey, title: result.title, workingDirectory: result.workingDirectory,
                lastActive: TerminalSessionTimestamp.fractionalString(from: result.lastActive), sizeBytes: result.sizeBytes, excerpt: result.excerpt,
                workspace: SpacesDeviceAgentSessionWorkspace(
                    projectID: sessionContext.destination.projectID, projectName: sessionContext.destination.projectName,
                    workspaceID: sessionContext.destination.workspaceID, workspaceName: sessionContext.destination.workspaceName),
                runningTerminalSessionID: sessionContext.runningTerminalSessionID, pinnedName: sessionContext.pinnedName,
                resumability: sessionContext.cannotResume(agent: result.agent) ? .folderMissing : .resumable)
        }
        let progress = snapshot.progress
        return SpacesDeviceAPIResponse(
            ok: true, message: "Searched agent sessions.",
            result: .agentSessionSearch(
                SpacesDeviceAgentSessionSearchResult(
                    results: hits, hasMore: snapshot.page.hasMore, availableAgents: snapshot.availableAgents, availableProjects: availableProjects,
                    progress: SpacesDeviceAgentSessionIndexProgress(
                        indexedSessions: progress.processed, totalSessions: progress.total, isBuilding: snapshot.isBuilding,
                        isRefreshing: progress.isRefreshing))))
    }

    /// Resumes a conversation from an agent's store, answering like `resumePinnedThread`: a conversation
    /// already running answers with its terminal and no launched session.
    private func handleResumeAgentSessionRequest(_ request: SpacesDeviceResumeAgentSessionRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let sessionKey = request.sessionKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sessionKey.isEmpty else { throw Self.invalidArgumentError("A session id is required.") }
        let orchestrator = try context.orchestrator()
        let resumption = try orchestrator.resumeAgentSession(
            AgentSessionReference(agent: request.agent, sessionKey: sessionKey, workingDirectory: request.workingDirectory))
        return try refreshedMutationResponse(
            context: context, message: "Resumed agent session.", workspaceID: resumption.workspaceID, sessionID: resumption.sessionID,
            launchedTerminalSession: try resumption.launchedSession.map {
                try launchedTerminalSessionSummary($0, workspaceID: resumption.workspaceID)
            })
    }

    private func handleListSavedPromptsRequest(context: RequestContext) throws -> SpacesDeviceAPIResponse {
        savedPromptsResponse(try context.store().savedPromptLibrary(), message: "Listed saved prompts.")
    }

    private func handleCreateSavedPromptRequest(_ request: SpacesDeviceSavedPromptFields, context: RequestContext) throws -> SpacesDeviceAPIResponse {
        if let rejection = savedPromptRejection(title: request.title, text: request.text) { return rejection }
        let store = try context.store()
        let created = try store.createSavedPrompt(
            title: request.title.trimmingCharacters(in: .whitespacesAndNewlines), text: request.text,
            at: TerminalSessionTimestamp.fractionalString(from: Date()))
        let library = try store.savedPromptLibrary()
        return savedPromptsResponse(
            SpacesDeviceSavedPromptsResult(prompts: library.prompts, revision: library.revision, createdPromptID: created.id),
            message: "Saved the prompt.")
    }

    private func handleUpdateSavedPromptRequest(_ request: SpacesDeviceSavedPromptUpdateRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        if let rejection = savedPromptRejection(title: request.title, text: request.text) { return rejection }
        let store = try context.store()
        guard
            try store.updateSavedPrompt(
                id: request.id, title: request.title.trimmingCharacters(in: .whitespacesAndNewlines), text: request.text,
                at: TerminalSessionTimestamp.fractionalString(from: Date()))
        else { return missingSavedPromptResponse }
        return savedPromptsResponse(try store.savedPromptLibrary(), message: "Updated the prompt.")
    }

    private func handleDeleteSavedPromptRequest(_ request: SpacesDeviceSavedPromptReference, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let store = try context.store()
        guard try store.deleteSavedPrompt(id: request.id) else { return missingSavedPromptResponse }
        return savedPromptsResponse(try store.savedPromptLibrary(), message: "Deleted the prompt.")
    }

    private func handleRecordSavedPromptUseRequest(_ request: SpacesDeviceSavedPromptReference, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let store = try context.store()
        guard try store.recordSavedPromptUse(id: request.id, at: TerminalSessionTimestamp.fractionalString(from: Date())) else {
            return missingSavedPromptResponse
        }
        return savedPromptsResponse(try store.savedPromptLibrary(), message: "Recorded the prompt use.")
    }

    private var missingSavedPromptResponse: SpacesDeviceAPIResponse {
        SpacesDeviceAPIResponse(ok: false, message: "That prompt no longer exists.", errorCode: .notFound)
    }

    private func savedPromptsResponse(_ library: SpacesDeviceSavedPromptsResult, message: String) -> SpacesDeviceAPIResponse {
        SpacesDeviceAPIResponse(ok: true, message: message, result: .savedPrompts(library))
    }

    /// The title is required once trimmed, the text must not be blank, and the text is capped so one list
    /// fetch stays bounded. The text itself is stored exactly as typed.
    private func savedPromptRejection(title: String, text: String) -> SpacesDeviceAPIResponse? {
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return SpacesDeviceAPIResponse(ok: false, message: "A prompt needs a title.", errorCode: .invalidArgument)
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return SpacesDeviceAPIResponse(ok: false, message: "A prompt needs some text.", errorCode: .invalidArgument)
        }
        if text.utf8.count > SpacesDeviceSavedPrompt.maximumTextBytes {
            return SpacesDeviceAPIResponse(ok: false, message: SpacesDeviceSavedPrompt.tooLongMessage, errorCode: .invalidArgument)
        }
        return nil
    }

    /// Spawns a coding-agent terminal session on the daemon host. Runs the same command gate as the
    /// local `spaces agent spawn` — the command must launch a supported coding agent (see `CodingAgent`).
    /// Hooks are not required. Unlike the local path there is no cwd to infer the workspace
    /// from, so `workspaceID` is required. Returns the created session id (as a mutation).
    ///
    /// Remote spawn readiness is detection-based, matching the local path: the client polls the device
    /// overview's terminal session summary for `foregroundDetectedAgentKind`, which the overview builder
    /// populates from the session's live runtime state. That field reports a detected kind before the
    /// session's first hook signal, when no agent-orchestration row exists yet, so `listAgentSessions`
    /// (which enumerates only signaled agent rows) cannot serve remote readiness.
    private func handleSpawnAgentSessionRequest(_ request: SpacesDeviceSpawnAgentSessionRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        guard let workspaceID = normalizedString(request.workspaceID) else {
            return SpacesDeviceAPIResponse(ok: false, message: "workspaceID is required.", errorCode: .invalidArgument)
        }
        guard let command = normalizedString(request.command) else {
            return SpacesDeviceAPIResponse(ok: false, message: "command is required.", errorCode: .invalidArgument)
        }
        do { _ = try AgentSpawnCommandGate.resolveSpawnableAgent(command: command) } catch let error as AgentSpawnCommandGate.GateError {
            return SpacesDeviceAPIResponse(
                ok: false, message: error.errorDescription ?? "Agent spawn command is not supported.", errorCode: .invalidArgument)
        }
        let session = try context.orchestrator().createWorkspaceAgentSession(
            workspaceID: workspaceID, command: command, title: normalizedString(request.title),
            automationRunID: normalizedString(request.automationRunID))
        return try refreshedMutationResponse(context: context, message: "Started agent session.", workspaceID: workspaceID, sessionID: session.id)
    }

    private func handleListAgentSessionsRequest(_ request: SpacesDeviceListAgentSessionsRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let rows = try context.orchestrator().agentSessionRows(
            workspaceID: normalizedString(request.workspaceID), sessionID: normalizedString(request.sessionID))
        return SpacesDeviceAPIResponse(
            ok: true, message: "Listed agent sessions.", result: .agentSessions(.init(rows: rows.map(Self.deviceAgentSessionRow))))
    }

    private func handleWriteAgentBriefRequest(_ request: SpacesDeviceWriteAgentBriefRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        guard let sessionID = normalizedString(request.sessionID) else {
            return SpacesDeviceAPIResponse(ok: false, message: "sessionID is required.", errorCode: .invalidArgument)
        }
        let row = try context.orchestrator().writeAgentBrief(terminalSessionID: sessionID, markdown: request.markdown)
        return SpacesDeviceAPIResponse(
            ok: true, message: WorkspaceOrchestrator.agentBriefWriteMessage(markdown: request.markdown),
            result: .agentSessions(.init(rows: [Self.deviceAgentSessionRow(row)])))
    }

    private func handleReadAgentBriefRequest(_ request: SpacesDeviceAgentBriefRequest, context: RequestContext) throws -> SpacesDeviceAPIResponse {
        guard let sessionID = normalizedString(request.sessionID) else {
            return SpacesDeviceAPIResponse(ok: false, message: "sessionID is required.", errorCode: .invalidArgument)
        }
        let brief = try context.orchestrator().readAgentBrief(terminalSessionID: sessionID)
        return SpacesDeviceAPIResponse(
            ok: true, message: "Read agent brief.",
            result: .agentBrief(SpacesDeviceAgentBriefResult(sessionID: brief.sessionID, brief: brief.brief, updatedAt: brief.updatedAt)))
    }

    private func handleClearAgentBriefRequest(_ request: SpacesDeviceAgentBriefRequest, context: RequestContext) throws -> SpacesDeviceAPIResponse {
        guard let sessionID = normalizedString(request.sessionID) else {
            return SpacesDeviceAPIResponse(ok: false, message: "sessionID is required.", errorCode: .invalidArgument)
        }
        let row = try context.orchestrator().clearAgentBrief(terminalSessionID: sessionID)
        return SpacesDeviceAPIResponse(
            ok: true, message: WorkspaceOrchestrator.agentBriefClearedMessage, result: .agentSessions(.init(rows: [Self.deviceAgentSessionRow(row)])))
    }

    /// Terminates a coding-agent terminal session on the daemon host by session id. This is the remote
    /// counterpart of the local `.agentKill` terminate branch (`killProfileAgentSession`): once the CLI
    /// has confirmed there is no agent row to `stopCodingAgent`, this tears down the raw session. The
    /// orchestrator's `terminateSpawnedAgentTerminalSession(sessionID:)` resolves the session's owning
    /// workspace itself (a spawned agent session is a workspace-owned built-in terminal), so no
    /// `workspaceID` is required — that is exactly what a pre-signal remote kill cannot supply. A session
    /// that is not a tracked built-in terminal is a loud error, not a silent no-op.
    /// Kills a coding-agent session by its child terminal session id. Delegates to the injected
    /// `agentSessionKiller`, which runs the daemon's notify-then-stop `killAgentSession` flow (a
    /// hook-signaled child's subscribers are told it exited before the row is deleted; a not-yet-signaled
    /// `.agent`-kind session is terminated). A false return means the id names no agent session — the same
    /// loud error the local `.agentKill` path raises. A nil killer means the daemon never wired the flow,
    /// so the endpoint is unavailable.
    private func handleKillAgentSessionRequest(_ request: SpacesDeviceKillAgentSessionRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        guard let sessionID = normalizedString(request.sessionID) else {
            return SpacesDeviceAPIResponse(ok: false, message: "sessionID is required.", errorCode: .invalidArgument)
        }
        guard let agentSessionKiller else {
            return SpacesDeviceAPIResponse(ok: false, message: "Agent kill is unavailable on this daemon.", errorCode: .internalError)
        }
        guard try agentSessionKiller(sessionID) else {
            return SpacesDeviceAPIResponse(ok: false, message: "No agent session for terminal \(sessionID).", errorCode: .invalidArgument)
        }
        return try refreshedMutationResponse(context: context, message: "Killed agent session \(sessionID).")
    }

    // MARK: - Automations

    /// The remote counterparts of the profile-socket automation commands. Each routes through the injected
    /// `automationOperations` (the daemon's one live scheduler), so a create/trigger/cancel over the Device
    /// API drives the exact scheduler state a local profile command would. Validation and next-fire-time
    /// recomputation happen inside the shared `AutomationService`, not here.
    private func handleCreateAutomationRequest(_ payload: TerminalServiceAutomationFields) throws -> SpacesDeviceAPIResponse {
        guard let automationOperations else { return automationsUnavailableResponse() }
        let draft = try automationDraft(from: payload)
        let automation = try automationOperations.create(draft)
        return automationsResponse([automation], message: "Created automation.")
    }

    private func handleUpdateAutomationRequest(_ payload: TerminalServiceAutomationUpdatePayload) throws -> SpacesDeviceAPIResponse {
        guard let automationOperations else { return automationsUnavailableResponse() }
        let draft = try automationDraft(from: payload.fields)
        let automation = try automationOperations.update(payload.id, draft)
        return automationsResponse([automation], message: "Updated automation.")
    }

    private func handleSetAutomationNextRunRequest(_ payload: TerminalServiceAutomationNextRunPayload) throws -> SpacesDeviceAPIResponse {
        guard let automationOperations else { return automationsUnavailableResponse() }
        let automation = try automationOperations.setNextRun(payload.id, payload.nextRunTime)
        return automationsResponse([automation], message: "Scheduled next automation run.")
    }

    private func handleDeleteAutomationRequest(_ payload: SpacesDeviceAutomationReference) throws -> SpacesDeviceAPIResponse {
        guard let automationOperations else { return automationsUnavailableResponse() }
        try automationOperations.delete(payload.id)
        return automationsResponse([], message: "Deleted automation.")
    }

    private func handleListAutomationsRequest() throws -> SpacesDeviceAPIResponse {
        guard let automationOperations else { return automationsUnavailableResponse() }
        return automationsResponse(try automationOperations.list(), message: "Listed automations.")
    }

    private func handleListAutomationRunsRequest(_ payload: TerminalServiceAutomationRunsListPayload, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        guard let automationOperations else { return automationsUnavailableResponse() }
        let runs = try automationOperations.runs(normalizedString(payload.automationID))
        return try automationRunsResponse(runs, context: context, message: "Listed automation runs.")
    }

    private func handleTriggerAutomationRequest(_ payload: SpacesDeviceAutomationReference, context: RequestContext) throws -> SpacesDeviceAPIResponse
    {
        guard let automationOperations else { return automationsUnavailableResponse() }
        let run = try automationOperations.trigger(payload.id)
        return try automationRunsResponse([run], context: context, message: "Triggered automation.")
    }

    private func handleCancelAutomationRunRequest(_ payload: SpacesDeviceAutomationRunReference, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        guard let automationOperations else { return automationsUnavailableResponse() }
        let run = try automationOperations.cancelRun(payload.runID)
        return try automationRunsResponse([run], context: context, message: "Canceled automation run.")
    }

    private func handleEndAutomationAgentsRequest(_ payload: SpacesDeviceAutomationRunReference, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        guard let automationOperations else { return automationsUnavailableResponse() }
        let run = try automationOperations.endAgents(payload.runID)
        return try automationRunsResponse([run], context: context, message: "Ended automation run agents.")
    }

    // MARK: - Session restore

    /// Relaunches the outstanding restorable record and clears it.
    ///
    /// Each row relaunches through `createWorkspaceAgentSession`, the same path a spawn takes, with the
    /// captured command rewritten to resume the agent's own conversation when it reported one. That path
    /// starts a session in a stopped workspace and marks the workspace running itself, so restoring never
    /// starts a workspace on its own terms. The answered generation is cleared afterwards whatever the
    /// relaunches did: the offer has been answered, and a second attempt would spawn duplicates of whatever
    /// did come back. Only that generation, because a quit parking its agents over the profile socket can
    /// write a newer record while the relaunches run, and that record is a different offer nobody has seen.
    /// The one thing that leaves the generation outstanding is a refusal taken before any row is touched,
    /// which answers nothing (see `restoredAttributedSessions(records:)`).
    ///
    /// The relaunched session records the captured command rather than the resume command it runs, so an
    /// agent restored twice resumes its newest conversation from the original command instead of carrying
    /// the previous restore's selector as well.
    ///
    /// Each relaunch lands in the directory the agent was working in. An agent an agent automation started
    /// comes back as a run of that automation rather than as a standalone conversation, through the
    /// automation scheduler.
    private func handleRestoreSessionsRequest(_ payload: SpacesDeviceRestorableSessionsRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let store = try context.store()
        let records = try store.restorableSessions()
        if let rejection = Self.restorableGenerationRejection(records: records, requestedGeneration: payload.generation) { return rejection }
        let orchestrator = try context.orchestrator()
        // Attributed rows relaunch first, and before any other row is touched, because their whole batch is
        // refused when the automation scheduler cannot be reached (see `restoredAttributedSessions`).
        let attributed = try restoredAttributedSessions(records: records)
        var newSessionIDsByCapturedSessionID: [String: String] = [:]
        // Named per row rather than collapsed into the message: a client shows the user which agents are
        // not coming back, and "the workspace is gone" is only actionable when it says which agent it was.
        // The row is named by session id, so the client reports it under the label it listed it under.
        var failures: [SpacesDeviceRestoredSessionFailure] = []
        for record in records {
            // A row the scheduler answered for takes its answer; every other row is an agent nobody but the
            // user started, and comes back as the standalone session it was.
            let outcome =
                attributed[record.sessionID]
                ?? Result {
                    try orchestrator.createWorkspaceAgentSession(
                        workspaceID: record.workspaceID, command: Self.restoreCommand(for: record), title: record.title,
                        recordedLaunchCommand: record.launchCommand, workingDirectory: record.workingDirectory,
                        resumedAgentSessionKey: CodingAgent.resumableSessionKey(
                            launchCommand: record.launchCommand, sessionKey: record.agentSessionKey))
                }
            switch outcome {
            case .success(let session): newSessionIDsByCapturedSessionID[record.sessionID] = session.id
            case .failure(let error):
                failures.append(
                    SpacesDeviceRestoredSessionFailure(
                        sessionID: record.sessionID, title: record.title, message: Self.failureResponse(for: error).message))
            }
        }
        try store.clearRestorableSessions(generation: payload.generation)
        let message =
            failures.isEmpty
            ? "Restored \(newSessionIDsByCapturedSessionID.count) coding agent session(s)."
            : "Restored \(newSessionIDsByCapturedSessionID.count) of \(records.count) coding agent session(s): "
                + failures.map(\.message).joined(separator: "; ")
        return SpacesDeviceAPIResponse(
            ok: true, message: message,
            result: .restoredSessions(.init(newSessionIDsByCapturedSessionID: newSessionIDsByCapturedSessionID, failures: failures)))
    }

    /// Relaunches every attributed row of the answer as a run of its automation, in one call to this
    /// daemon's automation scheduler, and reports each row's outcome by captured session id.
    ///
    /// One call rather than one per row because the gate on an automation's own live work is taken once per
    /// automation for the whole answer: one offer can hold several rows of one automation, and relaunching
    /// row by row would let the first row's own restore run refuse every row behind it.
    ///
    /// Refuses the WHOLE request, rather than failing its attributed rows, when the scheduler cannot be
    /// reached. A daemon publishes its scheduler only once startup missed-run reconciliation has finished,
    /// while the Device API is already answering requests, so an answer landing in that window would fail
    /// every attributed row and still clear the generation, losing those agents for good. A refusal leaves
    /// the offer outstanding: the client shows the error and the user answers it again.
    private func restoredAttributedSessions(records: [RestorableSessionRecord]) throws -> AttributedAgentRestoreOutcomes {
        let attributed = records.filter { $0.automationID != nil }
        guard !attributed.isEmpty else { return [:] }
        guard let automationOperations else { throw Self.invalidArgumentError("Automations are unavailable on this daemon.") }
        return try automationOperations.restoreAttributedAgents(attributed.map { ($0, Self.restoreCommand(for: $0)) })
    }

    /// The command a captured row relaunches with: the recorded command rewritten to resume the agent's own
    /// conversation when it reported one.
    private static func restoreCommand(for record: RestorableSessionRecord) -> String {
        CodingAgent.resumeCommand(launchCommand: record.launchCommand, sessionKey: record.agentSessionKey)
    }

    /// Discards the outstanding restorable record. The other answer to the same offer, and the reason the
    /// record has a lifetime at all: a user who skips is saying those agents should stay gone.
    private func handleDiscardRestorableSessionsRequest(_ payload: SpacesDeviceRestorableSessionsRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let store = try context.store()
        let records = try store.restorableSessions()
        if let rejection = Self.restorableGenerationRejection(records: records, requestedGeneration: payload.generation) { return rejection }
        try store.discardRestorableSessions(generation: payload.generation)
        return try refreshedMutationResponse(context: context, message: "Discarded \(records.count) restorable coding agent session(s).")
    }

    /// Refuses an answer that names a record this device no longer holds. A client can be looking at an
    /// offer the daemon already replaced (a second unclean exit) or at one another client just answered,
    /// and acting on either would restore or discard a set the user never saw.
    private static func restorableGenerationRejection(records: [RestorableSessionRecord], requestedGeneration: String) -> SpacesDeviceAPIResponse? {
        // `.conflict` rather than `.invalidArgument` in both refusals: the request is well formed and the
        // client's view of the record is what is stale, which is the distinction a client needs to tell
        // "this offer has been replaced, show the current one" from "the answer did not land, try again".
        guard let generation = records.first?.generation else {
            return SpacesDeviceAPIResponse(ok: false, message: "This device has no sessions to restore.", errorCode: .conflict)
        }
        guard generation == requestedGeneration else {
            return SpacesDeviceAPIResponse(
                ok: false, message: "These sessions have been replaced by a newer record; reload and answer that one.", errorCode: .conflict)
        }
        return nil
    }

    private func automationsUnavailableResponse() -> SpacesDeviceAPIResponse {
        SpacesDeviceAPIResponse(ok: false, message: "Automations are unavailable on this daemon.", errorCode: .internalError)
    }

    private static func invalidArgumentError(_ message: String) -> NSError {
        NSError(domain: "SpacesDeviceAPIServer", code: 400, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func automationsResponse(_ automations: [Automation], message: String) -> SpacesDeviceAPIResponse {
        SpacesDeviceAPIResponse(ok: true, message: message, result: .automations(.init(rows: automations.map(TerminalServiceAutomationSummary.init))))
    }

    private func automationRunsResponse(_ runs: [AutomationRun], context: RequestContext, message: String) throws -> SpacesDeviceAPIResponse {
        SpacesDeviceAPIResponse(
            ok: true, message: message, result: .automationRuns(.init(rows: try automationRunSummaries(runs, store: context.store()))))
    }

    private func automationDraft(from fields: TerminalServiceAutomationFields) throws -> AutomationDraft {
        guard let triggerKind = AutomationTriggerKind(rawValue: fields.triggerKind) else {
            throw Self.invalidArgumentError("Unsupported automation trigger kind '\(fields.triggerKind)'.")
        }
        guard let kind = AutomationKind(rawValue: fields.kind) else {
            throw Self.invalidArgumentError("Unsupported automation kind '\(fields.kind)'.")
        }
        guard let concurrencyPolicy = AutomationConcurrencyPolicy(rawValue: fields.concurrencyPolicy) else {
            throw Self.invalidArgumentError("Unsupported automation concurrency policy '\(fields.concurrencyPolicy)'.")
        }
        guard let missedRunPolicy = AutomationMissedRunPolicy(rawValue: fields.missedRunPolicy) else {
            throw Self.invalidArgumentError("Unsupported automation missed-run policy '\(fields.missedRunPolicy)'.")
        }
        return AutomationDraft(
            name: fields.name, enabled: fields.enabled, triggerKind: triggerKind, cronExpression: fields.cronExpression, kind: kind,
            script: fields.script, agentCommand: fields.agentCommand, agentPrompt: fields.agentPrompt, workspaceID: fields.workspaceID,
            timeoutSeconds: fields.timeoutSeconds, concurrencyPolicy: concurrencyPolicy, missedRunPolicy: missedRunPolicy)
    }

    /// Maps runs to wire summaries, denormalizing each run's automation name and its attributed coding-agent
    /// breakdown (built once for the whole listing against the daemon's current live-session set).
    private func automationRunSummaries(_ runs: [AutomationRun], store: SQLiteStore) throws -> [TerminalServiceAutomationRunSummary] {
        guard !runs.isEmpty else { return [] }
        let liveSessions = (try? liveTerminalSessions()) ?? []
        let attributedAgentsByRunID = try AutomationAttributedAgents.summariesByRunID(runs: runs, store: store, liveSessions: liveSessions)
        let workspaceIDsByRunID = try store.workspaceIDs(automationRunIDs: runs.map(\.id))
        var namesByAutomationID: [String: String] = [:]
        return try runs.map { run in
            let name: String?
            if let cached = namesByAutomationID[run.automationID] {
                name = cached
            } else {
                let resolved = try store.automation(id: run.automationID)?.name
                if let resolved { namesByAutomationID[run.automationID] = resolved }
                name = resolved
            }
            return TerminalServiceAutomationRunSummary(
                run, automationName: name, workspaceID: workspaceIDsByRunID[run.id], attributedAgents: attributedAgentsByRunID[run.id] ?? [])
        }
    }

    /// Maps the neutral orchestration row the daemon builds to its Device API wire shape.
    static func deviceAgentSessionRow(_ row: TerminalServiceAgentSessionRow) -> SpacesDeviceAgentSessionRow {
        SpacesDeviceAgentSessionRow(
            id: row.id, terminalSessionID: row.terminalSessionID, agent: row.agent, label: row.label, status: row.status,
            briefSummary: row.briefSummary, briefUpdatedAt: row.briefUpdatedAt, projectID: row.projectID, projectName: row.projectName,
            workspaceID: row.workspaceID, workspaceName: row.workspaceName, workspaceDir: row.workspaceDir, branch: row.branch,
            updatedAt: row.updatedAt, lastSignalAt: row.lastSignalAt)
    }

    private func refreshedMutationResponse(
        context: RequestContext, message: String, projectID: String? = nil, workspaceID: String? = nil, sessionID: String? = nil,
        launchedTerminalSession: SpacesDeviceTerminalSessionSummary? = nil, notice: String? = nil, terminatedTerminalSession: Bool? = nil,
        spacesYAMLImported: Bool? = nil, replacedSessionID: String? = nil
    ) throws -> SpacesDeviceAPIResponse {
        SpacesDeviceAPIResponse(
            ok: true, message: message,
            result: .mutation(
                SpacesDeviceMutationResult(
                    overview: try loadOverview(store: context.store()), projectID: projectID, workspaceID: workspaceID, sessionID: sessionID,
                    launchedTerminalSession: launchedTerminalSession, notice: notice, terminatedTerminalSession: terminatedTerminalSession,
                    spacesYAMLImported: spacesYAMLImported, replacedSessionID: replacedSessionID)))
    }

    /// Carries the launched terminal's own metadata in the start-command mutation response so the
    /// client can still open that session even if it exits before the refreshed overview is built and
    /// therefore never appears in `overview.sessions`.
    private func launchedTerminalSessionSummary(_ session: TerminalServiceSessionSummary, workspaceID: String) throws
        -> SpacesDeviceTerminalSessionSummary
    {
        guard let launch = session.launchConfiguration else {
            throw NSError(
                domain: "SpacesDeviceAPIServer", code: 500,
                userInfo: [NSLocalizedDescriptionKey: "Launched terminal session is missing its launch configuration."])
        }
        let runtime = session.runtimeState
        let state = runtime?.state ?? session.state
        let isInteractive = state.isInteractive
        return SpacesDeviceTerminalSessionSummary(
            id: session.id, title: session.title, liveTitle: runtime?.title, workingDirectory: session.workingDirectory, shell: launch.shell,
            command: launch.command, state: state, backend: session.backend, lifetimePolicy: session.lifetimePolicy, servicePID: session.servicePID,
            childPID: session.childPID, workspaceID: workspaceID, workspaceTitle: nil, projectID: nil, projectName: nil, createdAt: launch.createdAt,
            updatedAt: runtime?.updatedAt ?? launch.createdAt, isControlAvailable: isInteractive, isSubscriptionAvailable: isInteractive,
            attachmentSnapshot: session.attachmentSnapshot ?? .init(), rowKind: .liveSession, rowSourceID: nil,
            hasFinalRender: session.hasFinalRender, foregroundDetectedAgentKind: runtime?.foregroundDetectedAgentKind?.rawValue,
            foregroundCommand: TerminalForegroundProcessInspector.displayCommand(
                executableName: runtime?.foregroundExecutableName, argv: runtime?.foregroundArgv), bellAt: runtime?.bellAt,
            bracketedPasteActive: runtime?.bracketedPasteActive ?? false)
    }

    private func resolvedRunningProcessID(request: SpacesDeviceWorkspaceProcessMutationRequest, store: SQLiteStore) throws -> String {
        let workspaceID = request.workspaceID
        if let processID = normalizedString(request.processID) { return processID }
        if let processTemplateID = normalizedString(request.processTemplateID),
            let process = try store.runningProcesses(workspaceID: workspaceID).first(where: { $0.templateID == processTemplateID })
        {
            return process.id
        }
        guard let processKey = normalizedString(request.processKey) else {
            throw NSError(domain: "SpacesDeviceAPIServer", code: 400, userInfo: [NSLocalizedDescriptionKey: "Missing process ID."])
        }
        let normalizedProcessKey = normalizedRowKey(processKey)
        guard
            let process = try store.runningProcesses(workspaceID: workspaceID).first(where: {
                normalizedRowKey($0.templateName) == normalizedProcessKey
            })
        else { throw NSError(domain: "SpacesDeviceAPIServer", code: 404, userInfo: [NSLocalizedDescriptionKey: "Running process not found."]) }
        return process.id
    }

    private func normalizedString(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private func normalizedOptionalString(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private func normalizedRowKey(_ value: String?) -> String { normalizedString(value)?.lowercased() ?? "" }

    private func workspacePort(_ port: SpacesDeviceServiceDefinition) -> ServiceDefinition { ServiceDefinition(id: port.id, name: port.name) }

    private func workspaceProcess(_ process: SpacesDeviceProcessTemplate) -> ProcessTemplate {
        ProcessTemplate(
            id: process.id, name: process.name, command: process.command, kind: process.kind,
            onExit: ProcessExitAction(rawValue: process.onExit) ?? .none)
    }

    private func workspaceBrowserSession(_ session: SpacesDeviceBrowserSession) -> BrowserSession {
        BrowserSession(name: session.name, url: session.url)
    }

    private func applyProjectConfig(_ source: SpacesDeviceProjectConfig, to project: inout ProjectRecord) {
        project.setupScript = normalizedOptionalString(source.setupScript)
        project.stopScript = normalizedOptionalString(source.stopScript)
        project.ports = source.ports.map(workspacePort)
        project.processes = source.processes.map(workspaceProcess)
        project.browserSessions = source.browserSessions.map(workspaceBrowserSession)
    }

    private func handleStateRequest(_ request: SpacesDeviceTerminalSessionRequest) throws -> SpacesDeviceAPIResponse {
        let sessionID = request.sessionID
        let startedAt = Date()
        // A `.state` reader never quotes a held frame: the one request that could (the foreground resume)
        // rides the heartbeat above instead, so the only question here is whether the reader wants a screen.
        let payload = try loadCurrentState(sessionID: sessionID, read: request.includesRenderUpdate ? .screen(heldFrame: nil) : .metadataOnly)
        TerminalPerformance.logMetric(
            "device_api_state", target: "session=\(sessionID)", elapsedMS: TerminalPerformance.elapsedMS(since: startedAt), success: true)
        return SpacesDeviceAPIResponse(ok: true, message: "Loaded terminal state.", result: .terminalState(payload))
    }

    private func handleResolveTerminalLinkRequest(_ request: SpacesDeviceTerminalLinkResolveRequest, context: RequestContext) throws
        -> SpacesDeviceAPIResponse
    {
        let sessionID = request.sessionID
        pruneTerminalLinkTransferAuthorizations(now: Date())
        do { return try resolveTerminalLink(request, context: context, sessionID: sessionID) } catch {
            // The raw link is the only evidence of what a client actually asked to open. A client that
            // reconstructs a link from a partial view of the terminal sends a value the user never saw,
            // and without this line the failure is indistinguishable from a genuinely missing file (#492).
            FileHandle.standardError.write(
                Data("spacesd: terminal link resolve failed session=\(sessionID) error=\(error) link=\(request.terminalLink)\n".utf8))
            throw error
        }
    }

    private func resolveTerminalLink(_ request: SpacesDeviceTerminalLinkResolveRequest, context: RequestContext, sessionID: String) throws
        -> SpacesDeviceAPIResponse
    {
        let metadata: SpacesDeviceTerminalLinkMetadata
        if canResolveTerminalLinkWithoutLocalState(request.terminalLink) {
            // Non-file links resolve without workspace roots, so this path opens no store.
            metadata = try SpacesDeviceTerminalLinkResolver.resolve(
                sessionID: sessionID, link: request.terminalLink, workingDirectory: nil, workspaceRoots: [])
        } else {
            let workspaceRoots = try loadWorkspaceRoots(store: context.store())
            // Absolute, tilde, and file:// links never anchor against a working directory, so only look
            // one up (which requires reading the session's launch/runtime state) when the resolver could
            // actually need it. Otherwise those links keep resolving even if that state is unavailable.
            let workingDirectory =
                try SpacesDeviceTerminalLinkResolver.requiresWorkingDirectory(link: request.terminalLink)
                ? terminalWorkingDirectory(sessionID: sessionID) : nil
            metadata = try SpacesDeviceTerminalLinkResolver.resolve(
                sessionID: sessionID, link: request.terminalLink, workingDirectory: workingDirectory, workspaceRoots: workspaceRoots)
        }
        if metadata.source == .localFile {
            let resolvedPath = try SpacesDeviceTerminalLinkResolver.resolvedLocalFilePath(linkID: metadata.id)
            authorizeTerminalLinkTransfer(linkID: metadata.id, sessionID: sessionID, resolvedPath: resolvedPath, now: Date())
        }
        return SpacesDeviceAPIResponse(ok: true, message: "Resolved terminal link.", result: .terminalLinkMetadata(metadata))
    }

    private func handleReadTerminalLinkChunkRequest(_ request: SpacesDeviceTerminalLinkChunkRequest) throws -> SpacesDeviceAPIResponse {
        let sessionID = request.sessionID
        let linkID = request.terminalLinkID
        guard let authorization = try terminalLinkTransferAuthorization(linkID: linkID, sessionID: sessionID, now: Date()) else {
            throw SpacesDeviceTerminalLinkResolverError.invalidLinkID
        }
        let chunk = try SpacesDeviceTerminalLinkResolver.readChunk(
            sessionID: sessionID, linkID: linkID, offset: request.offset, limit: request.limit, workspaceRoots: [authorization.resolvedPath])
        authorizeTerminalLinkTransfer(linkID: linkID, sessionID: sessionID, resolvedPath: authorization.resolvedPath, now: Date())
        return SpacesDeviceAPIResponse(ok: true, message: "Read terminal link chunk.", result: .terminalLinkChunk(chunk))
    }

    private func authorizeTerminalLinkTransfer(linkID: String, sessionID: String, resolvedPath: String, now: Date) {
        terminalLinkTransferAuthorizations[linkID] = TerminalLinkTransferAuthorization(
            sessionID: sessionID, resolvedPath: resolvedPath, expiresAt: now.addingTimeInterval(terminalLinkTransferAuthorizationTTL))
    }

    private func terminalLinkTransferAuthorization(linkID: String, sessionID: String, now: Date) throws -> TerminalLinkTransferAuthorization? {
        pruneTerminalLinkTransferAuthorizations(now: now)
        guard let authorization = terminalLinkTransferAuthorizations[linkID] else { return nil }
        guard authorization.sessionID == sessionID else { throw SpacesDeviceTerminalLinkResolverError.sessionMismatch }
        return authorization
    }

    private func pruneTerminalLinkTransferAuthorizations(now: Date) {
        terminalLinkTransferAuthorizations = terminalLinkTransferAuthorizations.filter { $0.value.expiresAt > now }
    }

    private func canResolveTerminalLinkWithoutLocalState(_ value: String?) -> Bool {
        guard let link = normalizedString(value), let scheme = URL(string: link)?.scheme?.lowercased() else { return false }
        return scheme != "file"
    }

    private func terminalWorkingDirectory(sessionID: String) throws -> String {
        let paths = try TerminalSessionPaths.forSession(id: sessionID)
        let runtimeState = try? TerminalSessionPersistence.readRuntimeState(paths: paths)
        // Prefer the live cwd of the session's foreground process (falling back to its child shell).
        // The tracked runtime-state working directory only advances when the shell reports a new PWD
        // through Ghostty shell integration (OSC 7), which many shells never emit — so it is stale
        // after a plain `cd`. The owning process's real cwd is always current, anchoring relative
        // links (e.g. `./statement.pdf`) in the directory the shell is actually sitting in.
        if let liveWorkingDirectory = normalizedString(Self.liveTerminalWorkingDirectory(runtimeState: runtimeState)) { return liveWorkingDirectory }
        if let workingDirectory = normalizedString(runtimeState?.workingDirectory) { return workingDirectory }
        return try TerminalSessionPersistence.readLaunchConfiguration(paths: paths).workingDirectory
    }

    private static func liveTerminalWorkingDirectory(runtimeState: TerminalSessionRuntimeState?) -> String? {
        guard let runtimeState else { return nil }
        if let foregroundPID = runtimeState.foregroundPID, let cwd = TerminalForegroundProcessInspector.workingDirectory(pid: foregroundPID) {
            return cwd
        }
        if let childPID = runtimeState.childPID, let cwd = TerminalForegroundProcessInspector.workingDirectory(pid: childPID) { return cwd }
        return nil
    }

    private func loadWorkspaceRoots(store: SQLiteStore) throws -> [String] {
        let projects = try store.projects()
        var roots = Set(projects.map(\.dir))
        for project in projects {
            let workspaces = try store.workspaces(projectID: project.id)
            roots.formUnion(workspaces.map(\.dir))
        }
        return Array(roots)
    }

    #if os(Linux) && canImport(OpenSSL)
        private func prepareLinuxSubscribe(_ request: SpacesDeviceAPIRequest) throws -> LinuxSubscribeAction {
            if request.command.isDeviceOverviewSubscription {
                // Relay the device-overview producer socket (no terminal session, no control heartbeat);
                // the producer pushes the current overview on connect and again whenever
                // `evaluateOverviewBroadcast` decides to. `needsEmptyLineKeepalive` covers the gaps: this
                // relay can otherwise go minutes with nothing to relay while an idle desktop's metadata tick
                // is calmed to at most one push per `overviewMetadataCoalesceInterval`.
                return .relay(
                    LinuxSubscription(
                        sessionID: "device-overview", installationID: request.clientApp?.installationID ?? "",
                        subscriptionSocketPath: try TerminalServicePaths.deviceOverviewSocketPath(), controlSocketPath: "", clientID: nil,
                        needsEmptyLineKeepalive: true))
            }
            if let scopePayload = request.command.workspaceDiffSignatureScope {
                // Same shape as the device-overview relay above, but the producer socket is per (workspace,
                // ref) scope and created (or subscriber-counted) on demand; see
                // `addWorkspaceDiffSignatureSubscriber`. `relayLinuxSubscription` releases the subscriber
                // slot once this relay loop returns.
                let scope = WorkspaceDiffScope(
                    workspaceID: scopePayload.workspaceID, refName: scopePayload.refName, lastCommit: scopePayload.lastCommit)
                // A thrown error here would propagate out of `handleClient` uncaught (its only catch just
                // traces and drops the connection, unlike the macOS `NWConnection` path's `finishRequest`),
                // so refuse via `.response(...)` the same way the other validation failures below do,
                // instead of `try`ing straight into `assertWorkspaceDiffScopeIsGitRepository` or
                // `addWorkspaceDiffSignatureSubscriber`. Both calls share this one do/catch: a git-repository
                // refusal and a producer-socket setup failure (path occupied, bind/unlink error) are both
                // ordinary request-level failures the client should see as a typed response, not a dropped
                // connection that reads as a transport outage on an otherwise healthy daemon.
                let socketPath: String
                do {
                    try assertWorkspaceDiffSignatureScopeIsUnambiguous(refName: scopePayload.refName, lastCommit: scopePayload.lastCommit)
                    try assertWorkspaceDiffScopeIsGitRepository(scope: scope)
                    socketPath = try addWorkspaceDiffSignatureSubscriber(scope: scope)
                } catch { return .response(SpacesDeviceAPIServer.failureResponse(for: error)) }
                return .relay(
                    LinuxSubscription(
                        sessionID: "workspace-diff-signature:\(scope.workspaceID):\(scope.lastCommit ? "last-commit" : (scope.refName ?? ""))",
                        installationID: request.clientApp?.installationID ?? "", subscriptionSocketPath: socketPath, controlSocketPath: "",
                        clientID: nil, diffSignatureScope: scope))
            }
            if let scopePayload = request.command.workspaceFileSignatureScope {
                // Same shape as the diff-signature relay above, substituting the file-scope validation
                // (`assertWorkspaceFileScopeIsValid`, no git-repository requirement) and scope/subscriber
                // registration.
                let scope = WorkspaceFileScope(workspaceID: scopePayload.workspaceID, path: scopePayload.path)
                let socketPath: String
                do {
                    try assertWorkspaceFileScopeIsValid(scope: scope)
                    socketPath = try addWorkspaceFileSignatureSubscriber(scope: scope)
                } catch { return .response(SpacesDeviceAPIServer.failureResponse(for: error)) }
                return .relay(
                    LinuxSubscription(
                        sessionID: "workspace-file-signature:\(scope.workspaceID):\(scope.path)",
                        installationID: request.clientApp?.installationID ?? "", subscriptionSocketPath: socketPath, controlSocketPath: "",
                        clientID: nil, fileSignatureScope: scope))
            }
            if request.command.isDeviceResourcesSubscription {
                let socketPath: String
                do { socketPath = try addDeviceResourcesSubscriber() } catch { return .response(SpacesDeviceAPIServer.failureResponse(for: error)) }
                // The producer broadcasts every tick, so the relay needs no empty-line keepalive.
                return .relay(
                    LinuxSubscription(
                        sessionID: "device-resources", installationID: request.clientApp?.installationID ?? "", subscriptionSocketPath: socketPath,
                        controlSocketPath: "", clientID: nil, holdsDeviceResourcesSubscriber: true))
            }
            if let workspaceID = request.command.workspaceFileListSignatureWorkspaceID {
                let socketPath: String
                do {
                    try assertWorkspaceAcceptsFileListSignature(workspaceID: workspaceID)
                    socketPath = try addWorkspaceFileListSignatureSubscriber(workspaceID: workspaceID)
                } catch { return .response(SpacesDeviceAPIServer.failureResponse(for: error)) }
                return .relay(
                    LinuxSubscription(
                        sessionID: "workspace-file-list-signature:\(workspaceID)", installationID: request.clientApp?.installationID ?? "",
                        subscriptionSocketPath: socketPath, controlSocketPath: "", clientID: nil, fileListSignatureWorkspaceID: workspaceID))
            }
            guard let sessionID = request.sessionID else {
                return .response(SpacesDeviceAPIResponse(ok: false, message: "Missing session ID.", errorCode: .invalidArgument))
            }
            guard let installationID = request.clientApp?.installationID.trimmingCharacters(in: .whitespacesAndNewlines), !installationID.isEmpty
            else { return .response(SpacesDeviceAPIResponse(ok: false, message: "Missing client installation ID.", errorCode: .invalidArgument)) }
            let paths = try TerminalSessionPaths.forSession(id: sessionID)
            if let runtimeState = try? TerminalSessionPersistence.readRuntimeState(paths: paths), !runtimeState.state.isInteractive {
                let payload =
                    (try? TerminalSessionPersistence.readRemoteSessionState(paths: paths))
                    ?? (try? endedStatePayload(sessionID: sessionID, paths: paths, runtimeState: runtimeState))
                if let payload { return .finalPayload(payload) }
                return .response(
                    SpacesDeviceAPIResponse(
                        ok: false, message: "Terminal session '\(sessionID)' has no final state.", errorCode: .sessionNotAvailable))
            }
            guard FileManager.default.fileExists(atPath: paths.subscriptionSocketPath) else {
                return .response(
                    SpacesDeviceAPIResponse(
                        ok: false, message: "Terminal session '\(sessionID)' has no live state stream.", errorCode: .sessionNotAvailable))
            }
            return .relay(
                LinuxSubscription(
                    sessionID: sessionID, installationID: installationID, subscriptionSocketPath: paths.subscriptionSocketPath,
                    controlSocketPath: paths.controlSocketPath, clientID: request.clientID, needsEmptyLineKeepalive: true))
        }

        private func relayLinuxSubscription(_ subscription: LinuxSubscription, ssl: OpaquePointer) throws {
            // Placed first (ahead of the connect below, which can itself throw) so a workspace-diff-signature
            // subscriber slot taken in `prepareLinuxSubscribe` is always released once this relay ends,
            // regardless of where it ends. There is no explicit unsubscribe command; this relay loop
            // returning (EOF, error, or an early throw) is what "unsubscribe" means.
            defer {
                if let scope = subscription.diffSignatureScope { performOnQueue { self.removeWorkspaceDiffSignatureSubscriber(scope: scope) } }
                if let scope = subscription.fileSignatureScope { performOnQueue { self.removeWorkspaceFileSignatureSubscriber(scope: scope) } }
                if subscription.holdsDeviceResourcesSubscriber { performOnQueue { self.removeDeviceResourcesSubscriber() } }
                if let workspaceID = subscription.fileListSignatureWorkspaceID {
                    performOnQueue { self.removeWorkspaceFileListSignatureSubscriber(workspaceID: workspaceID) }
                }
            }
            let relaySocketFD = try connectUnixSocket(path: subscription.subscriptionSocketPath)
            defer {
                Self.shutdownSocket(relaySocketFD, how: Self.shutdownReadWrite)
                close(relaySocketFD)
            }

            let heartbeatTimer: DispatchSourceTimer?
            if let clientID = subscription.clientID {
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now() + .seconds(20), repeating: .seconds(20))
                timer.setEventHandler { [controlSocketPath = subscription.controlSocketPath] in
                    _ = try? TerminalControlClient.send(
                        request: TerminalControlRequest(command: .heartbeat(TerminalControlClientPayload(clientID: clientID))),
                        socketPath: controlSocketPath)
                }
                heartbeatTimer = timer
                timer.resume()
            } else {
                heartbeatTimer = nil
            }
            defer { heartbeatTimer?.cancel() }

            // A terminal relay and the overview relay also write an empty-line keepalive whenever they have
            // been silent for `TerminalStreamLiveness.keepaliveIntervalSeconds`, so a client can tell an
            // idle producer from a dead transport. A failing keepalive write is also how this thread learns
            // its peer is gone: it is blocked in `read()` on a producer socket an idle producer never writes
            // to (an idle terminal, or an overview calmed to its metadata coalescing interval), so nothing
            // else would ever wake it, and the relay thread plus its subscriber slot would leak until the
            // session ended. Shutting the producer socket down unwinds the read into the normal EOF exit.
            let keepaliveGate: LinuxStreamRelayWriteGate?
            let keepaliveTimer: DispatchSourceTimer?
            if subscription.needsEmptyLineKeepalive {
                let gate = LinuxStreamRelayWriteGate()
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                let checkInterval = DispatchTimeInterval.milliseconds(Int(TerminalStreamLiveness.daemonCheckIntervalSeconds * 1000))
                timer.schedule(deadline: .now() + checkInterval, repeating: checkInterval)
                timer.setEventHandler {
                    gate.writeKeepaliveIfDue(intervalNanoseconds: Self.terminalStreamKeepaliveIntervalNanoseconds) {
                        do { try LinuxServer.writeTLSResponse(TerminalStreamLiveness.keepaliveFrame, ssl: ssl) } catch {
                            Self.shutdownSocket(relaySocketFD, how: Self.shutdownReadWrite)
                        }
                    }
                }
                keepaliveGate = gate
                keepaliveTimer = timer
                timer.resume()
            } else {
                keepaliveGate = nil
                keepaliveTimer = nil
            }
            defer {
                keepaliveTimer?.cancel()
                keepaliveGate?.finish()
            }

            let startedAt = Date()
            let performanceLoggingEnabled = SpacesDeviceTerminalPerformanceLogger.isEnabled()
            var buffer = [UInt8](repeating: 0, count: Self.streamRelayReadBufferSize)
            while true {
                let count = read(relaySocketFD, &buffer, buffer.count)
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                try buffer.withUnsafeBytes { rawBuffer in
                    guard let baseAddress = rawBuffer.baseAddress else { return }
                    let data = Data(bytes: baseAddress, count: count)
                    let attributes = performanceLoggingEnabled ? deviceAPIStreamRelayAttributes(for: data) : [:]
                    let writeStartedAt = performanceLoggingEnabled ? Date() : nil
                    if performanceLoggingEnabled {
                        logDeviceAPIPerformance(
                            sessionID: subscription.sessionID, name: "stream_relay_read",
                            emittedUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds, count: count, attributes: attributes)
                        logDeviceAPIPerformance(
                            sessionID: subscription.sessionID, name: "stream_network_send_begin", count: count, attributes: attributes)
                    }
                    // Through the gate when one exists, so this write cannot overlap a keepalive write on
                    // the same `SSL`; without a gate (the signature relays, which have no keepalive of their
                    // own) it is unchanged.
                    if let keepaliveGate {
                        try keepaliveGate.write { try LinuxServer.writeTLSResponse(data, ssl: ssl) }
                    } else {
                        try LinuxServer.writeTLSResponse(data, ssl: ssl)
                    }
                    if let writeStartedAt {
                        logDeviceAPIPerformance(
                            sessionID: subscription.sessionID, name: "stream_network_send_end",
                            elapsedMS: TerminalPerformance.elapsedMS(since: writeStartedAt), count: count, attributes: attributes)
                    }
                }
            }
            TerminalPerformance.logMetric(
                "device_api_subscribe", target: "session=\(subscription.sessionID)", elapsedMS: TerminalPerformance.elapsedMS(since: startedAt),
                success: true)
        }

        enum LinuxServiceTunnelOutcome {
            case reject(SpacesDeviceAPIResponse)
            case ready(loopbackFD: Int32)
        }

        /// Authorizes and reserves a concurrent-tunnel cap slot on the server queue (mirroring the
        /// subscription prepare path), then resolves and dials on the calling per-client thread so the
        /// dial's connect timeout (up to 2 seconds for a configured-but-dead service) never stalls the
        /// shared server queue. A rejection after the reservation releases the slot internally; the
        /// caller must pair `.ready` with `finishServiceTunnel()` once the splice returns.
        func prepareServiceTunnel(_ request: SpacesDeviceAPIRequest, target: SpacesDeviceTunnelTarget) -> LinuxServiceTunnelOutcome {
            // nil means the cap slot was reserved; non-nil is an early rejection issued before reserving.
            let earlyRejection: LinuxServiceTunnelOutcome?
            do {
                earlyRejection = try syncOnQueue { () -> LinuxServiceTunnelOutcome? in
                    try self.admitOnQueue()
                    try self.authorize(request)
                    guard let installationID = request.clientApp?.installationID.trimmingCharacters(in: .whitespacesAndNewlines),
                        !installationID.isEmpty
                    else {
                        return LinuxServiceTunnelOutcome.reject(
                            SpacesDeviceAPIResponse(ok: false, message: "Missing client installation ID.", errorCode: .invalidArgument))
                    }
                    guard self.activeServiceTunnelCount < Self.maxConcurrentServiceTunnels else {
                        return LinuxServiceTunnelOutcome.reject(
                            SpacesDeviceAPIResponse(ok: false, message: "Too many concurrent service tunnels.", errorCode: .busy))
                    }
                    self.activeServiceTunnelCount += 1
                    return nil
                }
            } catch { return .reject(Self.failureResponse(for: error)) }
            if let earlyRejection { return earlyRejection }

            do {
                switch try SpacesDeviceServiceTunnelResolver.resolve(target) {
                case .failure(let message, let errorCode):
                    finishServiceTunnel()
                    return .reject(SpacesDeviceAPIResponse(ok: false, message: message, errorCode: errorCode))
                case .port(let port):
                    do { return .ready(loopbackFD: try SpacesDeviceServiceTunnelDialer.dialLoopback(port: port, blocking: false)) } catch {
                        trace("tunnel_dial_failed \(target.traceLabel) port=\(port) error=\(error)")
                        finishServiceTunnel()
                        return .reject(
                            SpacesDeviceAPIResponse(ok: false, message: target.notAcceptingConnectionsMessage, errorCode: .serviceNotRunning))
                    }
                }
            } catch {
                finishServiceTunnel()
                return .reject(Self.failureResponse(for: error))
            }
        }

        func finishServiceTunnel() { performOnQueue { self.activeServiceTunnelCount = max(0, self.activeServiceTunnelCount - 1) } }

    #endif

    #if canImport(Network) && canImport(Security)
        private func handleSubscribeRequest(_ request: SpacesDeviceAPIRequest, connection: NWConnection) throws {
            if request.command.isDeviceOverviewSubscription {
                try relayOverviewSubscription(connection: connection, installationID: request.clientApp?.installationID ?? "")
                return
            }
            if let scopePayload = request.command.workspaceDiffSignatureScope {
                // Thrown here propagates out to `processBufferedLines`'s enclosing `do`/`catch`, which
                // converts it to a typed `failureResponse` and sends that to the client before closing the
                // connection — the same path every other `try server.handle...Request` failure on this
                // connection takes, so this does not need its own response-shaping.
                try assertWorkspaceDiffSignatureScopeIsUnambiguous(refName: scopePayload.refName, lastCommit: scopePayload.lastCommit)
                try relayWorkspaceDiffSignatureSubscription(
                    connection: connection,
                    scope: WorkspaceDiffScope(
                        workspaceID: scopePayload.workspaceID, refName: scopePayload.refName, lastCommit: scopePayload.lastCommit),
                    installationID: request.clientApp?.installationID ?? "")
                return
            }
            if let scopePayload = request.command.workspaceFileSignatureScope {
                try relayWorkspaceFileSignatureSubscription(
                    connection: connection, scope: WorkspaceFileScope(workspaceID: scopePayload.workspaceID, path: scopePayload.path),
                    installationID: request.clientApp?.installationID ?? "")
                return
            }
            if request.command.isDeviceResourcesSubscription {
                try relayDeviceResourcesSubscription(connection: connection, installationID: request.clientApp?.installationID ?? "")
                return
            }
            if let workspaceID = request.command.workspaceFileListSignatureWorkspaceID {
                try relayWorkspaceFileListSignatureSubscription(
                    connection: connection, workspaceID: workspaceID, installationID: request.clientApp?.installationID ?? "")
                return
            }
            guard let sessionID = request.sessionID else {
                sendResponse(SpacesDeviceAPIResponse(ok: false, message: "Missing session ID.", errorCode: .invalidArgument), to: connection) { _ in
                    connection.cancel()
                }
                return
            }
            guard let installationID = request.clientApp?.installationID.trimmingCharacters(in: .whitespacesAndNewlines), !installationID.isEmpty
            else {
                sendResponse(
                    SpacesDeviceAPIResponse(ok: false, message: "Missing client installation ID.", errorCode: .invalidArgument), to: connection
                ) { _ in connection.cancel() }
                return
            }
            let paths = try TerminalSessionPaths.forSession(id: sessionID)
            if let runtimeState = try? TerminalSessionPersistence.readRuntimeState(paths: paths), !runtimeState.state.isInteractive {
                let payload =
                    (try? TerminalSessionPersistence.readRemoteSessionState(paths: paths))
                    ?? (try? endedStatePayload(sessionID: sessionID, paths: paths, runtimeState: runtimeState))
                if let payload {
                    sendStreamPayloadAndComplete(payload, sessionID: sessionID, to: connection)
                } else {
                    sendResponse(
                        SpacesDeviceAPIResponse(
                            ok: false, message: "Terminal session '\(sessionID)' has no final state.", errorCode: .sessionNotAvailable),
                        to: connection
                    ) { _ in connection.cancel() }
                }
                return
            }
            guard FileManager.default.fileExists(atPath: paths.subscriptionSocketPath) else {
                sendResponse(
                    SpacesDeviceAPIResponse(
                        ok: false, message: "Terminal session '\(sessionID)' has no live state stream.", errorCode: .sessionNotAvailable),
                    to: connection
                ) { _ in connection.cancel() }
                return
            }

            let startedAt = Date()
            let relaySocketFD = try connectUnixSocket(path: paths.subscriptionSocketPath)
            try setNonBlocking(relaySocketFD)

            let relayQueue = DispatchQueue(label: "spaces.device.api.stream.\(sessionID).\(ObjectIdentifier(connection))")
            let relaySource = DispatchSource.makeReadSource(fileDescriptor: relaySocketFD, queue: relayQueue)
            relaySource.setEventHandler { [weak self, weak connection] in
                guard let self, let connection else { return }
                self.relayStateData(from: relaySocketFD, to: connection)
            }
            relaySource.setCancelHandler { close(relaySocketFD) }

            let heartbeatTimer: DispatchSourceTimer?
            if let clientID = request.clientID {
                let timer = DispatchSource.makeTimerSource(queue: relayQueue)
                timer.schedule(deadline: .now() + .seconds(20), repeating: .seconds(20))
                timer.setEventHandler {
                    _ = try? TerminalControlClient.send(
                        request: TerminalControlRequest(command: .heartbeat(TerminalControlClientPayload(clientID: clientID))),
                        socketPath: paths.controlSocketPath)
                }
                heartbeatTimer = timer
            } else {
                heartbeatTimer = nil
            }

            // Terminal state streams and the overview relay below get an empty-line keepalive; the
            // diff-signature and file-signature relays do not, because their producers already broadcast on
            // a timer of their own. Unlike the heartbeat above this is not conditional on `clientID`: the
            // Mac's remote-pane stream subscribes with `clientID: nil` (see `DeviceTerminalSessionStateModel`)
            // and needs the liveness signal exactly as much as a client that does claim the session.
            let writeClock = StreamRelayWriteClock(lastWriteUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
            let keepaliveTimer = DispatchSource.makeTimerSource(queue: relayQueue)
            let keepaliveCheckInterval = DispatchTimeInterval.milliseconds(Int(TerminalStreamLiveness.daemonCheckIntervalSeconds * 1000))
            keepaliveTimer.schedule(deadline: .now() + keepaliveCheckInterval, repeating: keepaliveCheckInterval)
            keepaliveTimer.setEventHandler { [weak self, weak connection] in
                guard let self, let connection else { return }
                // The decision reads `streamRelays` and the write clock, and the write goes through the
                // relay's send sequencer, all of which are confined to the Device API queue.
                self.queue.async { [weak self, weak connection] in
                    guard let self, let connection else { return }
                    self.sendStreamKeepaliveIfDue(to: connection)
                }
            }

            streamRelays[ObjectIdentifier(connection)] = StreamRelay(
                sessionID: sessionID, installationID: installationID, relaySocketFD: relaySocketFD, relayQueue: relayQueue, relaySource: relaySource,
                heartbeatTimer: heartbeatTimer, connection: connection, sendSequencer: StreamSendSequencer(queueKey: queueKey),
                keepaliveTimer: keepaliveTimer, writeClock: writeClock)

            relaySource.resume()
            heartbeatTimer?.resume()
            keepaliveTimer.resume()

            TerminalPerformance.logMetric(
                "device_api_subscribe", target: "session=\(sessionID)", elapsedMS: TerminalPerformance.elapsedMS(since: startedAt), success: true)
        }

        /// Relays the device-overview producer socket to a subscribing connection, reusing the same
        /// stream-relay machinery as terminal subscriptions (no session control heartbeat, since there is
        /// no session to heartbeat). The producer sends the current overview on connect and pushes again
        /// whenever `evaluateOverviewBroadcast` decides to; between those the connection can go minutes with
        /// nothing to relay (an idle desktop pushes only its calmed metadata tick), so it gets the same
        /// empty-line keepalive as a terminal `subscribe` relay, reusing `sendStreamKeepaliveIfDue`.
        private func relayOverviewSubscription(connection: NWConnection, installationID: String) throws {
            let socketPath = try TerminalServicePaths.deviceOverviewSocketPath()
            let relaySocketFD = try connectUnixSocket(path: socketPath)
            try setNonBlocking(relaySocketFD)
            let relayQueue = DispatchQueue(label: "spaces.device.api.overview.\(ObjectIdentifier(connection))")
            let relaySource = DispatchSource.makeReadSource(fileDescriptor: relaySocketFD, queue: relayQueue)
            relaySource.setEventHandler { [weak self, weak connection] in
                guard let self, let connection else { return }
                self.relayStateData(from: relaySocketFD, to: connection)
            }
            relaySource.setCancelHandler { close(relaySocketFD) }

            let writeClock = StreamRelayWriteClock(lastWriteUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
            let keepaliveTimer = DispatchSource.makeTimerSource(queue: relayQueue)
            let keepaliveCheckInterval = DispatchTimeInterval.milliseconds(Int(TerminalStreamLiveness.daemonCheckIntervalSeconds * 1000))
            keepaliveTimer.schedule(deadline: .now() + keepaliveCheckInterval, repeating: keepaliveCheckInterval)
            keepaliveTimer.setEventHandler { [weak self, weak connection] in
                guard let self, let connection else { return }
                self.queue.async { [weak self, weak connection] in
                    guard let self, let connection else { return }
                    self.sendStreamKeepaliveIfDue(to: connection)
                }
            }

            streamRelays[ObjectIdentifier(connection)] = StreamRelay(
                sessionID: "device-overview", installationID: installationID, relaySocketFD: relaySocketFD, relayQueue: relayQueue,
                relaySource: relaySource, heartbeatTimer: nil, connection: connection, sendSequencer: StreamSendSequencer(queueKey: queueKey),
                keepaliveTimer: keepaliveTimer, writeClock: writeClock)
            relaySource.resume()
            keepaliveTimer.resume()
        }

        /// Relays one (workspace, ref) scope's diff-signature producer socket to a subscribing connection,
        /// reusing the same stream-relay machinery as the device-overview and terminal-session relays
        /// above. Takes a subscriber slot for `scope` (creating its producer + poll timer on the first
        /// subscriber) before connecting; `closeStreamRelay` releases that slot once this relay's connection
        /// closes, using the scope recorded on the `StreamRelay`. There is no explicit unsubscribe command,
        /// so the connection closing (client disconnect, revoke, or daemon stop) is the only unsubscribe.
        private func relayWorkspaceDiffSignatureSubscription(connection: NWConnection, scope: WorkspaceDiffScope, installationID: String) throws {
            // Refuse before taking a subscriber slot: a non-git workspace's poll loop would otherwise sit
            // silently producing nothing, leaving the client to read "unavailable" forever instead of the
            // same typed refusal `workspaceDiffManifestChunk` gives for the same case.
            try assertWorkspaceDiffScopeIsGitRepository(scope: scope)
            let socketPath = try addWorkspaceDiffSignatureSubscriber(scope: scope)
            do {
                let relaySocketFD = try connectUnixSocket(path: socketPath)
                try setNonBlocking(relaySocketFD)
                let relayQueue = DispatchQueue(label: "spaces.device.api.workspace-diff.\(ObjectIdentifier(connection))")
                let relaySource = DispatchSource.makeReadSource(fileDescriptor: relaySocketFD, queue: relayQueue)
                relaySource.setEventHandler { [weak self, weak connection] in
                    guard let self, let connection else { return }
                    self.relayStateData(from: relaySocketFD, to: connection)
                }
                relaySource.setCancelHandler { close(relaySocketFD) }
                streamRelays[ObjectIdentifier(connection)] = StreamRelay(
                    sessionID: "workspace-diff-signature:\(scope.workspaceID):\(scope.lastCommit ? "last-commit" : (scope.refName ?? ""))",
                    installationID: installationID, relaySocketFD: relaySocketFD, relayQueue: relayQueue, relaySource: relaySource,
                    heartbeatTimer: nil, connection: connection, sendSequencer: StreamSendSequencer(queueKey: queueKey), diffSignatureScope: scope)
                relaySource.resume()
            } catch {
                // The relay never made it into `streamRelays`, so `closeStreamRelay` will never see this
                // subscriber's scope and release its slot; release it here instead.
                removeWorkspaceDiffSignatureSubscriber(scope: scope)
                throw error
            }
        }

        /// Relays one (workspace, path) scope's file-signature producer socket to a subscribing connection.
        /// Mirrors `relayWorkspaceDiffSignatureSubscription` exactly, substituting the file-scope validation
        /// (`assertWorkspaceFileScopeIsValid`, which has no git-repository requirement — see its doc comment)
        /// and subscriber/scope types.
        private func relayWorkspaceFileSignatureSubscription(connection: NWConnection, scope: WorkspaceFileScope, installationID: String) throws {
            try assertWorkspaceFileScopeIsValid(scope: scope)
            let socketPath = try addWorkspaceFileSignatureSubscriber(scope: scope)
            do {
                let relaySocketFD = try connectUnixSocket(path: socketPath)
                try setNonBlocking(relaySocketFD)
                let relayQueue = DispatchQueue(label: "spaces.device.api.workspace-file.\(ObjectIdentifier(connection))")
                let relaySource = DispatchSource.makeReadSource(fileDescriptor: relaySocketFD, queue: relayQueue)
                relaySource.setEventHandler { [weak self, weak connection] in
                    guard let self, let connection else { return }
                    self.relayStateData(from: relaySocketFD, to: connection)
                }
                relaySource.setCancelHandler { close(relaySocketFD) }
                streamRelays[ObjectIdentifier(connection)] = StreamRelay(
                    sessionID: "workspace-file-signature:\(scope.workspaceID):\(scope.path)", installationID: installationID,
                    relaySocketFD: relaySocketFD, relayQueue: relayQueue, relaySource: relaySource, heartbeatTimer: nil, connection: connection,
                    sendSequencer: StreamSendSequencer(queueKey: queueKey), fileSignatureScope: scope)
                relaySource.resume()
            } catch {
                // The relay never made it into `streamRelays`, so `closeStreamRelay` will never see this
                // subscriber's scope and release its slot; release it here instead.
                removeWorkspaceFileSignatureSubscriber(scope: scope)
                throw error
            }
        }

        /// Relays the device-wide resources producer socket to a subscribing connection. The producer
        /// broadcasts on its own timer, so the relay needs no keepalive.
        private func relayDeviceResourcesSubscription(connection: NWConnection, installationID: String) throws {
            let socketPath = try addDeviceResourcesSubscriber()
            do {
                let relaySocketFD = try connectUnixSocket(path: socketPath)
                try setNonBlocking(relaySocketFD)
                let relayQueue = DispatchQueue(label: "spaces.device.api.device-resources.\(ObjectIdentifier(connection))")
                let relaySource = DispatchSource.makeReadSource(fileDescriptor: relaySocketFD, queue: relayQueue)
                relaySource.setEventHandler { [weak self, weak connection] in
                    guard let self, let connection else { return }
                    self.relayStateData(from: relaySocketFD, to: connection)
                }
                relaySource.setCancelHandler { close(relaySocketFD) }
                streamRelays[ObjectIdentifier(connection)] = StreamRelay(
                    sessionID: "device-resources", installationID: installationID, relaySocketFD: relaySocketFD, relayQueue: relayQueue,
                    relaySource: relaySource, heartbeatTimer: nil, connection: connection, sendSequencer: StreamSendSequencer(queueKey: queueKey),
                    holdsDeviceResourcesSubscriber: true)
                relaySource.resume()
            } catch {
                removeDeviceResourcesSubscriber()
                throw error
            }
        }

        private func relayWorkspaceFileListSignatureSubscription(connection: NWConnection, workspaceID: String, installationID: String) throws {
            try assertWorkspaceAcceptsFileListSignature(workspaceID: workspaceID)
            let socketPath = try addWorkspaceFileListSignatureSubscriber(workspaceID: workspaceID)
            do {
                let relaySocketFD = try connectUnixSocket(path: socketPath)
                try setNonBlocking(relaySocketFD)
                let relayQueue = DispatchQueue(label: "spaces.device.api.workspace-file-list.\(ObjectIdentifier(connection))")
                let relaySource = DispatchSource.makeReadSource(fileDescriptor: relaySocketFD, queue: relayQueue)
                relaySource.setEventHandler { [weak self, weak connection] in
                    guard let self, let connection else { return }
                    self.relayStateData(from: relaySocketFD, to: connection)
                }
                relaySource.setCancelHandler { close(relaySocketFD) }
                streamRelays[ObjectIdentifier(connection)] = StreamRelay(
                    sessionID: "workspace-file-list-signature:\(workspaceID)", installationID: installationID, relaySocketFD: relaySocketFD,
                    relayQueue: relayQueue, relaySource: relaySource, heartbeatTimer: nil, connection: connection,
                    sendSequencer: StreamSendSequencer(queueKey: queueKey), fileListSignatureWorkspaceID: workspaceID)
                relaySource.resume()
            } catch {
                removeWorkspaceFileListSignatureSubscriber(workspaceID: workspaceID)
                throw error
            }
        }

    #endif

    #if canImport(Network) && canImport(Security)
        private func sendStreamPayloadAndComplete(_ payload: GhosttyRemoteSessionStatePayload, sessionID: String, to connection: NWConnection) {
            do {
                let data = try GhosttyRemoteSessionStateCodec.encodeLine(payload)
                let attributes = deviceAPIStreamRelayAttributes(for: data)
                logDeviceAPIPerformance(sessionID: sessionID, name: "stream_relay_read", count: data.count, attributes: attributes)
                networkShaper.send(
                    content: data, to: connection, on: queue,
                    onSendBegin: { [weak self, sessionID, attributes, count = data.count] in
                        self?.logDeviceAPIPerformance(sessionID: sessionID, name: "stream_network_send_begin", count: count, attributes: attributes)
                    }, isComplete: true
                ) { [weak self, weak connection] error in
                    if let error {
                        self?.trace("stream_final_payload_send_error session=\(sessionID) error=\(error)")
                        connection?.cancel()
                    } else {
                        connection?.cancel()
                    }
                }
            } catch {
                sendResponse(
                    SpacesDeviceAPIResponse(ok: false, message: String(describing: error), errorCode: SpacesDeviceAPIServer.errorCode(for: error)),
                    to: connection
                ) { _ in connection.cancel() }
            }
        }

        private func relayStateData(from relaySocketFD: Int32, to connection: NWConnection) {
            var buffer = [UInt8](repeating: 0, count: Self.streamRelayReadBufferSize)
            var relayedData = Data()
            var firstReadUptimeNanoseconds: UInt64?
            while true {
                let count = read(relaySocketFD, &buffer, buffer.count)
                if count == 0 {
                    if !relayedData.isEmpty {
                        enqueueRelayedStateData(
                            relayedData, firstReadUptimeNanoseconds: firstReadUptimeNanoseconds, to: connection, closeAfterSend: true)
                    } else {
                        queue.async { [weak self, weak connection] in
                            guard let self, let connection else { return }
                            self.closeStreamRelayAfterQueuedSendsDrain(connection: connection)
                        }
                    }
                    return
                }
                if count < 0 {
                    if errno == EWOULDBLOCK || errno == EAGAIN {
                        if !relayedData.isEmpty {
                            enqueueRelayedStateData(relayedData, firstReadUptimeNanoseconds: firstReadUptimeNanoseconds, to: connection)
                        }
                        return
                    }
                    queue.async { [weak self, weak connection] in
                        guard let self, let connection else { return }
                        self.closeStreamRelayUnlessFinalSendPending(connection: connection)
                    }
                    return
                }
                firstReadUptimeNanoseconds = firstReadUptimeNanoseconds ?? DispatchTime.now().uptimeNanoseconds
                relayedData.append(buffer, count: count)
            }
        }

        private func enqueueRelayedStateData(
            _ data: Data, firstReadUptimeNanoseconds: UInt64?, to connection: NWConnection, closeAfterSend: Bool = false
        ) {
            queue.async { [weak self, weak connection, data, firstReadUptimeNanoseconds, closeAfterSend] in
                guard let self, let connection else { return }
                if closeAfterSend, self.prepareStreamRelayForFinalSend(connection: connection) == nil { return }
                self.sendRelayedStateData(
                    data, firstReadUptimeNanoseconds: firstReadUptimeNanoseconds, to: connection, closeAfterSend: closeAfterSend)
            }
        }

        private func prepareStreamRelayForFinalSend(connection: NWConnection) -> (relay: StreamRelay, didStartClosing: Bool)? {
            let key = ObjectIdentifier(connection)
            guard let relay = streamRelays[key] else { return nil }
            let didStartClosing = streamRelaysClosingAfterFinalSend.insert(key).inserted
            guard didStartClosing else { return (relay, false) }
            relay.heartbeatTimer?.cancel()
            relay.keepaliveTimer?.cancel()
            relay.relaySource.cancel()
            shutdown(relay.relaySocketFD, SHUT_RDWR)
            return (relay, true)
        }

        private func sendRelayedStateData(
            _ data: Data, firstReadUptimeNanoseconds: UInt64?, to connection: NWConnection, closeAfterSend: Bool = false
        ) {
            guard let relay = streamRelays[ObjectIdentifier(connection)] else { return }
            // A real frame is itself proof of life, so it resets the keepalive cadence.
            relay.writeClock?.lastWriteUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
            let performanceLoggingEnabled = SpacesDeviceTerminalPerformanceLogger.isEnabled()
            let attributes = performanceLoggingEnabled ? deviceAPIStreamRelayAttributes(for: data) : [:]
            if performanceLoggingEnabled {
                logDeviceAPIPerformance(
                    sessionID: relay.sessionID, name: "stream_relay_read",
                    emittedUptimeNanoseconds: firstReadUptimeNanoseconds ?? DispatchTime.now().uptimeNanoseconds, count: data.count,
                    attributes: attributes)
            }
            relay.sendSequencer.enqueue {
                [weak self, weak connection, sessionID = relay.sessionID, attributes, data, closeAfterSend, performanceLoggingEnabled] finish in
                guard let self, let connection else {
                    finish(nil)
                    return
                }
                self.networkShaper.send(
                    content: data, to: connection, on: self.queue,
                    onSendBegin: { [weak self, sessionID, attributes, count = data.count] in
                        guard performanceLoggingEnabled else { return }
                        var sendAttributes = attributes
                        sendAttributes["network_send_bytes"] = String(count)
                        self?.logDeviceAPIPerformance(
                            sessionID: sessionID, name: "stream_network_send_begin", count: count, attributes: sendAttributes)
                    }, isComplete: closeAfterSend, applyInitialDelay: closeAfterSend, applyBandwidthDelay: closeAfterSend
                ) { [weak self, weak connection] error in
                    self?.queue.async { [weak self, weak connection] in
                        if let error {
                            self?.trace("stream_relay_send_error error=\(error)")
                            if let self, let connection { self.closeStreamRelay(connection: connection) }
                        } else if closeAfterSend, let self, let connection {
                            self.closeStreamRelay(connection: connection)
                        }
                        finish(error)
                    }
                }
            }
        }

        /// Writes one empty-line keepalive to a relay's connection (a terminal `subscribe` relay or the
        /// device-overview relay; both set `writeClock`) if it has been silent for
        /// `TerminalStreamLiveness.keepaliveIntervalSeconds`. It goes through the relay's send sequencer
        /// rather than straight to the connection so it can never interleave with a frame that is mid-send.
        private func sendStreamKeepaliveIfDue(to connection: NWConnection) {
            let key = ObjectIdentifier(connection)
            guard let relay = streamRelays[key], let writeClock = relay.writeClock else { return }
            // A relay that has begun its final send is on its way out; another write would race the close.
            guard !streamRelaysClosingAfterFinalSend.contains(key) else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            guard
                Self.terminalStreamKeepaliveIsDue(
                    nowUptimeNanoseconds: now, lastWriteUptimeNanoseconds: writeClock.lastWriteUptimeNanoseconds,
                    intervalNanoseconds: Self.terminalStreamKeepaliveIntervalNanoseconds)
            else { return }
            writeClock.lastWriteUptimeNanoseconds = now
            relay.sendSequencer.enqueue { [weak self, weak connection] finish in
                guard let self, let connection else {
                    finish(nil)
                    return
                }
                self.networkShaper.send(
                    content: TerminalStreamLiveness.keepaliveFrame, to: connection, on: self.queue, isComplete: false, applyInitialDelay: false,
                    applyBandwidthDelay: false
                ) { [weak self, weak connection] error in
                    self?.queue.async { [weak self, weak connection] in
                        if let error {
                            self?.trace("stream_relay_keepalive_send_error error=\(error)")
                            if let self, let connection { self.closeStreamRelay(connection: connection) }
                        }
                        finish(error)
                    }
                }
            }
        }

        private func closeStreamRelay(connection: NWConnection, cancelNetworkConnection: Bool = true) {
            let key = ObjectIdentifier(connection)
            guard let relay = streamRelays.removeValue(forKey: key) else {
                streamRelaysClosingAfterFinalSend.remove(key)
                return
            }
            let relayReadSideAlreadyClosed = streamRelaysClosingAfterFinalSend.remove(key) != nil
            trace("stream_relay_close peer=\(String(describing: connection.endpoint))")
            if !relayReadSideAlreadyClosed {
                relay.heartbeatTimer?.cancel()
                relay.keepaliveTimer?.cancel()
                relay.relaySource.cancel()
                shutdown(relay.relaySocketFD, SHUT_RDWR)
            }
            if let scope = relay.diffSignatureScope { removeWorkspaceDiffSignatureSubscriber(scope: scope) }
            if let scope = relay.fileSignatureScope { removeWorkspaceFileSignatureSubscriber(scope: scope) }
            if let workspaceID = relay.fileListSignatureWorkspaceID { removeWorkspaceFileListSignatureSubscriber(workspaceID: workspaceID) }
            if relay.holdsDeviceResourcesSubscriber { removeDeviceResourcesSubscriber() }
            if cancelNetworkConnection { connection.cancel() }
        }

        private func closeStreamRelayUnlessFinalSendPending(connection: NWConnection) {
            guard !streamRelaysClosingAfterFinalSend.contains(ObjectIdentifier(connection)) else { return }
            closeStreamRelay(connection: connection)
        }

        private func closeStreamRelayAfterQueuedSendsDrain(connection: NWConnection) {
            guard let prepared = prepareStreamRelayForFinalSend(connection: connection), prepared.didStartClosing else { return }
            prepared.relay.sendSequencer.enqueue { [weak self, weak connection] finish in
                defer { finish(nil) }
                guard let self, let connection else { return }
                self.closeStreamRelay(connection: connection)
            }
        }

        private func closeRequestConnection(connection: NWConnection) {
            requestConnections.removeValue(forKey: ObjectIdentifier(connection))
            trace("request_connection_closed active=\(requestConnections.count)")
        }

        private func closeRequestConnectionAfterNetworkUpdate(connection: NWConnection, cancelNetworkConnection: Bool) {
            performOnQueue {
                self.closeStreamRelay(connection: connection, cancelNetworkConnection: cancelNetworkConnection)
                self.teardownTunnel(connection: connection, cancelConnection: cancelNetworkConnection)
                self.closeRequestConnection(connection: connection)
            }
        }

        private func closeStreamRelaysOnQueue(forInstallationID installationID: String) {
            let normalizedID = installationID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedID.isEmpty else { return }
            let connections = streamRelays.values.filter { $0.installationID == normalizedID }.map(\.connection)
            for connection in connections { closeStreamRelay(connection: connection) }
            // A revoked installation loses its service tunnels along with its subscriptions.
            teardownTunnels(forInstallationID: normalizedID)
        }
    #elseif os(Linux) && canImport(OpenSSL)
        private func closeStreamRelaysOnQueue(forInstallationID installationID: String) {
            let normalizedID = installationID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedID.isEmpty else { return }
            linuxServer?.closeConnections(forInstallationID: normalizedID)
        }
    #endif

    private func stopOnQueue() {
        acceptingRequests = false
        stopOverviewStreamServer()
        #if canImport(Network) && canImport(Security)
            teardownAllTunnels()
            for relay in Array(streamRelays.values) { closeStreamRelay(connection: relay.connection) }
            for connection in Array(requestConnections.values.map(\.connection)) { connection.cancel() }
            requestConnections.removeAll()
            listener?.stateUpdateHandler = nil
            listener?.newConnectionHandler = nil
            listener?.cancel()
            listener = nil
        #elseif os(Linux) && canImport(OpenSSL)
            linuxServer?.stop()
            linuxServer = nil
        #endif
        terminalLinkTransferAuthorizations.removeAll()
        setRunning(false)
    }

    private func syncOnQueue<T>(_ work: () throws -> T) throws -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return try work() }
        return try queue.sync(execute: work)
    }

    func performOnQueue(_ work: @escaping @Sendable () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) != nil { work() } else { queue.async(execute: work) }
    }

    private func connectUnixSocket(path: String) throws -> Int32 {
        let socketFD = socket(AF_UNIX, Self.streamSocketType, 0)
        guard socketFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try setNoSIGPIPE(socketFD)
        var address = try makeUnixSocketAddress(path: path)
        let connectResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(socketFD, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            close(socketFD)
            throw POSIXError(code)
        }
        return socketFD
    }

    private func makeUnixSocketAddress(path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let maxLength = MemoryLayout.size(ofValue: address.sun_path)
        let utf8Path = path.utf8CString
        guard utf8Path.count <= maxLength else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutablePointer(to: &address.sun_path.0) { pointer in
            utf8Path.withUnsafeBufferPointer { buffer in if let baseAddress = buffer.baseAddress { memcpy(pointer, baseAddress, buffer.count) } }
        }
        return address
    }

    /// Reads a session's current state, honoring what the caller asked for where it can.
    ///
    /// The parameter carries the internal name `stateRead` because this function's body calls POSIX `read`.
    ///
    /// - Parameter read: What the asking client wants: metadata alone, or the screen with it, and in the
    ///   latter case the frame it already displays when it named one. A session this process hosts honors
    ///   both; the persisted and subscription-socket reads below have no way to say either, so they answer
    ///   with whatever that session exports.
    private func loadCurrentState(sessionID: String, read stateRead: TerminalOneShotStateRead) throws -> GhosttyRemoteSessionStatePayload {
        // A session this daemon hosts is in this process, so read its state from the live core instead of
        // connecting to that core's own subscription socket and having it export the same frame back.
        if let livePayload = liveTerminalSessionStateProvider?(sessionID, stateRead) { return livePayload }
        let paths = try TerminalSessionPaths.forSession(id: sessionID)
        if let runtimeState = try? TerminalSessionPersistence.readRuntimeState(paths: paths), !runtimeState.state.isInteractive {
            if let finalState = try? TerminalSessionPersistence.readRemoteSessionState(paths: paths) { return finalState }
            return try endedStatePayload(sessionID: sessionID, paths: paths, runtimeState: runtimeState)
        }
        guard FileManager.default.fileExists(atPath: paths.subscriptionSocketPath) else {
            throw NSError(
                domain: "SpacesDeviceAPIServer", code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Terminal session '\(sessionID)' has no live state stream."])
        }

        let socketFD = try connectUnixSocket(path: paths.subscriptionSocketPath)
        defer {
            Self.shutdownSocket(socketFD, how: Self.shutdownReadWrite)
            close(socketFD)
        }

        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(socketFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(socketFD, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            data.append(buffer, count: count)
            if let newlineIndex = data.firstIndex(of: 0x0A) {
                data.removeSubrange(newlineIndex..<data.endIndex)
                break
            }
        }

        guard !data.isEmpty else {
            throw NSError(
                domain: "SpacesDeviceAPIServer", code: 500,
                userInfo: [NSLocalizedDescriptionKey: "Terminal session '\(sessionID)' did not return a state payload."])
        }
        return try GhosttyRemoteSessionStateCodec.decodeLine(data)
    }

    private func endedStatePayload(sessionID: String, paths: TerminalSessionPaths, runtimeState: TerminalSessionRuntimeState) throws
        -> GhosttyRemoteSessionStatePayload
    {
        let launchConfiguration = try? TerminalSessionPersistence.readLaunchConfiguration(paths: paths)
        let attachmentSnapshot = ((try? TerminalSessionPersistence.readAttachmentSnapshot(paths: paths)) ?? TerminalSessionAttachmentSnapshot())
            .liveWireProjection()
        let emittedAt = runtimeState.exitedAt ?? runtimeState.updatedAt
        return GhosttyRemoteSessionStatePayload(
            sessionID: sessionID, reason: TerminalRemoteSessionStateReason.terminated.rawValue, emittedAt: emittedAt, sessionStateRevision: nil,
            sessionStateFlags: nil, screenStateRevision: nil, runtimeState: runtimeState, attachmentSnapshot: attachmentSnapshot,
            title: runtimeState.title ?? launchConfiguration?.title ?? sessionID,
            workingDirectory: runtimeState.workingDirectory ?? launchConfiguration?.workingDirectory ?? paths.rootDirectory, outputByteCount: nil)
    }

    #if canImport(Network) && canImport(Security)
        /// `sendQueue` is where the shaper paces its chunks and where the completion is delivered when it
        /// does; it defaults to the Device API queue, and a request connection passes its own so the read
        /// loop resumes on the queue that owns its buffer.
        private func sendResponse(
            _ response: SpacesDeviceAPIResponse, to connection: NWConnection, on sendQueue: DispatchQueue? = nil,
            completion: @escaping @Sendable (Error?) -> Void
        ) {
            do {
                var data = try SpacesDeviceAPICodec.encodeResponse(response)
                data.append(0x0A)
                networkShaper.send(content: data, to: connection, on: sendQueue ?? queue, completion: completion)
            } catch { completion(error) }
        }
    #endif

    private func setNonBlocking(_ fileDescriptor: Int32) throws {
        let currentFlags = fcntl(fileDescriptor, F_GETFL)
        guard currentFlags >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard fcntl(fileDescriptor, F_SETFL, currentFlags | O_NONBLOCK) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func setNoSIGPIPE(_ fileDescriptor: Int32) throws {
        #if canImport(Darwin)
            var yes: Int32 = 1
            guard setsockopt(fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        #endif
    }

    #if canImport(Network) && canImport(Security)
        private static func nwPort(_ port: Int) throws -> NWEndpoint.Port {
            guard (0...65_535).contains(port), let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { throw POSIXError(.EINVAL) }
            return nwPort
        }
    #endif

    private static func shutdownSocket(_ fileDescriptor: Int32, how: Int32) {
        #if canImport(Glibc)
            shutdown(fileDescriptor, how)
        #else
            shutdown(fileDescriptor, how)
        #endif
    }

    private static var streamSocketType: Int32 {
        #if canImport(Glibc)
            Int32(SOCK_STREAM.rawValue)
        #else
            SOCK_STREAM
        #endif
    }

    private static var shutdownReadWrite: Int32 {
        #if canImport(Glibc)
            Int32(SHUT_RDWR)
        #else
            SHUT_RDWR
        #endif
    }

    func trace(_ message: String) {
        guard traceEnabled else { return }
        FileHandle.standardOutput.write(Data("spaces-device-api-trace \(message)\n".utf8))
    }

    private func logDeviceAPIPerformance(
        sessionID: String, name: String, emittedUptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds, elapsedMS: Int? = nil,
        count: Int? = nil, attributes: [String: String] = [:]
    ) {
        SpacesDeviceTerminalPerformanceLogger.emit(
            .init(
                sessionID: sessionID, source: "device-api", name: name, emittedUptimeNanoseconds: emittedUptimeNanoseconds, elapsedMS: elapsedMS,
                count: count, attributes: attributes))
    }

    private func setRunning(_ value: Bool) {
        stateLock.lock()
        running = value
        listenerWaitingSince = nil
        stateLock.unlock()
    }

    /// Starts the waiting clock on the first waiting report and keeps the original timestamp for
    /// repeats, so a listener that keeps re-reporting the same wait cannot postpone the verdict.
    private func markListenerWaiting() {
        stateLock.lock()
        if listenerWaitingSince == nil { listenerWaitingSince = Date() }
        stateLock.unlock()
    }
}
