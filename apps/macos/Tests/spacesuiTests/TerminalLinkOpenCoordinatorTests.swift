import Foundation
import Testing
import spacesdevicecore
import spacesterminalcore
import spacesterminalghostty
import spacesterminalui

@testable import spacesui

/// Exercises `TerminalLinkOpenCoordinator`'s routing of clicked terminal links: web/loopback/local/remote
/// dispatch, the remote fetch-and-open flow with its cache, and click supersession. The coordinator's
/// three collaborators are faked — a recording banner (`TerminalPaneBannerPresenting`), a recording
/// artifact registry (real `TerminalArtifactHandlerRegistry` with capturing handlers), and a scripted
/// request sender — so no AppKit view tree, browser, or Device API connection is involved.
@MainActor struct TerminalLinkOpenCoordinatorTests {
    // MARK: - Fakes

    @MainActor private final class RecordingBanner: TerminalPaneBannerPresenting {
        var progressMessages: [String] = []
        var errorMessages: [String] = []
        var noticeMessages: [String] = []
        var actionNotices: [(message: String, actions: [TerminalPaneBannerAction])] = []
        var dismissCount = 0
        private(set) var lastCancel: (@MainActor () -> Void)?

        func showProgress(message: String, onCancel: @escaping @MainActor () -> Void) {
            progressMessages.append(message)
            lastCancel = onCancel
        }
        func showError(_ message: String) { errorMessages.append(message) }
        func showNotice(_ message: String) { noticeMessages.append(message) }
        func showNotice(_ message: String, actions: [TerminalPaneBannerAction]) { actionNotices.append((message, actions)) }
        func dismiss() { dismissCount += 1 }
        // The link coordinator never touches the pane's own persistent notice; these exist only to
        // satisfy the protocol.
        func showPersistent(_: TerminalPaneBannerNotice, action _: TerminalPaneBannerAction?) {}
        func clearPersistent() {}
        func flash() {}
    }

    @MainActor private final class RecordingUntrustedLinkPresenter: UntrustedTerminalLinkPresenting {
        var confirmations: [(url: URL, displayString: String)] = []
        var blocks: [(reason: SpacesUntrustedTerminalLink.DenialReason, displayString: String)] = []
        private var confirmedOpens: [@MainActor () -> Void] = []

        func presentConfirmation(for url: URL, displayString: String, open: @escaping @MainActor () -> Void) {
            confirmations.append((url, displayString))
            confirmedOpens.append(open)
        }
        func presentBlock(reason: SpacesUntrustedTerminalLink.DenialReason, displayString: String) { blocks.append((reason, displayString)) }

        /// What the user's "Open Link" press does.
        func confirmLastPrompt() { confirmedOpens.last?() }
    }

    @MainActor private final class OpenRecorder {
        struct Open {
            let category: TerminalArtifactCategory?
            let url: URL
        }
        var opens: [Open] = []

        /// Emits once per recorded open, so a test that has to wait for an open awaits the open
        /// itself instead of polling `opens` against a wall clock. Swift Testing runs every suite in
        /// this target concurrently in one process: a stall anywhere in that process spends a poll's
        /// budget while the code under test is simply not being scheduled, which reads as a failure
        /// even though nothing under test misbehaved.
        let opened: AsyncStream<Void>
        private let openedContinuation: AsyncStream<Void>.Continuation

        init() {
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            opened = stream
            openedContinuation = continuation
        }

        private func record(_ open: Open) {
            opens.append(open)
            openedContinuation.yield()
        }

        func makeRegistry() -> TerminalArtifactHandlerRegistry {
            let categories: [TerminalArtifactCategory] = [.image, .video, .pdf, .markdown, .text, .html, .webURL, .systemURL]
            var handlers: [TerminalArtifactCategory: TerminalArtifactHandlerRegistry.Handler] = [:]
            for category in categories {
                handlers[category] = { [weak self] url in
                    self?.record(Open(category: category, url: url))
                    return true
                }
            }
            return TerminalArtifactHandlerRegistry(
                handlers: handlers,
                defaultOpenHandler: { [weak self] url in
                    self?.record(Open(category: nil, url: url))
                    return true
                })
        }
    }

    private final class FakeLinkSender: @unchecked Sendable {
        private let lock = NSLock()
        private var resolveByLink: [String: TerminalServiceResponse] = [:]
        private var throwingLinks: Set<String> = []
        private var chunkByLinkID: [String: TerminalServiceTerminalLinkChunk] = [:]
        private var gatesByLinkID: [String: [DispatchSemaphore]] = [:]
        private var gateEntryByLinkID: [String: AsyncStream<Void>.Continuation] = [:]
        private var resolveCounts = 0
        private var resolvedLinks: [String] = []
        private var chunkCounts: [String: Int] = [:]

        func setResolve(_ response: TerminalServiceResponse, forLink link: String) { lock.withLock { resolveByLink[link] = response } }
        func setResolveThrows(forLink link: String) { lock.withLock { _ = throwingLinks.insert(link) } }
        func setChunk(_ chunk: TerminalServiceTerminalLinkChunk, forLinkID linkID: String) { lock.withLock { chunkByLinkID[linkID] = chunk } }
        /// Holds the next chunk read for `linkID` open until `gate` is signalled, and returns a stream
        /// that emits once that read has entered the hold. A waiting test consumes the stream rather
        /// than polling `chunkCount` against a wall clock, for the reason spelled out on
        /// `OpenRecorder.opened`.
        func setChunkGate(_ gate: DispatchSemaphore, forLinkID linkID: String) -> AsyncStream<Void> {
            let (entered, continuation) = AsyncStream<Void>.makeStream()
            lock.withLock {
                gatesByLinkID[linkID] = [gate]
                gateEntryByLinkID[linkID] = continuation
            }
            return entered
        }
        /// The links the coordinator asked the session's host to resolve, in order.
        var resolveRequests: [String] { lock.withLock { resolvedLinks } }
        func chunkCount(forLinkID linkID: String) -> Int { lock.withLock { chunkCounts[linkID] ?? 0 } }
        func resetChunkCount(forLinkID linkID: String) { lock.withLock { chunkCounts[linkID] = 0 } }

