#if canImport(Network)
    import Foundation
    import Network

    /// Async wrappers over `NWConnection`'s callback API, shared by the tunnel opener, the iOS browser
    /// proxy and the loopback port forwarder.
    public enum SpacesNWConnectionIO {
        public enum IOError: Error, Equatable {
            case cancelled
            case closedBeforeResponse
            case timedOut
        }

        public static func waitUntilReady(_ connection: NWConnection, queue: DispatchQueue) async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let resume = SpacesOneShotContinuation(continuation)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: resume.resume(returning: ())
                    case .waiting(let error):
                        // NWConnection treats a refused connect as retryable and would redial forever;
                        // a tunnel dial must fail fast instead so the caller can report it.
                        resume.resume(throwing: error)
                    case .failed(let error): resume.resume(throwing: error)
                    case .cancelled: resume.resume(throwing: IOError.cancelled)
                    default: break
                    }
                }
                connection.start(queue: queue)
            }
        }

        public static func send(_ data: Data, on connection: NWConnection) async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let resume = SpacesOneShotContinuation(continuation)
                connection.send(
                    content: data, contentContext: .defaultMessage, isComplete: false,
                    completion: .contentProcessed { error in if let error { resume.resume(throwing: error) } else { resume.resume(returning: ()) } })
            }
        }

        /// Reads until the first newline, returning the line (without the newline) and any bytes that
        /// followed it in the same read. Those trailing bytes are tunnel payload, not framing.
        public static func readLineWithResidual(from connection: NWConnection, accumulated: Data = Data()) async throws -> (
            line: Data, residual: Data
        ) {
            if let newlineIndex = accumulated.firstIndex(of: 0x0A) {
                let line = Data(accumulated[..<newlineIndex])
                let residual = Data(accumulated[accumulated.index(after: newlineIndex)...])
                return (line, residual)
            }
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(line: Data, residual: Data), any Error>) in
                let resume = SpacesOneShotContinuation(continuation)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { content, _, isComplete, error in
                    if let error {
                        resume.resume(throwing: error)
                        return
                    }
                    var next = accumulated
                    if let content, !content.isEmpty { next.append(content) }
                    if next.firstIndex(of: 0x0A) == nil, isComplete {
                        resume.resume(throwing: IOError.closedBeforeResponse)
                        return
                    }
                    Task {
                        do { resume.resume(returning: try await readLineWithResidual(from: connection, accumulated: next)) } catch {
                            resume.resume(throwing: error)
                        }
                    }
                }
            }
        }

        public static func receiveChunk(from connection: NWConnection) async throws -> (data: Data, isComplete: Bool) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(data: Data, isComplete: Bool), any Error>) in
                let resume = SpacesOneShotContinuation(continuation)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { content, _, isComplete, error in
                    if let error {
                        resume.resume(throwing: error)
                        return
                    }
                    resume.resume(returning: (content.map { Data($0) } ?? Data(), isComplete))
                }
            }
        }

        /// Races `operation` against a sleep, throwing `.timedOut` if the sleep wins. Deliberately not a
        /// task group: `NWConnection` callback continuations do not observe task cancellation, and a
        /// throwing task group awaits all of its children before returning, which would turn a timeout
        /// into a permanent hang. The one-shot race resumes exactly once and abandons the loser.
        public static func withTimeout<T: Sendable>(_ timeout: Duration, operation: @escaping @Sendable () async throws -> T) async throws -> T {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
                let resume = SpacesOneShotContinuation(continuation)
                let operationTask = Task { do { resume.resume(returning: try await operation()) } catch { resume.resume(throwing: error) } }
                Task {
                    try? await Task.sleep(for: timeout)
                    resume.resume(throwing: IOError.timedOut)
                    operationTask.cancel()
                }
            }
        }
    }

    /// A continuation guarded so only the first `resume` takes effect, matching the pattern used across
    /// the Device API clients' `NWConnection` callbacks.
    public final class SpacesOneShotContinuation<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, any Error>?

        public init(_ continuation: CheckedContinuation<T, any Error>) { self.continuation = continuation }

        public func resume(returning value: T) {
            lock.lock()
            let continuation = continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(returning: value)
        }

        public func resume(throwing error: any Error) {
            lock.lock()
            let continuation = continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(throwing: error)
        }
    }
#endif
