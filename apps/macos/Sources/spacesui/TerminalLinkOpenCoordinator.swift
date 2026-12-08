#if canImport(AppKit)
    import AppKit
    import CryptoKit
    import Foundation
    import spacesdevicecore
    import spacesterminalcore
    import spacesterminalghostty
    import spacesterminalui

    /// Late-bound holder wiring a terminal pane's Ghostty link handler to its coordinator.
    ///
    /// The pane's `sessionHostProvider` closure (and therefore the mirror view's `onOpenLink`) is
    /// captured when the pane view controller is constructed, but the coordinator can only be built
    /// afterward because it needs the pane's view for its banner. This box is captured by that closure
    /// up front and its coordinator is filled in once both exist. The reference is `weak` so the box
    /// (retained by the long-lived host/view) never keeps a torn-down coordinator alive.
    @MainActor final class TerminalLinkOpenHandlerBox {
        weak var coordinator: TerminalLinkOpenCoordinator?
        func open(_ candidates: [String], kind: GhosttyActionEvent.OpenURLKind) { coordinator?.openLink(candidates, kind: kind) }
    }

    /// Per-pane router for terminal link clicks on macOS. One instance per terminal pane, owned by the
    /// pane's `TerminalPaneContentController`.
    ///
    /// A hyperlink the program put in the output (OSC 8) is untrusted text, so it passes
    /// `SpacesUntrustedTerminalLink` before routing, exactly as Ghostty's own app treats it: a web, mail or
    /// Spaces terminal link and a vetted `file://` link continue to the routing below, any other scheme asks
    /// first, and a malformed, unsafe or unvetted-file target is refused with a notice. A link Ghostty
    /// detected in the text itself keeps the open-anything rule below, since the user can read the target.
    ///
    /// Routing of a raw clicked string (via `SpacesDeviceTerminalLinkClassifier.route(for:)`):
    /// - web URL: opened in the default browser through the artifact registry.
    /// - loopback URL: on the local device it opens normally; on a remote device the viewing Mac forwards its
    ///   own `localhost:<port>` to the session host's port and opens the URL unchanged (rewritten to the
    ///   local port only when the user picked another one after a clash). A port nothing listens on, or a
    ///   local port already in use, is explained in the banner instead of opening a page that cannot load.
    /// - file link on the local device: resolved and opened directly with no daemon round trip and no
    ///   type/path restrictions, deliberately preserving macOS "open anything local" semantics.
    /// - file link on a remote device: resolved and fetched over the Device API into a temp cache, then
    ///   opened by artifact category. A second click supersedes an in-flight fetch.
    /// - `spaces://terminal/…` deep link: focused in-app through the host's shared handler (same path as
    ///   the OS URL handler), so a click never leaves the app. An unqualified link (no `?device=`) means
    ///   "the device this text came from": remote daemons always print same-device links unqualified
    ///   because a device can't know the client-side id it is paired under, so on a remote pane the link
    ///   is stamped with the pane's own device before routing.
    @MainActor final class TerminalLinkOpenCoordinator {
        private struct LinkOpenError: LocalizedError {
            let message: String
            var errorDescription: String? { message }
        }

        /// The viewing device's name in the clash sentence.
        static let thisDeviceName = "this Mac"

        private let sessionID: String
        private let deviceID: String
        private let isLocalDevice: Bool
        private let workingDirectoryProvider: @MainActor () -> String?
        private let requestSender: RemoteGhosttyTerminalServiceRequestSender
        private let registry: TerminalArtifactHandlerRegistry
        private let banner: any TerminalPaneBannerPresenting
        private let untrustedLinkPresenter: any UntrustedTerminalLinkPresenting
        /// Focuses a clicked `spaces://terminal/…` session in-app (no OS round trip). The host
        /// (`AppKitController`) owns the same device-resolution + focus path the URL handler uses, so
        /// both entry points share one behavior and one other-device alert.
        private let openSpacesTerminalLink: @MainActor (SpacesTerminalDeepLink) -> Void
        /// Forwards this session's device's loopback `remotePort` to this Mac (the same local port, or
        /// `localPort` when the user picked one) and reports what came of it. Owned by the app so a
        /// second click, from any pane, reuses the forward.
        private let forwardRemotePort: @MainActor (_ remotePort: Int, _ localPort: Int?) async -> SpacesPortForwardOutcome
        /// Opens the Ports pane, for the clash notice's "Show ports".
        private let showPorts: @MainActor () -> Void

        /// Bumped on every click. An async fetch captures the value at its start and abandons its result
        /// if a newer click has since superseded it, so a stale resolve/download never opens a file or
        /// updates the banner after the user moved on.
        private var generation: UInt64 = 0
        private nonisolated(unsafe) var activeTask: Task<Void, Never>?

        /// Every task this coordinator has spawned and not yet finished, keyed by a token minted
        /// before the task exists (so the task never has to reference its own `Task` handle from
        /// inside its own closure — the classic self-referencing-`var` pattern is what Swift 6
        /// strict concurrency flags as a data race) and removed in a `defer` when the body returns.
        /// `activeTask` remains the *current* fetch for `cancelActiveOpen()`'s purposes, but a fetch
        /// a newer click has superseded stays in this dictionary — no longer "active", but not yet
        /// finished — until its own late completion actually runs its course (discarding its result
        /// via `isCurrent`, per the class doc). `drainActiveWorkForTesting()` awaits this dictionary
        /// down to empty, so a test can assert on final state deterministically instead of guessing
        /// a settle window for a cancelled late finisher.
        private var inFlightOpenTasks: [UUID: Task<Void, Never>] = [:]

        /// The temp-directory GC is a whole-app concern, not a per-pane one, so it runs once per launch.
        @MainActor private static var didRunCacheGC = false

        private static var cacheDirectory: URL {
            FileManager.default.temporaryDirectory.appendingPathComponent("SpacesTerminalLinkArtifacts", isDirectory: true)
        }

        init(
            sessionID: String, deviceID: String, isLocalDevice: Bool, workingDirectoryProvider: @escaping @MainActor () -> String?,
            requestSender: @escaping RemoteGhosttyTerminalServiceRequestSender, registry: TerminalArtifactHandlerRegistry = .defaultRegistry(),
            banner: any TerminalPaneBannerPresenting, openSpacesTerminalLink: @escaping @MainActor (SpacesTerminalDeepLink) -> Void,
            forwardRemotePort: @escaping @MainActor (_ remotePort: Int, _ localPort: Int?) async -> SpacesPortForwardOutcome,
            showPorts: @escaping @MainActor () -> Void,
            untrustedLinkPresenter: any UntrustedTerminalLinkPresenting = UntrustedTerminalLinkAlertPresenter()
        ) {
            self.sessionID = sessionID
            self.deviceID = deviceID
            self.isLocalDevice = isLocalDevice
            self.workingDirectoryProvider = workingDirectoryProvider
            self.requestSender = requestSender
            self.registry = registry
            self.banner = banner
            self.openSpacesTerminalLink = openSpacesTerminalLink
            self.forwardRemotePort = forwardRemotePort
            self.showPorts = showPorts
            self.untrustedLinkPresenter = untrustedLinkPresenter
        }

        // No isolation assumption: the last release can land off-main when an async caller holds
        // the final reference, and `MainActor.assumeIsolated` in deinit traps there (the
        // TerminalPaneBanner CI SIGTRAP pattern). `Task.cancel()` is thread-safe and deinit has
        // exclusive access to self, so `activeTask` is declared `nonisolated(unsafe)`.
        deinit { activeTask?.cancel() }

        // MARK: - Routing

        /// `clickedLinks` are candidates in preference order. More than one means the click landed on a
        /// path the program wrapped itself, whose rejoined form comes first (see `TerminalHardWrappedLink`);
        /// the candidates are all file links, because `TerminalHardWrappedLink` rejects a join that is
        /// URL-shaped and strips a `:line` suffix only from a link that is not. The first that exists is
        /// opened.
        func openLink(_ clickedLinks: [String], kind: GhosttyActionEvent.OpenURLKind = .unknown) {
            // Every click supersedes any in-flight fetch and clears its banner before routing anew.
            cancelActiveOpen()
            guard let clickedLink = clickedLinks.first else { return }
            var rawLink = clickedLink
            if kind == .osc8 {
                guard let vetted = linkAfterUntrustedPolicy(clickedLink) else { return }
                rawLink = vetted
            }
            guard let route = SpacesDeviceTerminalLinkClassifier.route(for: rawLink) else { return }
            switch route {
            case .webURL(let url): _ = registry.open(url, as: .webURL)
            case .loopbackURL(let url): if isLocalDevice { _ = registry.open(url, as: .webURL) } else { startRemoteLoopbackOpen(url, localPort: nil) }
            case .fileLink(let raw):
                let candidates = [raw] + clickedLinks.dropFirst()
                if isLocalDevice { openLocalFileLink(candidates) } else { startRemoteFileOpen(candidates) }
            case .spacesTerminal(let link): openSpacesTerminalLink(qualifiedDeepLink(link))
            }
        }

        /// The link to route after the untrusted-link policy, or nil when the policy already dealt with it
        /// (opened it through the system handler, asked the user first, or refused it).
        ///
        /// A file link's checks run where the file lives: on this Mac for a local session, which also
        /// replaces the link with the symlink-resolved path that was checked; for a session on another
        /// device only the link's shape is checked here and that device's link resolver checks the file
        /// before anything is fetched.
        private func linkAfterUntrustedPolicy(_ rawLink: String) -> String? {
            let link = SpacesUntrustedTerminalLink(rawLink)
            let fileLocation: SpacesUntrustedTerminalLink.FileLocation = isLocalDevice ? .thisDevice : .anotherDevice
            switch link.decision(fileLocation: fileLocation) {
            case .deny(let reason):
                untrustedLinkPresenter.presentBlock(reason: reason, displayString: link.displayString(fileLocation: fileLocation))
                return nil
            case .confirm(let url):
                let registry = registry
                untrustedLinkPresenter.presentConfirmation(for: url, displayString: link.displayString(fileLocation: fileLocation)) {
                    registry.open(url, as: .systemURL)
                }
                return nil
            case .allow(let url):
                // The classifier routes only web, file and Spaces links; mail goes to the system handler.
                if url.scheme?.lowercased() == "mailto" {
                    _ = registry.open(url, as: .systemURL)
                    return nil
                }
                return url.isFileURL ? url.absoluteString : rawLink
            }
        }

        /// Qualifies a clicked terminal deep link with the device the clicked text came from. An
        /// unqualified `spaces://terminal/<id>` (no `?device=`) means "this pane's device": remote
        /// daemons print same-device links unqualified because a device can't know the client-side id it
        /// is paired under. An explicit qualifier is always honored, and on a local pane a nil qualifier
        /// already resolves to this Mac, so only a remote pane's unqualified link needs stamping.
        private func qualifiedDeepLink(_ link: SpacesTerminalDeepLink) -> SpacesTerminalDeepLink {
            guard link.deviceID == nil, !isLocalDevice else { return link }
            return SpacesTerminalDeepLink(sessionID: link.sessionID, deviceID: deviceID)
        }

        /// Cancels any in-flight remote fetch, invalidates its generation, and hides the banner.
        /// Called on each new click, on the banner's Cancel affordance, and on pane teardown.
        func cancelActiveOpen() {
            generation &+= 1
            activeTask?.cancel()
            activeTask = nil
            banner.dismiss()
        }

        // MARK: - Local files

        private func openLocalFileLink(_ candidates: [String]) {
            // No daemon round trip and no type/path restrictions: opening a local file preserves macOS
            // "open anything" semantics (a `.swift` path opens the user's editor, a `.png` opens Preview,
            // etc.), so the coordinator only expands the path and confirms the file is there.
            let workingDirectory = workingDirectoryProvider()
            let urls = candidates.compactMap { GhosttyTerminalLinkOpener.resolvedURL(for: $0, workingDirectory: workingDirectory) }
            guard let firstURL = urls.first else {
                banner.showError("Couldn't resolve “\(candidates[0])”.")
                return
            }
            guard let url = urls.first(where: { !$0.isFileURL || FileManager.default.fileExists(atPath: $0.path) }) else {
                banner.showError("File not found: \(SpacesUntrustedTerminalLink.escapingUnsafeCharacters(firstURL.lastPathComponent))")
                return
            }
            _ = registry.openLocalFile(at: url)
        }

        // MARK: - Remote loopback

        private func startRemoteLoopbackOpen(_ url: URL, localPort: Int?) {
            let generationAtStart = generation
            let remotePort = url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
            banner.showProgress(message: "Forwarding port \(remotePort)…", onCancel: { [weak self] in self?.cancelActiveOpen() })
            let taskID = UUID()
            let task = Task { @MainActor [weak self] in
                defer { self?.inFlightOpenTasks[taskID] = nil }
                guard let outcome = await self?.forwardRemotePort(remotePort, localPort) else { return }
                self?.finishRemoteLoopbackOpen(url, outcome: outcome, generation: generationAtStart)
            }
            inFlightOpenTasks[taskID] = task
            activeTask = task
        }

        private func finishRemoteLoopbackOpen(_ url: URL, outcome: SpacesPortForwardOutcome, generation generationAtStart: UInt64) {
            guard generation == generationAtStart else { return }
            switch outcome {
            case .forwarded(let forward):
                _ = registry.open(forward.rewritten(url), as: .webURL)
                finishSuccess(generation: generationAtStart)
            case .nothingListening(let deviceName, let remotePort):
                activeTask = nil
                banner.showNotice(SpacesPortForwardOutcome.nothingListeningMessage(deviceName: deviceName, remotePort: remotePort))
            case .localPortInUse(let clash):
                activeTask = nil
                var actions: [TerminalPaneBannerAction] = []
                if let suggested = clash.suggestedLocalPort {
                    actions.append(
                        TerminalPaneBannerAction(title: "Use \(suggested) instead") { [weak self] in
                            self?.startRemoteLoopbackOpen(url, localPort: suggested)
                        })
                }
                actions.append(TerminalPaneBannerAction(title: "Show ports") { [weak self] in self?.showPorts() })
                banner.showNotice(clash.message(thisDevice: Self.thisDeviceName), actions: actions)
            case .failed(let message): finishWithError(message, generation: generationAtStart)
            }
        }

        // MARK: - Remote files

        private func startRemoteFileOpen(_ candidates: [String]) {
            let generationAtStart = generation
            banner.showProgress(message: "Resolving link…", onCancel: { [weak self] in self?.cancelActiveOpen() })
            startCacheGCIfNeeded()
            let taskID = UUID()
            let task = Task { @MainActor [weak self] in
                defer { self?.inFlightOpenTasks[taskID] = nil }
                await self?.performRemoteFileOpen(candidates, generation: generationAtStart)
            }
            inFlightOpenTasks[taskID] = task
            activeTask = task
        }

        /// Awaits every task this coordinator has in flight: the current fetch, any fetch a newer
        /// click has since cancelled and superseded (`Task.value` on a cancelled task still awaits
        /// its actual completion, so a late finisher unblocked well after being cancelled is not
        /// still running once this returns), and the one-time cache GC. Loops because draining one
        /// task can let another appear in the meantime (a new click while draining). Returns once no
        /// task remains — the seam a test drains after a click instead of polling the recorder/banner
        /// against a settle window.
        func drainActiveWorkForTesting() async { while let (_, task) = inFlightOpenTasks.first { await task.value } }

        /// Resolves each candidate on the session's host in order and stops at the first that resolves, so
        /// a rejoined wrapped path that is not a file there falls through to the link as matched. Only the
        /// host refusing a candidate moves on: a transport failure or a response without link details
        /// would fail the next candidate the same way, so it ends the attempt with its own error. When
        /// every candidate is refused, the first candidate's refusal is the one shown.
        private func performRemoteFileOpen(_ candidates: [String], generation generationAtStart: UInt64) async {
            let sessionID = self.sessionID
            let sender = self.requestSender

            var resolved: TerminalServiceTerminalLinkMetadata?
            var firstRefusal: String?
            for raw in candidates {
                let resolveResult = await Self.send(
                    TerminalServiceRequest(command: .resolveTerminalLink(.init(sessionID: sessionID, terminalLink: raw))), using: sender)
                guard isCurrent(generationAtStart) else { return }
                switch resolveResult {
                case .failure(let error):
                    finishWithError(error.localizedDescription, generation: generationAtStart)
                    return
                case .success(let response):
                    guard response.ok else {
                        firstRefusal = firstRefusal ?? response.message
                        continue
                    }
                    guard let metadata = response.terminalLinkMetadata else {
                        finishWithError("The session's host didn't return link details.", generation: generationAtStart)
                        return
                    }
                    resolved = metadata
                }
                break
            }
            guard let metadata = resolved else {
                finishWithError(firstRefusal ?? "The link couldn't be resolved.", generation: generationAtStart)
                return
            }

            // The route already caught web URLs, so a resolved external URL is not expected here; honor it
            // anyway by opening it in the browser, since that is the only thing an external result allows.
            if metadata.source == SpacesDeviceTerminalLinkSource.externalURL.rawValue {
                if let externalURL = metadata.externalURL, let url = URL(string: externalURL) {
                    _ = registry.open(url, as: .webURL)
                    finishSuccess(generation: generationAtStart)
                } else {
                    finishWithError("The link points to an external address that couldn't be opened.", generation: generationAtStart)
                }
                return
            }

            let cacheURL: URL
            do { cacheURL = try makeCacheURL(for: metadata) } catch {
                finishWithError(error.localizedDescription, generation: generationAtStart)
                return
            }

            if isCacheHit(cacheURL, metadata: metadata) {
                openArtifact(at: cacheURL, metadata: metadata)
                finishSuccess(generation: generationAtStart)
                return
            }

            banner.showProgress(message: "Fetching \(metadata.displayName)…", onCancel: { [weak self] in self?.cancelActiveOpen() })

            let temporaryURL = temporaryCacheURL(for: cacheURL)
            var didMoveTemporaryFile = false
            defer { if !didMoveTemporaryFile { try? FileManager.default.removeItem(at: temporaryURL) } }
            do {
                try await Self.downloadArtifact(
                    sessionID: sessionID, linkID: metadata.id, expectedByteCount: metadata.byteCount, to: temporaryURL, using: sender)
            } catch {
                guard isCurrent(generationAtStart) else { return }
                // A cancelled transfer was already superseded by a newer click (which owns the banner now).
                if error is CancellationError { return }
                finishWithError(error.localizedDescription, generation: generationAtStart)
                return
            }

            guard isCurrent(generationAtStart) else { return }
            do {
                try? FileManager.default.removeItem(at: cacheURL)
                try FileManager.default.moveItem(at: temporaryURL, to: cacheURL)
                didMoveTemporaryFile = true
            } catch {
                finishWithError(error.localizedDescription, generation: generationAtStart)
                return
            }
            openArtifact(at: cacheURL, metadata: metadata)
            finishSuccess(generation: generationAtStart)
        }

        private func openArtifact(at url: URL, metadata: TerminalServiceTerminalLinkMetadata) {
            if let kindRaw = metadata.artifactKind, let kind = SpacesDeviceTerminalLinkArtifactKind(rawValue: kindRaw) {
                _ = registry.open(url, as: TerminalArtifactCategory(kind: kind))
            } else {
                // Unknown or missing kind: fall back to extension-based classification (open-anything).
                _ = registry.openLocalFile(at: url)
            }
        }

        // MARK: - Completion helpers

        private func isCurrent(_ generationAtStart: UInt64) -> Bool { generation == generationAtStart && !Task.isCancelled }

        private func finishSuccess(generation generationAtStart: UInt64) {
            guard generation == generationAtStart else { return }
            activeTask = nil
            banner.dismiss()
        }

        private func finishWithError(_ message: String, generation generationAtStart: UInt64) {
            guard generation == generationAtStart else { return }
            activeTask = nil
            banner.showError(message)
        }

        // MARK: - Cache

        private func makeCacheURL(for metadata: TerminalServiceTerminalLinkMetadata) throws -> URL {
            try FileManager.default.createDirectory(at: Self.cacheDirectory, withIntermediateDirectories: true)
            let fallbackExtension = URL(fileURLWithPath: metadata.displayName).pathExtension
            let fileExtension = SpacesDeviceTerminalLinkClassifier.preferredFilenameExtension(
                contentType: metadata.contentType, fallback: fallbackExtension)
            // The daemon-generated link id carries the canonical path plus file freshness fields, so a
            // same-size rewrite resolves to a different cache entry instead of hitting stale bytes.
            let identity = Data("\(deviceID)|\(sessionID)|\(metadata.id)".utf8)
            let digest = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
            return Self.cacheDirectory.appendingPathComponent("\(digest).\(fileExtension)")
        }

        private func temporaryCacheURL(for cacheURL: URL) -> URL {
            cacheURL.deletingLastPathComponent().appendingPathComponent(".\(cacheURL.lastPathComponent).\(UUID().uuidString).download")
        }

        private func isCacheHit(_ url: URL, metadata: TerminalServiceTerminalLinkMetadata) -> Bool {
            // The cache path is keyed by `metadata.id`; the size check only confirms the cached file is
            // complete for that freshness-keyed artifact.
            let byteCount = metadata.byteCount
            guard let byteCount, byteCount >= 0 else { return false }
            guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64 else { return false }
            return size == byteCount
        }

        /// Removes cached artifacts older than 24h, once per app run. Mirrors the iOS preview-cache GC but
        /// stays local to the coordinator. Runs off the main actor since it scans the temp directory.
        ///
        /// Folded into `inFlightOpenTasks` the same way as a fetch, so `drainActiveWorkForTesting()` also
        /// accounts for it on the one run where it actually fires — unlike a bare `Task.detached` that no
        /// one awaits, which would make this the one genuinely fire-and-forget task in this file, since
        /// the download/chunk-read detached tasks elsewhere are all immediately `await`ed by their caller.
        private func startCacheGCIfNeeded() {
            guard !Self.didRunCacheGC else { return }
            Self.didRunCacheGC = true
            let directory = Self.cacheDirectory
            let taskID = UUID()
            let task = Task { @MainActor [weak self] in
                defer { self?.inFlightOpenTasks[taskID] = nil }
                await Task.detached(priority: .utility) {
                    guard
                        let files = try? FileManager.default.contentsOfDirectory(
                            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
                    else { return }
                    let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
                    for file in files {
                        let values = try? file.resourceValues(forKeys: [.contentModificationDateKey])
                        guard let modifiedAt = values?.contentModificationDate, modifiedAt < cutoff else { continue }
                        try? FileManager.default.removeItem(at: file)
                    }
                }.value
            }
            inFlightOpenTasks[taskID] = task
        }

        // MARK: - Device API

        /// The request sender does blocking pinned-TLS I/O, so every call runs on a dedicated thread
        /// rather than the main actor or the Swift cooperative pool: a pool thread parked in that I/O
        /// must never be the only thing standing between the pool and a deadlock (issue #611).
        private static func send(_ request: TerminalServiceRequest, using sender: @escaping RemoteGhosttyTerminalServiceRequestSender) async
            -> Result<TerminalServiceResponse, Error>
        {
            do { return .success(try await SpacesBlockingIOThread.run(name: "spaces.terminal-link.send") { try sender(request) }) } catch {
                return .failure(error)
            }
        }

        /// Runs off the main actor (nonisolated) so the chunk-reader closure handed to the shared
        /// transfer helper is not main-actor-isolated. Honors `Task` cancellation via the helper.
        private nonisolated static func downloadArtifact(
            sessionID: String, linkID: String, expectedByteCount: Int64?, to destination: URL,
            using sender: @escaping RemoteGhosttyTerminalServiceRequestSender
        ) async throws {
            try await SpacesDeviceTerminalLinkChunkTransfer.download(linkID: linkID, expectedByteCount: expectedByteCount, to: destination) {
                offset, limit in try await readChunk(sessionID: sessionID, linkID: linkID, offset: offset, limit: limit, using: sender)
            }
        }

        private static func readChunk(
            sessionID: String, linkID: String, offset: Int64, limit: Int, using sender: @escaping RemoteGhosttyTerminalServiceRequestSender
        ) async throws -> SpacesDeviceTerminalLinkChunk {
            let response = try await SpacesBlockingIOThread.run(name: "spaces.terminal-link.read-chunk") {
                try sender(
                    TerminalServiceRequest(
                        command: .readTerminalLinkChunk(.init(sessionID: sessionID, terminalLinkID: linkID, offset: offset, limit: limit))))
            }
            guard response.ok else { throw LinkOpenError(message: response.message) }
            guard let wire = response.terminalLinkChunk else { throw LinkOpenError(message: "The session's host returned no data for the link.") }
            return SpacesDeviceTerminalLinkChunk(
                linkID: wire.linkID, offset: wire.offset, byteCount: wire.byteCount, isFinal: wire.isFinal, base64Data: wire.base64Data)
        }
    }
#endif