        func send(_ request: TerminalServiceRequest) throws -> TerminalServiceResponse {
            switch request.command {
            case .resolveTerminalLink(let payload):
                let link = payload.terminalLink ?? ""
                let shouldThrow: Bool = lock.withLock {
                    resolveCounts += 1
                    resolvedLinks.append(link)
                    return throwingLinks.contains(link)
                }
                if shouldThrow { throw NSError(domain: "FakeLinkSender", code: 1, userInfo: [NSLocalizedDescriptionKey: "resolve exploded"]) }
                return lock.withLock { resolveByLink[link] } ?? TerminalServiceResponse(ok: false, message: "no resolve scripted for \(link)")
            case .readTerminalLinkChunk(let payload):
                let linkID = payload.terminalLinkID ?? ""
                let hold: (gate: DispatchSemaphore, entered: AsyncStream<Void>.Continuation?)? = lock.withLock {
                    chunkCounts[linkID, default: 0] += 1
                    guard var gates = gatesByLinkID[linkID], !gates.isEmpty else { return nil }
                    let gate = gates.removeFirst()
                    gatesByLinkID[linkID] = gates
                    return (gate, gateEntryByLinkID.removeValue(forKey: linkID))
                }
                if let hold {
                    // Announce the hold before entering it, so a waiting test hears about the
                    // outstanding read from the read itself.
                    hold.entered?.yield()
                    hold.entered?.finish()
                    // Blocking is only safe because the coordinator runs every transport call on a
                    // dedicated thread of its own, so this parks that thread and nothing else. A gate
                    // that parked a Swift cooperative-pool thread would take a slot out of a pool
                    // that is one thread per core with no reserve, and the fetch task that has to
                    // reach this very read could then never be scheduled at all.
                    hold.gate.wait()
                }
                guard let chunk = lock.withLock({ chunkByLinkID[linkID] }) else {
                    return TerminalServiceResponse(ok: false, message: "no chunk scripted for \(linkID)")
                }
                return TerminalServiceResponse(ok: true, message: "", terminalLinkChunk: chunk)
            default: return TerminalServiceResponse(ok: false, message: "unexpected command \(request.command.name)")
            }
        }
    }

    /// Scripts what the app's forward manager answers and records what the coordinator asked of it.
    @MainActor private final class FakePorts {
        var outcomes: [SpacesPortForwardOutcome] = []
        private(set) var requests: [(remotePort: Int, localPort: Int?)] = []
        var showPortsCount = 0

        func forward(remotePort: Int, localPort: Int?) async -> SpacesPortForwardOutcome {
            requests.append((remotePort, localPort))
            return outcomes.isEmpty ? .failed("unscripted") : outcomes.removeFirst()
        }
    }

    // MARK: - Helpers

    private func makeCoordinator(
        isLocalDevice: Bool, workingDirectory: String? = nil, sender: FakeLinkSender = FakeLinkSender(), banner: RecordingBanner,
        recorder: OpenRecorder, sessionID: String = "session-\(UUID().uuidString)", deviceID: String? = nil,
        onSpacesTerminalLink: @escaping @MainActor (SpacesTerminalDeepLink) -> Void = { _ in }, ports: FakePorts = FakePorts(),
        untrustedLinkPresenter: any UntrustedTerminalLinkPresenting = RecordingUntrustedLinkPresenter()
    ) -> TerminalLinkOpenCoordinator {
        TerminalLinkOpenCoordinator(
            sessionID: sessionID, deviceID: deviceID ?? (isLocalDevice ? "local" : "remote-\(UUID().uuidString)"), isLocalDevice: isLocalDevice,
            workingDirectoryProvider: { workingDirectory }, requestSender: { [sender] request in try sender.send(request) },
            registry: recorder.makeRegistry(), banner: banner, openSpacesTerminalLink: onSpacesTerminalLink,
            forwardRemotePort: { remotePort, localPort in await ports.forward(remotePort: remotePort, localPort: localPort) },
            showPorts: { ports.showPortsCount += 1 }, untrustedLinkPresenter: untrustedLinkPresenter)
    }

    private func metadata(
        id: String, source: SpacesDeviceTerminalLinkSource = .localFile, displayName: String, contentType: String?, artifactKind: String?,
        byteCount: Int64?, externalURL: String? = nil, originalLink: String = "link"
    ) -> TerminalServiceTerminalLinkMetadata {
        TerminalServiceTerminalLinkMetadata(
            id: id, source: source.rawValue, originalLink: originalLink, displayName: displayName, contentType: contentType,
            artifactKind: artifactKind, byteCount: byteCount, externalURL: externalURL)
    }

