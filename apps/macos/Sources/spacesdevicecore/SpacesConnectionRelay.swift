#if canImport(Network)
    import Foundation
    import Network

    /// Coordinates the two splice directions: fires the teardown once both directions half-close, or
    /// immediately when either errors. Fires at most once.
    public final class SpacesRelayCoordinator: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining = 2
        private var finished = false
        private let onFinish: @Sendable () -> Void

        public init(onFinish: @escaping @Sendable () -> Void) { self.onFinish = onFinish }

        public func directionComplete() {
            lock.lock()
            remaining -= 1
            let shouldFire = remaining <= 0 && !finished
            if shouldFire { finished = true }
            lock.unlock()
            if shouldFire { onFinish() }
        }

        public func abort() {
            lock.lock()
            let shouldFire = !finished
            finished = true
            lock.unlock()
            if shouldFire { onFinish() }
        }
    }

    /// Byte relay between two `NWConnection`s.
    public enum SpacesConnectionRelay {
        /// Splices `first` and `second` transparently in both directions. Each direction half-closes its
        /// peer on stream end; `onFinish` fires once both directions finish or either errors.
        public static func splice(_ first: NWConnection, _ second: NWConnection, onFinish: @escaping @Sendable () -> Void) {
            let coordinator = SpacesRelayCoordinator(onFinish: onFinish)
            pump(from: first, to: second, coordinator: coordinator)
            pump(from: second, to: first, coordinator: coordinator)
        }

        /// Pumps bytes from `source` to `dest`, applying backpressure by only issuing the next receive
        /// after the prior send is processed. Forwards stream end as a half-close (`.finalMessage` is
        /// what actually emits a TCP FIN; the default message context ignores `isComplete` for stream
        /// protocols) and reports completion (clean or errored) to the coordinator.
        public static func pump(from source: NWConnection, to dest: NWConnection, coordinator: SpacesRelayCoordinator) {
            source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { content, _, isComplete, error in
                if error != nil {
                    coordinator.abort()
                    return
                }
                if let content, !content.isEmpty {
                    dest.send(
                        content: content, contentContext: isComplete ? .finalMessage : .defaultMessage, isComplete: isComplete,
                        completion: .contentProcessed { sendError in
                            if sendError != nil {
                                coordinator.abort()
                                return
                            }
                            if isComplete { coordinator.directionComplete() } else { pump(from: source, to: dest, coordinator: coordinator) }
                        })
                } else if isComplete {
                    dest.send(
                        content: nil, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { sendError in
                            if sendError != nil { coordinator.abort() } else { coordinator.directionComplete() }
                        })
                } else {
                    pump(from: source, to: dest, coordinator: coordinator)
                }
            }
        }
    }
#endif