    /// Awaits one event from `events`, bounded so a coordinator that never produces it fails by name
    /// instead of hanging. An unbounded `next()` would suspend forever, leave the gate below closed,
    /// and let CI kill the whole process at its silence watchdog with no failed condition to read.
    ///
    /// The bound sits far above any plausible scheduling stall rather than near one. Swift Testing
    /// runs every suite in this target concurrently in one process, and a stall there (a captive main
    /// actor, a blocked stdout write) has already cost this suite more than half a minute of wall
    /// clock while the code under test was simply not being scheduled. The bound is here to turn a
    /// hang into a diagnosable failure, not to police how quickly the event arrives.
    private func awaitEvent(
        _ events: AsyncStream<Void>, _ description: String, timeout: Duration = .seconds(120), sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        let arrived = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var iterator = events.makeAsyncIterator()
                return await iterator.next() != nil
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        if !arrived { Issue.record("timed out after \(timeout) waiting for \(description)", sourceLocation: sourceLocation) }
    }

    // MARK: - Synchronous routes

    @Test func webURLRoutesToBrowserHandler() {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let coordinator = makeCoordinator(isLocalDevice: false, banner: banner, recorder: recorder)

        coordinator.openLink(["https://example.com/report"])

        #expect(recorder.opens.count == 1)
        #expect(recorder.opens.first?.category == .webURL)
        #expect(recorder.opens.first?.url.absoluteString == "https://example.com/report")
        #expect(banner.errorMessages.isEmpty)
        #expect(banner.noticeMessages.isEmpty)
    }

    @Test func loopbackURLOnLocalDeviceOpensWithoutRequest() {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let sender = FakeLinkSender()
        let coordinator = makeCoordinator(isLocalDevice: true, sender: sender, banner: banner, recorder: recorder)

        coordinator.openLink(["http://localhost:3000/app"])

        #expect(recorder.opens.first?.category == .webURL)
        #expect(recorder.opens.first?.url.absoluteString == "http://localhost:3000/app")
        #expect(banner.noticeMessages.isEmpty)
    }

    private static let devbox = SpacesPortForwardKey(deviceID: "devbox", remotePort: 8080)

    @Test func loopbackURLOnRemoteDeviceForwardsThePortAndOpensTheURLUnchanged() async {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let ports = FakePorts()
        ports.outcomes = [.forwarded(SpacesPortForward(key: Self.devbox, deviceName: "devbox", localPort: 8080))]
        let coordinator = makeCoordinator(isLocalDevice: false, banner: banner, recorder: recorder, ports: ports)

        coordinator.openLink(["http://127.0.0.1:8080/app?x=1"])
        await coordinator.drainActiveWorkForTesting()

        #expect(ports.requests.map(\.remotePort) == [8080])
        #expect(ports.requests.first?.localPort == nil)
        #expect(recorder.opens.map(\.category) == [.webURL])
        #expect(recorder.opens.first?.url.absoluteString == "http://127.0.0.1:8080/app?x=1")
        #expect(banner.errorMessages.isEmpty && banner.noticeMessages.isEmpty && banner.actionNotices.isEmpty)
    }

    @Test func loopbackURLWithoutAPortForwardsTheSchemesDefaultPort() async {
        let ports = FakePorts()
        ports.outcomes = [.nothingListening(deviceName: "devbox", remotePort: 80), .nothingListening(deviceName: "devbox", remotePort: 443)]
        let coordinator = makeCoordinator(isLocalDevice: false, banner: RecordingBanner(), recorder: OpenRecorder(), ports: ports)

        coordinator.openLink(["http://localhost/"])
        await coordinator.drainActiveWorkForTesting()
        coordinator.openLink(["https://localhost/"])
        await coordinator.drainActiveWorkForTesting()

        #expect(ports.requests.map(\.remotePort) == [80, 443])
    }

    @Test func aForwardOnAnotherLocalPortOpensTheURLRewrittenToIt() async {
        let recorder = OpenRecorder()
        let ports = FakePorts()
        ports.outcomes = [.forwarded(SpacesPortForward(key: Self.devbox, deviceName: "devbox", localPort: 8081))]
        let coordinator = makeCoordinator(isLocalDevice: false, banner: RecordingBanner(), recorder: recorder, ports: ports)

        coordinator.openLink(["http://localhost:8080/docs#intro"])
        await coordinator.drainActiveWorkForTesting()

        #expect(recorder.opens.first?.url.absoluteString == "http://localhost:8081/docs#intro")
    }

    @Test func aPortNothingListensOnShowsTheIdleNoticeAndOpensNothing() async {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let ports = FakePorts()
        ports.outcomes = [.nothingListening(deviceName: "devbox", remotePort: 9000)]
        let coordinator = makeCoordinator(isLocalDevice: false, banner: banner, recorder: recorder, ports: ports)

        coordinator.openLink(["http://localhost:9000/"])
        await coordinator.drainActiveWorkForTesting()

        #expect(banner.noticeMessages == ["Nothing is listening on port 9000 on devbox."])
        #expect(recorder.opens.isEmpty)
    }

    @Test func aLocalPortClashOffersTheNextPortAndShowPorts() async {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let ports = FakePorts()
        let clash = SpacesPortForwardClash(
            key: Self.devbox, deviceName: "devbox", localPort: 8080, holder: .process("node (spaces / main / web)"), suggestedLocalPort: 8081)
        ports.outcomes = [.localPortInUse(clash), .forwarded(SpacesPortForward(key: Self.devbox, deviceName: "devbox", localPort: 8081))]
        let coordinator = makeCoordinator(isLocalDevice: false, banner: banner, recorder: recorder, ports: ports)

        coordinator.openLink(["http://localhost:8080/"])
        await coordinator.drainActiveWorkForTesting()

        #expect(recorder.opens.isEmpty)
        let notice = banner.actionNotices.first
        #expect(notice?.message == "Port 8080 is already in use on this Mac by node (spaces / main / web), so devbox's 8080 can't open here.")
        #expect(notice?.actions.map(\.title) == ["Use 8081 instead", "Show ports"])

        notice?.actions[0].handler()
        await coordinator.drainActiveWorkForTesting()
        #expect(ports.requests.map(\.localPort) == [nil, 8081])
        #expect(recorder.opens.first?.url.absoluteString == "http://localhost:8081/")

        notice?.actions[1].handler()
        #expect(ports.showPortsCount == 1)
    }

    @Test func aClashWithNoFreePortOffersOnlyShowPorts() async {
        let banner = RecordingBanner()
        let ports = FakePorts()
        ports.outcomes = [
            .localPortInUse(
                SpacesPortForwardClash(key: Self.devbox, deviceName: "devbox", localPort: 8080, holder: .unknown, suggestedLocalPort: nil))
        ]
        let coordinator = makeCoordinator(isLocalDevice: false, banner: banner, recorder: OpenRecorder(), ports: ports)

        coordinator.openLink(["http://localhost:8080/"])
        await coordinator.drainActiveWorkForTesting()

        #expect(banner.actionNotices.first?.actions.map(\.title) == ["Show ports"])
    }

    @Test func aFailedForwardShowsTheError() async {
        let banner = RecordingBanner()
        let ports = FakePorts()
        ports.outcomes = [.failed("devbox is unreachable.")]
        let coordinator = makeCoordinator(isLocalDevice: false, banner: banner, recorder: OpenRecorder(), ports: ports)

        coordinator.openLink(["http://localhost:8080/"])
        await coordinator.drainActiveWorkForTesting()

        #expect(banner.errorMessages == ["devbox is unreachable."])
    }

    @Test func spacesTerminalDeepLinkRoutesToInAppHandlerWithoutOpeningArtifact() {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        var routed: [SpacesTerminalDeepLink] = []
        let coordinator = makeCoordinator(isLocalDevice: true, banner: banner, recorder: recorder, onSpacesTerminalLink: { routed.append($0) })

        coordinator.openLink(["spaces://terminal/session-1?device=device-9"])

        #expect(routed == [SpacesTerminalDeepLink(sessionID: "session-1", deviceID: "device-9")])
        #expect(recorder.opens.isEmpty)
        #expect(banner.errorMessages.isEmpty)
        #expect(banner.noticeMessages.isEmpty)
    }

    @Test func remotePaneQualifiesUnqualifiedDeepLinkWithPaneDevice() {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        var routed: [SpacesTerminalDeepLink] = []
        let coordinator = makeCoordinator(
            isLocalDevice: false, banner: banner, recorder: recorder, deviceID: "pane-device", onSpacesTerminalLink: { routed.append($0) })

        // A remote daemon prints same-device links unqualified because it can't know its own paired id.
        coordinator.openLink(["spaces://terminal/session-7"])

        #expect(routed == [SpacesTerminalDeepLink(sessionID: "session-7", deviceID: "pane-device")])
    }

    @Test func remotePaneKeepsExplicitDeepLinkQualifier() {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        var routed: [SpacesTerminalDeepLink] = []
        let coordinator = makeCoordinator(
            isLocalDevice: false, banner: banner, recorder: recorder, deviceID: "pane-device", onSpacesTerminalLink: { routed.append($0) })

        coordinator.openLink(["spaces://terminal/session-7?device=other-device"])

        #expect(routed == [SpacesTerminalDeepLink(sessionID: "session-7", deviceID: "other-device")])
    }

    @Test func localPaneLeavesUnqualifiedDeepLinkNil() {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        var routed: [SpacesTerminalDeepLink] = []
        let coordinator = makeCoordinator(
            isLocalDevice: true, banner: banner, recorder: recorder, deviceID: "local", onSpacesTerminalLink: { routed.append($0) })

        coordinator.openLink(["spaces://terminal/session-7"])

        #expect(routed == [SpacesTerminalDeepLink(sessionID: "session-7", deviceID: nil)])
    }

    // MARK: - OSC 8 hyperlinks (untrusted targets)

    @Test func osc8WebLinkOpensInTheBrowserWithoutAsking() {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let presenter = RecordingUntrustedLinkPresenter()
        let coordinator = makeCoordinator(isLocalDevice: true, banner: banner, recorder: recorder, untrustedLinkPresenter: presenter)

        coordinator.openLink(["https://example.com/docs"], kind: .osc8)

        #expect(recorder.opens.map(\.category) == [.webURL])
        #expect(recorder.opens.first?.url.absoluteString == "https://example.com/docs")
        #expect(presenter.confirmations.isEmpty && presenter.blocks.isEmpty)
    }

    @Test func osc8LoopbackLinkOnARemoteDeviceIsForwardedLikeAnyOther() async {
        let recorder = OpenRecorder()
        let ports = FakePorts()
        ports.outcomes = [.forwarded(SpacesPortForward(key: Self.devbox, deviceName: "devbox", localPort: 3000))]
        let coordinator = makeCoordinator(isLocalDevice: false, banner: RecordingBanner(), recorder: recorder, ports: ports)

        coordinator.openLink(["http://localhost:3000/"], kind: .osc8)
        await coordinator.drainActiveWorkForTesting()

        #expect(ports.requests.map(\.remotePort) == [3000])
        #expect(recorder.opens.map(\.category) == [.webURL])
    }

    @Test func osc8SpacesTerminalLinkStillFocusesTheSessionInApp() {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        var routed: [SpacesTerminalDeepLink] = []
        let coordinator = makeCoordinator(isLocalDevice: true, banner: banner, recorder: recorder, onSpacesTerminalLink: { routed.append($0) })

        coordinator.openLink(["spaces://terminal/session-1"], kind: .osc8)

        #expect(routed == [SpacesTerminalDeepLink(sessionID: "session-1", deviceID: nil)])
        #expect(recorder.opens.isEmpty)
    }

    @Test func osc8MailLinkGoesToTheSystemHandler() {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let coordinator = makeCoordinator(isLocalDevice: false, banner: banner, recorder: recorder)

        coordinator.openLink(["mailto:person@example.com"], kind: .osc8)

        #expect(recorder.opens.map(\.category) == [.systemURL])
        #expect(recorder.opens.first?.url.absoluteString == "mailto:person@example.com")
    }

    @Test func osc8CustomSchemeAsksFirstAndOpensOnlyOnConfirmation() {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let presenter = RecordingUntrustedLinkPresenter()
        let coordinator = makeCoordinator(isLocalDevice: true, banner: banner, recorder: recorder, untrustedLinkPresenter: presenter)

        coordinator.openLink(["slack://open?team=T1"], kind: .osc8)

        #expect(presenter.confirmations.map(\.url.absoluteString) == ["slack://open?team=T1"])
        #expect(recorder.opens.isEmpty, "nothing opens before the user confirms")

        presenter.confirmLastPrompt()
        #expect(recorder.opens.map(\.category) == [.systemURL])
        #expect(recorder.opens.first?.url.absoluteString == "slack://open?team=T1")
    }

    /// A bare path in a hyperlink is refused, though the same text clicked as a detected link opens.
    @Test func osc8BarePathIsBlockedWhereATextLinkWouldOpen() {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let presenter = RecordingUntrustedLinkPresenter()
        let coordinator = makeCoordinator(
            isLocalDevice: true, workingDirectory: "/tmp", banner: banner, recorder: recorder, untrustedLinkPresenter: presenter)

        coordinator.openLink(["/etc/hosts"], kind: .osc8)

        #expect(presenter.blocks.map(\.reason) == [.malformedURL])
        #expect(recorder.opens.isEmpty)
    }

    @Test func osc8LinkWithUnsafeCharactersIsBlockedWithAnEscapedTarget() {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let presenter = RecordingUntrustedLinkPresenter()
        let coordinator = makeCoordinator(isLocalDevice: true, banner: banner, recorder: recorder, untrustedLinkPresenter: presenter)

        coordinator.openLink(["https://example.com/\u{202E}evil"], kind: .osc8)

        #expect(presenter.blocks.map(\.reason) == [.unsafeCharacters])
        #expect(presenter.blocks.first?.displayString.contains("\\u{202E}") == true)
        #expect(recorder.opens.isEmpty)
    }

    @Test func osc8LocalFileLinkOpensOnlyAnExistingNonExecutableFile() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let notes = directory.appendingPathComponent("notes.txt")
        try "contents".write(to: notes, atomically: true, encoding: .utf8)
        let script = directory.appendingPathComponent("run.txt")
        try "#!/bin/sh".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let presenter = RecordingUntrustedLinkPresenter()
        let coordinator = makeCoordinator(isLocalDevice: true, banner: banner, recorder: recorder, untrustedLinkPresenter: presenter)

        coordinator.openLink([notes.absoluteString], kind: .osc8)
        #expect(recorder.opens.map(\.category) == [.text])
        #expect(recorder.opens.first?.url.lastPathComponent == "notes.txt")

        coordinator.openLink([script.absoluteString], kind: .osc8)
        coordinator.openLink([directory.appendingPathComponent("missing.txt").absoluteString], kind: .osc8)
        #expect(presenter.blocks.map(\.reason) == [.unsafeFile, .inaccessibleFile])
        #expect(recorder.opens.count == 1)
    }

    /// The viewing Mac cannot check a file on another device's disk, so an allowed file link goes to
    /// that device's resolver, which decides.
    @Test func osc8FileLinkOnARemoteDeviceIsResolvedByTheDeviceNotCheckedLocally() async {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let presenter = RecordingUntrustedLinkPresenter()
        let coordinator = makeCoordinator(isLocalDevice: false, banner: banner, recorder: recorder, untrustedLinkPresenter: presenter)

        coordinator.openLink(["file:///no/such/path/on/this/mac.png"], kind: .osc8)
        #expect(banner.progressMessages == ["Resolving link…"])
        await coordinator.drainActiveWorkForTesting()
        #expect(presenter.blocks.isEmpty)

        coordinator.openLink(["file:///tmp/report.png?x=1"], kind: .osc8)
        #expect(presenter.blocks.map(\.reason) == [.malformedURL])
    }

    /// Only hyperlinks are untrusted: a link detected in the text keeps opening anything.
    @Test func textLinkKindKeepsTheOpenAnythingRule() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("tool.swift")
        try "print(1)".write(to: file, atomically: true, encoding: .utf8)
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let presenter = RecordingUntrustedLinkPresenter()
        let coordinator = makeCoordinator(isLocalDevice: true, banner: banner, recorder: recorder, untrustedLinkPresenter: presenter)

        coordinator.openLink([file.path], kind: .unknown)

        #expect(recorder.opens.count == 1)
        #expect(presenter.blocks.isEmpty && presenter.confirmations.isEmpty)
    }

    @Test func localFileLinkResolvesRelativePathAndOpens() throws {
        let workingDirectory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workingDirectory) }
        let subdirectory = workingDirectory.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: true)
        let file = subdirectory.appendingPathComponent("notes.txt")
        try "local contents".write(to: file, atomically: true, encoding: .utf8)

        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let coordinator = makeCoordinator(isLocalDevice: true, workingDirectory: workingDirectory.path, banner: banner, recorder: recorder)

        coordinator.openLink(["nested/notes.txt"])

        #expect(recorder.opens.count == 1)
        #expect(recorder.opens.first?.url.standardizedFileURL == file.standardizedFileURL)
        #expect(recorder.opens.first?.category == .text)
        #expect(banner.errorMessages.isEmpty)
    }

    @Test func localFileLinkForMissingFileShowsErrorAndDoesNotOpen() throws {
        let workingDirectory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workingDirectory) }
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let coordinator = makeCoordinator(isLocalDevice: true, workingDirectory: workingDirectory.path, banner: banner, recorder: recorder)

        coordinator.openLink(["nested/missing.txt"])

        #expect(recorder.opens.isEmpty)
        #expect(banner.errorMessages.count == 1)
    }

    @Test func hardWrappedPathOpensTheJoinedCandidateWhenItExists() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let joined = directory.appendingPathComponent("File.swift")
        try "x".write(to: joined, atomically: true, encoding: .utf8)
        let recorder = OpenRecorder()
        let banner = RecordingBanner()
        let coordinator = makeCoordinator(isLocalDevice: true, banner: banner, recorder: recorder)

        coordinator.openLink([joined.path, directory.path + "/Fi"], kind: .unknown)

        #expect(recorder.opens.map(\.url.path) == [joined.standardizedFileURL.path])
        #expect(banner.errorMessages.isEmpty)
    }

    @Test func hardWrappedPathFallsBackToTheMatchedCandidateWhenTheJoinedOneIsMissing() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let matched = directory.appendingPathComponent("Fi")
        try "x".write(to: matched, atomically: true, encoding: .utf8)
        let recorder = OpenRecorder()
        let coordinator = makeCoordinator(isLocalDevice: true, banner: RecordingBanner(), recorder: recorder)

        coordinator.openLink([directory.path + "/File.swift", matched.path], kind: .unknown)

        #expect(recorder.opens.map(\.url.path) == [matched.standardizedFileURL.path])
    }

    @Test func hardWrappedPathWithNoExistingCandidateReportsTheFirstCandidateMissing() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = OpenRecorder()
        let banner = RecordingBanner()
        let coordinator = makeCoordinator(isLocalDevice: true, banner: banner, recorder: recorder)

        coordinator.openLink([directory.path + "/File.swift", directory.path + "/Fi"], kind: .unknown)

        #expect(recorder.opens.isEmpty)
        #expect(banner.errorMessages == ["File not found: File.swift"])
    }

    @Test func localPathWithALineSuffixOpensTheFileWithoutIt() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("foo.swift")
        try "x".write(to: file, atomically: true, encoding: .utf8)
        let recorder = OpenRecorder()
        let coordinator = makeCoordinator(isLocalDevice: true, banner: RecordingBanner(), recorder: recorder)

        coordinator.openLink([file.path + ":12", file.path], kind: .unknown)

        #expect(recorder.opens.map(\.url.path) == [file.standardizedFileURL.path])
    }

    // MARK: - Remote fetch

    @Test func remoteHardWrappedPathResolvesCandidatesInOrderAndStopsAtTheFirstSuccess() async {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let sender = FakeLinkSender()
        let payload = Data("body".utf8)
        let linkID = "link-\(UUID().uuidString)"
        sender.setResolve(TerminalServiceResponse(ok: false, message: "not a file"), forLink: "/a/File.swift")
        sender.setResolve(
            TerminalServiceResponse(
                ok: true, message: "",
                terminalLinkMetadata: metadata(
                    id: linkID, displayName: "Fi.txt", contentType: "text/plain", artifactKind: "text", byteCount: Int64(payload.count))),
            forLink: "/a/Fi")
        sender.setChunk(
            TerminalServiceTerminalLinkChunk(
                linkID: linkID, offset: 0, byteCount: payload.count, isFinal: true, base64Data: payload.base64EncodedString()), forLinkID: linkID)
        let coordinator = makeCoordinator(isLocalDevice: false, sender: sender, banner: banner, recorder: recorder)

        coordinator.openLink(["/a/File.swift", "/a/Fi", "/a/never-asked"], kind: .unknown)
        await coordinator.drainActiveWorkForTesting()

        #expect(sender.resolveRequests == ["/a/File.swift", "/a/Fi"])
        #expect(recorder.opens.count == 1)
        #expect(banner.errorMessages.isEmpty)
    }

    @Test func remoteHardWrappedPathStopsAtATransportFailure() async {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let sender = FakeLinkSender()
        sender.setResolveThrows(forLink: "/a/File.swift")
        let coordinator = makeCoordinator(isLocalDevice: false, sender: sender, banner: banner, recorder: recorder)

        coordinator.openLink(["/a/File.swift", "/a/Fi"], kind: .unknown)
        await coordinator.drainActiveWorkForTesting()

        #expect(sender.resolveRequests == ["/a/File.swift"])
        #expect(banner.errorMessages == ["resolve exploded"])
        #expect(recorder.opens.isEmpty)
    }

    @Test func remoteHardWrappedPathShowsTheFirstFailureWhenNoCandidateResolves() async {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let sender = FakeLinkSender()
        sender.setResolve(TerminalServiceResponse(ok: false, message: "joined is missing"), forLink: "/a/File.swift")
        sender.setResolve(TerminalServiceResponse(ok: false, message: "matched is missing"), forLink: "/a/Fi")
        let coordinator = makeCoordinator(isLocalDevice: false, sender: sender, banner: banner, recorder: recorder)

        coordinator.openLink(["/a/File.swift", "/a/Fi"], kind: .unknown)
        await coordinator.drainActiveWorkForTesting()

        #expect(sender.resolveRequests == ["/a/File.swift", "/a/Fi"])
        #expect(banner.errorMessages == ["joined is missing"])
        #expect(recorder.opens.isEmpty)
    }

    @Test func remoteFileLinkResolveFailureShowsError() async {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let sender = FakeLinkSender()
        sender.setResolve(TerminalServiceResponse(ok: false, message: "link expired"), forLink: "artifact.png")
        let coordinator = makeCoordinator(isLocalDevice: false, sender: sender, banner: banner, recorder: recorder)

        coordinator.openLink(["artifact.png"])
        await coordinator.drainActiveWorkForTesting()

        #expect(banner.errorMessages == ["link expired"])
        #expect(recorder.opens.isEmpty)
    }

    @Test func remoteFileLinkSuccessWritesCacheAndOpensWithCategory() async throws {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let sender = FakeLinkSender()
        let sessionID = "session-\(UUID().uuidString)"
        let deviceID = "remote-\(UUID().uuidString)"
        let payload = Data("hello remote artifact\n".utf8)
        let linkID = "link-\(UUID().uuidString)"
        sender.setResolve(
            TerminalServiceResponse(
                ok: true, message: "",
                terminalLinkMetadata: metadata(
                    id: linkID, displayName: "notes.txt", contentType: "text/plain", artifactKind: "text", byteCount: Int64(payload.count))),
            forLink: "report.txt")
        sender.setChunk(
            TerminalServiceTerminalLinkChunk(
                linkID: linkID, offset: 0, byteCount: payload.count, isFinal: true, base64Data: payload.base64EncodedString()), forLinkID: linkID)
        let coordinator = makeCoordinator(
            isLocalDevice: false, sender: sender, banner: banner, recorder: recorder, sessionID: sessionID, deviceID: deviceID)

        coordinator.openLink(["report.txt"])
        await coordinator.drainActiveWorkForTesting()

        #expect(banner.errorMessages.isEmpty)
        #expect(banner.dismissCount >= 1)
        #expect(recorder.opens.count == 1)
        #expect(recorder.opens.first?.category == .text)
        let openedURL = try #require(recorder.opens.first?.url)
        #expect(try Data(contentsOf: openedURL) == payload)
    }

    @Test func remoteFileLinkCacheHitSkipsChunkReads() async throws {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let sender = FakeLinkSender()
        let sessionID = "session-\(UUID().uuidString)"
        let deviceID = "remote-\(UUID().uuidString)"
        let payload = Data("cached body".utf8)
        let linkID = "link-\(UUID().uuidString)"
        sender.setResolve(
            TerminalServiceResponse(
                ok: true, message: "",
                terminalLinkMetadata: metadata(
                    id: linkID, displayName: "data.txt", contentType: "text/plain", artifactKind: "text", byteCount: Int64(payload.count))),
            forLink: "data.txt")
        sender.setChunk(
            TerminalServiceTerminalLinkChunk(
                linkID: linkID, offset: 0, byteCount: payload.count, isFinal: true, base64Data: payload.base64EncodedString()), forLinkID: linkID)
        let coordinator = makeCoordinator(
            isLocalDevice: false, sender: sender, banner: banner, recorder: recorder, sessionID: sessionID, deviceID: deviceID)

        coordinator.openLink(["data.txt"])
        await coordinator.drainActiveWorkForTesting()
        #expect(recorder.opens.count == 1)
        #expect(sender.chunkCount(forLinkID: linkID) >= 1)

        sender.resetChunkCount(forLinkID: linkID)
        coordinator.openLink(["data.txt"])
        await coordinator.drainActiveWorkForTesting()

        #expect(recorder.opens.count == 2)
        #expect(sender.chunkCount(forLinkID: linkID) == 0)
        #expect(banner.errorMessages.isEmpty)
    }

    @Test func duplicateRemoteClickKeepsCurrentCacheWhenCancelledFetchFinishesLate() async throws {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let sender = FakeLinkSender()
        let sessionID = "session-\(UUID().uuidString)"
        let deviceID = "remote-\(UUID().uuidString)"
        let payload = Data("current cache body".utf8)
        let linkID = "link-\(UUID().uuidString)"
        sender.setResolve(
            TerminalServiceResponse(
                ok: true, message: "",
                terminalLinkMetadata: metadata(
                    id: linkID, displayName: "data.txt", contentType: "text/plain", artifactKind: "text", byteCount: Int64(payload.count))),
            forLink: "data.txt")
        sender.setChunk(
            TerminalServiceTerminalLinkChunk(
                linkID: linkID, offset: 0, byteCount: payload.count, isFinal: true, base64Data: payload.base64EncodedString()), forLinkID: linkID)
        let gate = DispatchSemaphore(value: 0)
        // The release below is on the straight-line path, so this only covers an exit that skips it
        // (a throwing assertion added between the wait and the release): the parked transport thread
        // must never outlive the test.
        defer { gate.signal() }
        let gatedRead = sender.setChunkGate(gate, forLinkID: linkID)
        let coordinator = makeCoordinator(
            isLocalDevice: false, sender: sender, banner: banner, recorder: recorder, sessionID: sessionID, deviceID: deviceID)

        coordinator.openLink(["data.txt"])
        // The gated read announces itself as it enters the hold. There is nothing for
        // `drainActiveWorkForTesting` to await here (the first fetch is meant to still be inside
        // that read), so this awaits the read's own signal for proof the fetch got there.
        await awaitEvent(gatedRead, "the first fetch to enter its gated chunk read")
        #expect(sender.chunkCount(forLinkID: linkID) == 1)

        // The duplicate click cancels the first fetch (bumping `generation` and calling
        // `Task.cancel()`) and starts a second for the same link; the second's chunk read finds the
        // gate's one-shot queue already drained by the first, so it never blocks and completes on
        // its own. The first fetch stays parked on the gate until the second's open — and therefore
        // its cache write — has been observed: the late finisher this test targets must finish
        // *after* the current fetch populated the cache, or a stale completion that clobbered the
        // cache before checking its generation would be silently repaired by the second's write.
        // (An ordering wait, not a drain: draining here would also await the parked first fetch.)
        coordinator.openLink(["data.txt"])
        await awaitEvent(recorder.opened, "the replacement fetch to open its artifact")
        #expect(recorder.opens.count == 1)

        // Only now let the cancelled first fetch finish, and drain it to completion so the
        // assertions are exact: its late finish must not have removed the cache or opened anything.
        gate.signal()
        await coordinator.drainActiveWorkForTesting()

        #expect(recorder.opens.count == 1)
        let openedURL = try #require(recorder.opens.first?.url)
        #expect(FileManager.default.fileExists(atPath: openedURL.path))
        #expect(try Data(contentsOf: openedURL) == payload)
        #expect(banner.errorMessages.isEmpty)
    }

    @Test func secondClickCancelsFirstFetchSoItNeverOpens() async throws {
        let banner = RecordingBanner()
        let recorder = OpenRecorder()
        let sender = FakeLinkSender()
        let sessionID = "session-\(UUID().uuidString)"
        let deviceID = "remote-\(UUID().uuidString)"

        let firstPayload = Data("FIRST".utf8)
        let firstLinkID = "first-\(UUID().uuidString)"
        let gate = DispatchSemaphore(value: 0)
        // The release below is on the straight-line path, so this only covers an exit that skips it
        // (a throwing assertion added between the wait and the release): the parked transport thread
        // must never outlive the test.
        defer { gate.signal() }
        sender.setResolve(
            TerminalServiceResponse(
                ok: true, message: "",
                terminalLinkMetadata: metadata(
                    id: firstLinkID, displayName: "first.txt", contentType: "text/plain", artifactKind: "text", byteCount: Int64(firstPayload.count))),
            forLink: "first.txt")
        sender.setChunk(
            TerminalServiceTerminalLinkChunk(
                linkID: firstLinkID, offset: 0, byteCount: firstPayload.count, isFinal: true, base64Data: firstPayload.base64EncodedString()),
            forLinkID: firstLinkID)
        // The first fetch blocks inside its chunk read until the test releases the gate.
        let gatedRead = sender.setChunkGate(gate, forLinkID: firstLinkID)

        let secondPayload = Data("SECOND".utf8)
        let secondLinkID = "second-\(UUID().uuidString)"
        sender.setResolve(
            TerminalServiceResponse(
                ok: true, message: "",
                terminalLinkMetadata: metadata(
                    id: secondLinkID, displayName: "second.txt", contentType: "text/plain", artifactKind: "text",
                    byteCount: Int64(secondPayload.count))), forLink: "second.txt")
        sender.setChunk(
            TerminalServiceTerminalLinkChunk(
                linkID: secondLinkID, offset: 0, byteCount: secondPayload.count, isFinal: true, base64Data: secondPayload.base64EncodedString()),
            forLinkID: secondLinkID)

        let coordinator = makeCoordinator(
            isLocalDevice: false, sender: sender, banner: banner, recorder: recorder, sessionID: sessionID, deviceID: deviceID)

        coordinator.openLink(["first.txt"])
        // Wait until the first fetch has entered its (blocked) chunk read. The read announces itself
        // on the way in, so this awaits that signal rather than draining: the fetch is deliberately
        // left outstanding.
        await awaitEvent(gatedRead, "the first fetch to enter its gated chunk read")
        #expect(sender.chunkCount(forLinkID: firstLinkID) >= 1)

        // The second click cancels the first (bumping `generation` before this call returns) and
        // starts its own fetch. The first's gate stays closed until the second's open has been
        // observed, which is what proves supersession is non-blocking: the replacement fetch
        // completes while the superseded sender is still stuck in its chunk read, so an
        // implementation that serialized the new fetch behind the old I/O would never reach this
        // open instead of being rescued by the release below. (An ordering wait, not a drain:
        // draining here would also await the parked first fetch.)
        coordinator.openLink(["second.txt"])
        await awaitEvent(recorder.opened, "the replacement fetch to open its artifact")
        #expect(recorder.opens.count == 1)

        // Only now release the superseded fetch and drain it to completion, so the assertions are
        // exact: the cancelled fetch must have discarded its result without opening anything.
        gate.signal()
        await coordinator.drainActiveWorkForTesting()

        let openedContents = recorder.opens.compactMap { try? Data(contentsOf: $0.url) }
        #expect(openedContents.contains(secondPayload))
        #expect(!openedContents.contains(firstPayload))
    }

    // MARK: - Utilities

    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("coordinator-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
